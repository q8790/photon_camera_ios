#!/bin/bash
# ios_patch.sh - iOS 脚手架补丁：部署目标 16.0 / 权限 / 仅竖屏 / 显示名称
set -e

cd "$(dirname "$0")"
cd ios

echo "[1/4] 设置最低部署版本 iOS 16.0 ..."
sed -i '' 's/IPHONEOS_DEPLOYMENT_TARGET = [0-9]*\.[0-9]*/IPHONEOS_DEPLOYMENT_TARGET = 16.0/g' Runner.xcodeproj/project.pbxproj

echo "[2/4] 设置 Podfile platform 与 pod 部署目标 ..."
sed -i '' "s/^# platform :ios, '12.0'/platform :ios, '16.0'/" Podfile || true
sed -i '' "s/^# platform :ios, '11.0'/platform :ios, '16.0'/" Podfile || true
perl -0pi -e "s/post_install do \|installer\|\n/post_install do |installer|\n  installer.pods_project.targets.each do |t|\n    t.build_configurations.each do |config|\n      config.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '16.0'\n    end\n  end\n/" Podfile

echo "[3/4] 写入权限与显示名称 ..."
PLIST=Runner/Info.plist
plutil -replace CFBundleDisplayName -string "PhotonCamera" "$PLIST"
plutil -replace CFBundleName -string "photon_camera_ios" "$PLIST"
plutil -insert NSCameraUsageDescription -string "PhotonCamera 需要使用相机进行拍摄与实时 LUT 预览" "$PLIST"
plutil -insert NSPhotoLibraryAddUsageDescription -string "用于保存拍摄并显影后的照片与动态片段" "$PLIST"
plutil -insert NSMicrophoneUsageDescription -string "用于录制动态照片的短视频片段" "$PLIST"

echo "[4/4] 锁定仅竖屏 ..."
plutil -remove UISupportedInterfaceOrientations "$PLIST" || true
plutil -insert UISupportedInterfaceOrientations -xml '<array><string>UIInterfaceOrientationPortrait</string></array>' "$PLIST"

echo "iOS 配置补丁完成。"
