#!/bin/bash
# 把 Sources/*.swift 打包成 build/SMSCleaner.app（只需要命令行工具）
# 优先使用 Resources/AppIcon.icns，缺失时使用 Tools/icon.swift 生成
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="SMSCleaner.app"
APP="build/$APP_NAME"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/en.lproj" "$APP/Contents/Resources/zh-Hans.lproj"

STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT

swiftc -O Sources/*.swift -o "$APP/Contents/MacOS/SMSCleaner" -framework Cocoa

# ---- 图标：优先使用 Resources/AppIcon.icns，缺失时再用 Tools/icon.swift 生成 ----
ICON_KEY=""
if [ -f Resources/AppIcon.icns ]; then
    cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
    ICON_KEY="<key>CFBundleIconFile</key><string>AppIcon</string>"
elif [ -f Tools/icon.swift ]; then
    swiftc -O Tools/icon.swift -o "$STAGE_DIR/mkicon" -framework Cocoa
    if "$STAGE_DIR/mkicon" "$APP/Contents/Resources/AppIcon.icns"; then
        ICON_KEY="<key>CFBundleIconFile</key><string>AppIcon</string>"
    fi
else
    echo "提示: 未找到 Resources/AppIcon.icns 或 Tools/icon.swift，使用默认图标"
fi

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>SMSCleaner</string>
    <key>CFBundleIdentifier</key><string>local.smscleaner</string>
    <key>CFBundleName</key><string>SMSCleaner</string>
    <key>CFBundleDisplayName</key><string>SMSCleaner</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0.2</string>
    <key>CFBundleVersion</key><string>3</string>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>en</string>
        <string>zh-Hans</string>
    </array>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSHighResolutionCapable</key><true/>
    $ICON_KEY
</dict>
</plist>
EOF

# 清理扩展属性后进行本地临时签名（兼容 iCloud 同步目录）
cp -R "$APP" "$STAGE_DIR/$APP_NAME"
xattr -cr "$STAGE_DIR/$APP_NAME"
codesign --force --deep --sign - "$STAGE_DIR/$APP_NAME"
codesign --verify --deep --strict "$STAGE_DIR/$APP_NAME"
mkdir -p build
touch build/.metadata_never_index
rm -rf "$APP"
ditto --norsrc --noextattr "$STAGE_DIR/$APP_NAME" "$APP"

# 刷新 Finder 的图标缓存
touch "$APP"

echo "完成: $(pwd)/$APP"
echo "首次使用: 系统设置 > 隐私与安全性 > 完全磁盘访问权限 > 点 + 添加 $APP"
