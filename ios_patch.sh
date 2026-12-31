#!/bin/bash
# 设置 Xcode 工程最低部署版本 iOS 16.0（Info.plist / Podfile 已随仓库提交）
set -e
cd "$(dirname "$0")/ios"
sed -i '' 's/IPHONEOS_DEPLOYMENT_TARGET = [0-9]*\.[0-9]*/IPHONEOS_DEPLOYMENT_TARGET = 16.0/g' Runner.xcodeproj/project.pbxproj
grep -n 'IPHONEOS_DEPLOYMENT_TARGET' Runner.xcodeproj/project.pbxproj | head -5
