#!/bin/bash
# 构建脚本：./build.sh
set -e
cd "$(dirname "$0")"
swiftc -O -framework AppKit Qwen4App.swift -o Qwen4Local
mkdir -p Qwen4Local.app/Contents/MacOS Qwen4Local.app/Contents/Resources
cp Qwen4Local Qwen4Local.app/Contents/MacOS/
cp Info.plist Qwen4Local.app/Contents/
cp assets/AppIcon.icns assets/q4-status-on.png assets/q4-status-off.png assets/github-icon.png Qwen4Local.app/Contents/Resources/
codesign --force --deep --sign - Qwen4Local.app
INSTALL_DIR="$HOME/Applications"
INSTALL_APP="$INSTALL_DIR/Qwen4Local.app"
mkdir -p "$INSTALL_DIR"
ditto Qwen4Local.app "$INSTALL_APP"
codesign --verify --deep --strict "$INSTALL_APP"
echo "✅ 构建完成: Qwen4Local.app"
echo "✅ 已安装到 $INSTALL_APP，可从启动台或应用程序文件夹打开"
