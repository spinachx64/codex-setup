#!/usr/bin/perl
# macOS 系统 Perl + JSON::PP + curl，无需额外安装依赖。
use strict;
use warnings;
use utf8;
use open ':std', ':encoding(UTF-8)';
use JSON::PP;
use Encode qw(decode encode FB_CROAK);
use File::Temp qw(tempfile);
use File::Copy qw(copy);
use IPC::Open2;
use POSIX qw(strftime);

$| = 1;
umask 0077;

sub fail { die "错误：$_[0]\n"; }
sub read_bytes {
    my ($path) = @_;
    open my $fh, '<:raw', $path or fail('无法读取配置文件。');
    local $/;
    my $bytes = <$fh>;
    close $fh;
    return defined($bytes) ? $bytes : '';
}
sub field {
    my ($section, $key) = @_;
    my $prefix = qr/^[ \t]*(?:\Q$key\E|"\Q$key\E"|'\Q$key\E')[ \t]*=[ \t]*/m;
    my @matches = ($section =~ /$prefix/g);
    fail("缺少或重复的配置项：$key") unless @matches == 1;
    $section =~ /$prefix("(?:\\.|[^"\\\r\n])*"|'[^'\r\n]*')[ \t]*(?:#[^\r\n]*)?(?=\r?$)/m
        or fail("无法安全读取配置项：$key");
    my ($raw, $start, $len) = ($1, $-[1], $+[1] - $-[1]);
    my $value;
    if (substr($raw, 0, 1) eq "'") {
        $value = substr($raw, 1, -1);
    } else {
        $value = eval { JSON::PP->new->allow_nonref->decode($raw) };
        fail("无法安全读取配置项：$key") if $@ || !defined($value);
    }
    return ($value, $start, $len);
}
sub ask {
    print $_[0];
    my $answer = <STDIN>;
    return '' unless defined $answer;
    $answer =~ s/^\s+|\s+$//g;
    return $answer;
}
sub distance {
    my ($a, $b) = map { lc $_ } @_;
    my @a = split //, $a;
    my @b = split //, $b;
    my @prev = 0 .. scalar @b;
    for my $i (1 .. scalar @a) {
        my @curr = ($i);
        for my $j (1 .. scalar @b) {
            my @v = ($curr[$j-1]+1, $prev[$j]+1, $prev[$j-1]+($a[$i-1] ne $b[$j-1]));
            my $min = $v[0];
            for (@v) { $min = $_ if $_ < $min; }
            push @curr, $min;
        }
        @prev = @curr;
    }
    return $prev[-1];
}
sub models {
    my ($base, $key) = @_;
    # 密钥通过 stdin 传给 curl，而不是命令行参数或临时文件。
    my $header = "Authorization: Bearer $key";
    $header =~ s/([\\"])/\\$1/g;
    my ($out, $in);
    local $SIG{PIPE} = 'IGNORE';
    my $pid = open2($out, $in, '/usr/bin/curl', '-q', '--silent', '--fail',
        '--connect-timeout', '10', '--max-time', '20', '--proto', '=http,https',
        '--max-redirs', '0', '--config', '-', '--url', "$base/models");
    binmode $out, ':raw';
    binmode $in, ':raw';
    print {$in} 'header = "' . $header . "\"\n";
    close $in;
    my $body = do { local $/; <$out> };
    close $out;
    waitpid($pid, 0);
    fail('无法获取模型列表，请检查 /models 接口、网络及 API Key。配置未修改。') if $? != 0;
    my $json = eval { JSON::PP->new->utf8->decode($body // '') };
    fail('接口未返回有效的 data[].id 模型列表。') if $@ || ref($json) ne 'HASH' || ref($json->{data}) ne 'ARRAY';
    my %ids;
    for my $entry (@{$json->{data}}) {
        next unless ref($entry) eq 'HASH' && defined($entry->{id}) && !ref($entry->{id});
        my $id = $entry->{id};
        $ids{$id} = 1 if $id =~ /\A[!-~]{1,512}\z/;
    }
    fail('接口未返回有效的模型列表。') unless %ids;
    return %ids;
}

sub main {
    print "  Codex 模型切换工具\n  ==================\n";
    my $dir = $ENV{CODEX_HOME} || "$ENV{HOME}/.codex";
    my $cfg = "$dir/config.toml";
    fail('未找到 config.toml，请先运行 codex-setup.command。') unless -f $cfg && !-l $cfg;
    my $bytes = read_bytes($cfg);
    my $input = $bytes;
    my $original = decode('UTF-8', $input, FB_CROAK);
    fail('配置包含跨行结构，为避免误改，已停止。') if
        $original =~ /"""|'''/ || $original =~ /^[ \t]*[^#\s][^=\r\n]*=[ \t]*\[[^\]\r\n]*$/m;
    my @headers;
    while ($original =~ /^[ \t]*\[\[?([^\]\r\n]+)\]\]?[ \t]*(?:#[^\r\n]*)?(?=\r?$)/mg) {
        push @headers, [$1, $-[0], $+[0]];
    }
    my $top = @headers ? substr($original, 0, $headers[0][1]) : $original;
    my ($model, $start, $len) = field($top, 'model');
    my ($provider) = field($top, 'model_provider');
    fail('仅支持 codex-setup 创建的自定义服务商配置。') unless $provider =~ /\A[A-Za-z0-9]{1,15}\z/;
    my @sections;
    for my $i (0 .. $#headers) {
        my ($name, undef, $end) = @{$headers[$i]};
        $name =~ s/^\s+|\s+$//g;
        next unless $name eq "model_providers.$provider";
        my $next = $i < $#headers ? $headers[$i+1][1] : length($original);
        push @sections, substr($original, $end, $next-$end);
    }
    fail('未找到唯一的自定义服务商配置。') unless @sections == 1;
    my ($base) = field($sections[0], 'base_url');
    my ($key) = field($sections[0], 'experimental_bearer_token');
    $base =~ s{/+$}{};
    fail('服务商地址或密钥不符合预期格式。') unless
        $base =~ m{\Ahttps?://[^/@?#\s\\]+(?:/[^?#\s\\]*)?\z} && $key =~ /\A[!-~]+\z/;

    print "  当前服务商：$provider\n  当前模型：$model\n";
    print "  输入模型名称；输入 ? 查看全部；直接回车取消。\n";
    my $query = ask('  模型：');
    return unless length $query;
    print "  正在获取服务商模型列表...\n";
    my %ids = models($base, $key);
    my @ids = sort keys %ids;
    my $selected;
    while (length $query) {
        if (exists $ids{$query}) { $selected = $query; last; }
        my @suggestions;
        if ($query eq '?') {
            @suggestions = @ids;
        } elsif (length($query) > 512) {
            print "  输入过长，请重试。\n";
            $query = ask('  模型：');
            next;
        } else {
            print "  没有精确匹配，以下是相近的模型：\n";
            my %score = map { $_ => [index(lc($_),lc($query)) >= 0 ? 0 : 1, distance($query,$_)] } @ids;
            @suggestions = sort { $score{$a}[0] <=> $score{$b}[0] || $score{$a}[1] <=> $score{$b}[1] || $a cmp $b } @ids;
            splice @suggestions, 8 if @suggestions > 8;
        }
        for my $i (0 .. $#suggestions) {
            printf "  %d. %s\n", $i+1, $suggestions[$i];
        }
        $query = ask('  输入序号或重新输入模型（? 查看全部，回车取消）：');
        if (!exists $ids{$query} && $query =~ /\A[0-9]{1,8}\z/ && $query >= 1 && $query <= @suggestions) {
            $selected = $suggestions[$query-1];
            last;
        }
    }
    return unless defined $selected;
    if ($selected eq $model) { print "  已经是这个模型，无需修改。\n"; return; }
    print "  $model -> $selected\n";
    return unless lc(ask('  确认修改？输入 y 确认，其他键取消：')) eq 'y';

    my $literal = JSON::PP->new->allow_nonref->encode($selected);
    my $updated = $original;
    substr($updated, $start, $len, $literal);
    my ($fh, $tmp) = tempfile('.config.toml.tmp.XXXXXX', DIR=>$dir, UNLINK=>1);
    binmode $fh, ':raw';
    print {$fh} encode('UTF-8', $updated) or fail('无法写入临时配置。');
    close $fh or fail('无法保存临时配置。');
    fail('配置在运行期间发生变化，请退出 Codex App 后重试。') if read_bytes($cfg) ne $bytes;
    my ($bf, $backup) = tempfile('config.toml.bak.'.strftime('%Y%m%d%H%M%S',localtime).'.XXXXXX', DIR=>$dir);
    binmode $bf, ':raw';
    print {$bf} $bytes or fail('无法备份配置。');
    close $bf or fail('无法保存备份。');
    fail('配置在运行期间发生变化，请重试。') if read_bytes($cfg) ne $bytes;
    rename $tmp, $cfg or fail('无法替换配置，原文件保留。');
    print "  模型切换完成！\n  备份：$backup\n  请完全退出并重新打开 Codex App，建议新建会话。\n";
}

eval { main(); 1 } or do {
    # 不输出底层网络异常，以免意外回显凭据。
    my $error = $@;
    print STDERR $error =~ /\A错误：[^\r\n]+\n\z/ ? $error : "错误：操作失败，未能完成模型切换。\n";
    exit 1;
};
