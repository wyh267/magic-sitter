#!/usr/bin/env bash
# 构建并打包原生 macOS Magic.app（无需付费开发者账号，采用本地 ad-hoc 签名）
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Magic"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/${APP_NAME}.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "==> [1/4] 正在编译 Release 版本 ${APP_NAME}..."
cd "$ROOT_DIR"
swift build -c release

BIN_PATH="$(swift build -c release --show-bin-path)/${APP_NAME}"
if [[ ! -f "$BIN_PATH" ]]; then
  echo "错误：未找到编译产物 $BIN_PATH" >&2
  exit 1
fi

echo "==> [2/4] 正在组装 ${APP_BUNDLE} 目录结构..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"
cp "$BIN_PATH" "$MACOS_DIR/${APP_NAME}"
chmod +x "$MACOS_DIR/${APP_NAME}"

cat > "$CONTENTS_DIR/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>Magic</string>
    <key>CFBundleExecutable</key>
    <string>Magic</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.magic.proxy-launcher</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Magic</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.developer-tools</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAppleEventsUsageDescription</key>
    <string>Magic 需要自动化控制权限，用于在 iTerm2 或 Terminal.app 中新建会话并以隔离代理环境启动 Codex 等命令行工具。</string>
</dict>
</plist>
EOF

echo "==> [3/4] 正在生成原生 macOS App 图标 (AppIcon.icns)..."
ICONSET_DIR="$BUILD_DIR/AppIcon.iconset"
rm -rf "$ICONSET_DIR"
mkdir -p "$ICONSET_DIR"

swift - "$ICONSET_DIR" << 'SWIFT_EOF'
import AppKit
import Foundation

let iconsetPath = CommandLine.arguments[1]
let sizes: [(Int, String)] = [
    (16, "icon_16x16.png"),
    (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"),
    (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"),
    (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"),
    (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"),
    (1024, "icon_512x512@2x.png")
]

for (px, filename) in sizes {
    let size = CGFloat(px)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    let rect = NSRect(x: 0, y: 0, width: size, height: size)
    let inset = size * 0.08
    let cardRect = rect.insetBy(dx: inset, dy: inset)
    let path = NSBezierPath(roundedRect: cardRect, xRadius: size * 0.20, yRadius: size * 0.20)

    let gradient = NSGradient(colors: [
        NSColor(calibratedRed: 0.09, green: 0.45, blue: 0.98, alpha: 1.0),
        NSColor(calibratedRed: 0.31, green: 0.27, blue: 0.90, alpha: 1.0)
    ])!
    gradient.draw(in: path, angle: -45)

    // 绘制三层堆叠矢量图标（与界面内 Magic 视觉标识统一）
    NSColor.white.setStroke()
    let lw = max(1.2, size * 0.055)
    let cx = size * 0.5
    let w = size * 0.27
    let h = size * 0.11

    func drawLayer(cy: CGFloat, closed: Bool) {
        let p = NSBezierPath()
        p.lineWidth = lw
        p.lineCapStyle = .round
        p.lineJoinStyle = .round
        if closed {
            p.move(to: NSPoint(x: cx, y: cy + h))
            p.line(to: NSPoint(x: cx + w, y: cy))
            p.line(to: NSPoint(x: cx, y: cy - h))
            p.line(to: NSPoint(x: cx - w, y: cy))
            p.close()
        } else {
            p.move(to: NSPoint(x: cx - w, y: cy))
            p.line(to: NSPoint(x: cx, y: cy - h))
            p.line(to: NSPoint(x: cx + w, y: cy))
        }
        p.stroke()
    }

    drawLayer(cy: size * 0.61, closed: true)
    drawLayer(cy: size * 0.48, closed: false)
    drawLayer(cy: size * 0.36, closed: false)

    NSGraphicsContext.restoreGraphicsState()

    if let png = rep.representation(using: .png, properties: [:]) {
        let outURL = URL(fileURLWithPath: iconsetPath).appendingPathComponent(filename)
        try png.write(to: outURL)
    }
}
SWIFT_EOF

iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/AppIcon.icns"
rm -rf "$ICONSET_DIR"

echo "==> [4/4] 正在执行本地 ad-hoc 签名..."
codesign --force --deep --sign - "$APP_BUNDLE"

echo "✅ 打包完成：$APP_BUNDLE"
echo "   你可以运行：open \"$APP_BUNDLE\" 或将其拖入 /Applications 使用。"
