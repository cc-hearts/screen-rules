#!/bin/sh
# 构建、签名并安装到 /Applications/ScreenRules.app，然后重启常驻进程
set -e
cd "$(dirname "$0")"
./build.sh
pkill -x ScreenRules 2>/dev/null || true
sleep 1
rm -rf /Applications/ScreenRules.app
cp -R ScreenRules.app /Applications/ScreenRules.app
open /Applications/ScreenRules.app
echo "==> 已安装并启动 /Applications/ScreenRules.app"
