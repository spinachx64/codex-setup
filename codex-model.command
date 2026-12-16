#!/usr/bin/env bash
# 双击本文件或使用 bash 运行。
cd "$(dirname "$0")" || exit 1
/usr/bin/perl ./codex-model.pl "$@"
STATUS=$?
echo
read -r -p "按回车键关闭窗口..."
exit "$STATUS"
