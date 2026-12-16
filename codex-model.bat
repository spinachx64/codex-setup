@echo off & setlocal EnableExtensions DisableDelayedExpansion
chcp 65001 >nul 2>&1
title Codex Model
set "CODEX_MODEL_SELF=%~f0"
where powershell >nul 2>&1 || (echo PowerShell is required. & pause & exit /b 1)
powershell -NoProfile -ExecutionPolicy Bypass -Command "try { $s=[IO.File]::ReadAllText($env:CODEX_MODEL_SELF); $i=$s.LastIndexOf('#PSSTART'); $j=$s.LastIndexOf('#PSEND'); if ($i -lt 0 -or $j -le $i) { throw 'Embedded script not found.' }; Invoke-Expression $s.Substring($i+8,$j-($i+8)) } catch { Write-Host ''; Write-Host $_.Exception.Message -ForegroundColor Red; [void](Read-Host 'Press Enter to close'); exit 1 }"
exit /b %ERRORLEVEL%
#PSSTART
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8

function Finish($code) {
  Write-Host ''
  [void](Read-Host '按回车关闭窗口')
  exit $code
}

# 仅处理 codex-setup 生成的单行字符串配置，保留字段的位置。
function Read-Field([string]$section,[string]$key) {
  $k=[regex]::Escape($key)
  $prefix='(?m)^[ \t]*(?:'+$k+'|"'+$k+'"|'''+$k+''')[ \t]*=[ \t]*'
  if ([regex]::Matches($section,$prefix).Count -ne 1) { throw "缺少或重复的配置项：$key" }
  $m=[regex]::Match($section,$prefix+'(?<value>"(?:\\.|[^"\\\r\n])*"|''[^''\r\n]*'')[ \t]*(?:#[^\r\n]*)?(?=\r?$)')
  if (-not $m.Success) { throw "无法安全读取配置项：$key" }
  $v=$m.Groups['value'].Value
  if ($v.StartsWith("'")) { $decoded=$v.Substring(1,$v.Length-2) }
  else { $decoded=(ConvertFrom-Json ('{"value":'+$v+'}')).value }
  return [pscustomobject]@{ Value=[string]$decoded; Index=$m.Groups['value'].Index; Length=$v.Length }
}

function Distance([string]$a,[string]$b) {
  $a=$a.ToLowerInvariant(); $b=$b.ToLowerInvariant()
  $prev=New-Object 'int[]' ($b.Length+1)
  for ($j=0;$j -le $b.Length;$j++) { $prev[$j]=$j }
  for ($i=1;$i -le $a.Length;$i++) {
    $curr=New-Object 'int[]' ($b.Length+1); $curr[0]=$i
    for ($j=1;$j -le $b.Length;$j++) {
      $cost=1; if ($a[$i-1] -ceq $b[$j-1]) { $cost=0 }
      $curr[$j]=[Math]::Min([Math]::Min($curr[$j-1]+1,$prev[$j]+1),$prev[$j-1]+$cost)
    }
    $prev=$curr
  }
  return $prev[$b.Length]
}

Clear-Host
Write-Host '  Codex 模型切换工具' -ForegroundColor Cyan
Write-Host '  =================='
$dir=$env:CODEX_HOME
if (-not $dir) { $dir=Join-Path $env:USERPROFILE '.codex' }
$cfg=Join-Path $dir 'config.toml'
if (-not (Test-Path -LiteralPath $cfg -PathType Leaf)) { throw '未找到 config.toml，请先运行 codex-setup.bat。' }
$original=[IO.File]::ReadAllText($cfg)
if ($original.Contains('"""') -or $original.Contains("'''") -or [regex]::IsMatch($original,'(?m)^[ \t]*[^#\s][^=\r\n]*=[ \t]*\[[^\]\r\n]*$')) { throw '配置包含跨行结构，为避免误改，已停止。' }

$headers=[regex]::Matches($original,'(?m)^[ \t]*\[\[?(?<name>[^\]\r\n]+)\]\]?[ \t]*(?:#[^\r\n]*)?(?=\r?$)')
$top=$original
if ($headers.Count -gt 0) { $top=$original.Substring(0,$headers[0].Index) }
$model=Read-Field $top 'model'
$provider=(Read-Field $top 'model_provider').Value
if ($provider -cnotmatch '^[A-Za-z0-9]{1,15}$') { throw '仅支持 codex-setup 创建的自定义服务商配置。' }
$section=$null
for ($i=0;$i -lt $headers.Count;$i++) {
  $name=$headers[$i].Groups['name'].Value.Trim()
  if ($name -ceq ('model_providers.'+$provider)) {
    if ($null -ne $section) { throw '服务商表重复，已停止。' }
    $start=$headers[$i].Index+$headers[$i].Length
    $end=$original.Length
    if ($i+1 -lt $headers.Count) { $end=$headers[$i+1].Index }
    $section=$original.Substring($start,$end-$start)
  }
}
if ($null -eq $section) { throw '未找到当前自定义服务商，请先运行 codex-setup.bat。' }
$base=(Read-Field $section 'base_url').Value.TrimEnd('/')
$key=(Read-Field $section 'experimental_bearer_token').Value
$uri=$null
if (-not [Uri]::TryCreate($base,[UriKind]::Absolute,[ref]$uri) -or $uri.Scheme -notin @('http','https') -or $uri.Query -or $uri.Fragment -or $uri.UserInfo -or -not $uri.Host -or $base -match '[\s\\]' -or $key -notmatch '^[!-~]+$') { throw '服务商地址或密钥不符合预期格式。' }

Write-Host ('  当前服务商：'+$provider)
Write-Host ('  当前模型：'+$model.Value) -ForegroundColor Yellow
Write-Host '  输入模型名称；输入 ? 查看全部；直接回车取消。'
$query=(Read-Host '  模型').Trim()
if (-not $query) { Finish 0 }
Write-Host '  正在获取服务商模型列表...'
try {
  [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
  $response=Invoke-RestMethod -Uri ($base+'/models') -Method Get -Headers @{ Authorization=('Bearer '+$key) } -TimeoutSec 20 -MaximumRedirection 0 -ErrorAction Stop
} catch { throw '无法获取模型列表，请检查 /models 接口、网络及 API Key。配置未修改。' }

$set=New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
foreach ($entry in @($response.data)) {
  if ($entry.id -is [string] -and $entry.id -cmatch '^[!-~]{1,512}$') { [void]$set.Add($entry.id) }
}
$ids=@($set | Sort-Object)
if ($ids.Count -eq 0) { throw '接口未返回有效的 data[].id 模型列表。配置未修改。' }
$selected=$null
while ($true) {
  if ($set.Contains($query)) { $selected=$query; break }
  if ($query -eq '?') { $suggestions=@($ids) }
  elseif ($query.Length -gt 512) {
    Write-Host '输入过长，请重试。'
    $query=(Read-Host '  模型').Trim()
    if (-not $query) { Finish 0 }
    continue
  } else {
    Write-Host '  没有精确匹配，以下是相近的模型：' -ForegroundColor Yellow
    $suggestions=@($ids | ForEach-Object {
      $id=$_; $hit=0
      if ($id.IndexOf($query,[StringComparison]::OrdinalIgnoreCase) -ge 0) { $hit=1 }
      [pscustomobject]@{ Id=$id; Hit=$hit; Score=(Distance $query $id) }
    } | Sort-Object -Property @{Expression='Hit';Descending=$true},@{Expression='Score';Descending=$false},'Id' | Select-Object -First 8 -ExpandProperty Id)
  }
  for ($n=0;$n -lt $suggestions.Count;$n++) { Write-Host ('  {0}. {1}' -f ($n+1),$suggestions[$n]) }
  $query=(Read-Host '  输入序号或重新输入模型（? 查看全部，回车取消）').Trim()
  if (-not $query) { Finish 0 }
  $number=0
  if (-not $set.Contains($query) -and [int]::TryParse($query,[ref]$number) -and $number -ge 1 -and $number -le $suggestions.Count) { $selected=$suggestions[$number-1]; break }
}
if ($selected -ceq $model.Value) { Write-Host '  已经是这个模型，无需修改。'; Finish 0 }
Write-Host ('  '+$model.Value+'  ->  '+$selected) -ForegroundColor Cyan
if ((Read-Host '  确认修改？输入 y 确认，其他键取消') -ne 'y') { Finish 0 }

# 仅替换顶层 model 的值；保留其他配置、注释及换行。
$literal='"'+$selected.Replace('\','\\').Replace('"','\"')+'"'
$updated=$original.Substring(0,$model.Index)+$literal+$original.Substring($model.Index+$model.Length)
$stamp=(Get-Date -Format 'yyyyMMddHHmmssfff')+'.'+[Guid]::NewGuid().ToString('N').Substring(0,8)
$backup=$cfg+'.bak.'+$stamp
$tmp=Join-Path $dir ('.config.toml.tmp.'+$stamp)
try {
  $encoding=New-Object Text.UTF8Encoding($false)
  [IO.File]::WriteAllText($tmp,$updated,$encoding)
  if ([IO.File]::ReadAllText($cfg) -cne $original) { throw '配置在运行期间发生变化，请退出 Codex App 后重试。' }
  [IO.File]::Replace($tmp,$cfg,$backup)
} finally {
  if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}
Write-Host '  模型切换完成！' -ForegroundColor Green
Write-Host ('  备份：'+$backup)
Write-Host '  请完全退出并重新打开 Codex App，建议新建会话。' -ForegroundColor Cyan
Finish 0
#PSEND
