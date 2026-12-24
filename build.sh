#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="$ROOT/build"
APP_BUNDLE="${INSTALL_PATH:-/Applications/AppStage.app}"
ARCH="$(uname -m)"
TARGET="${ARCH}-apple-macosx14.0"

mkdir -p "$BUILD_DIR"

echo "=== 1. Compiling AppStageStub ($TARGET) ==="
swiftc -O \
  -target "$TARGET" \
  -framework AppKit -framework Foundation \
  "$ROOT/Sources/AppStageStub/main.swift" \
  -o "$BUILD_DIR/AppStageStub"

echo "=== 1b. Compiling AppStageExec ($TARGET) ==="
swiftc -O \
  -target "$TARGET" \
  -framework Foundation \
  "$ROOT/Sources/AppStageExec/main.swift" \
  -o "$BUILD_DIR/AppStageExec"

echo "=== 2. Compiling AppStage 2.2.0 ($TARGET) ==="
swiftc -O \
  -parse-as-library \
  -target "$TARGET" \
  -framework SwiftUI -framework AppKit -framework Foundation -framework UniformTypeIdentifiers \
  "$ROOT/Sources/AppStage/Models.swift" \
  "$ROOT/Sources/AppStage/ArchiveTransfer.swift" \
  "$ROOT/Sources/AppStage/DriveManager.swift" \
  "$ROOT/Sources/AppStage/StageEngine.swift" \
  "$ROOT/Sources/AppStage/HUDWindow.swift" \
  "$ROOT/Sources/AppStage/MainWindowView.swift" \
  "$ROOT/Sources/AppStage/MenuBarView.swift" \
  "$ROOT/Sources/AppStage/AppStageApp.swift" \
  -o "$BUILD_DIR/AppStage"

echo "=== 3. Generating AppIcon.icns ==="
ICONSET="$BUILD_DIR/AppIcon.iconset"
rm -rf "$ICONSET"
mkdir -p "$ICONSET"
swift - "$ICONSET" <<'SWIFT'
import AppKit
import Foundation

let outDir = CommandLine.arguments[1]

func renderIcon(px: Int, path: String) {
    let size = NSSize(width: px, height: px)
    guard let rep = NSBitmapImageRep(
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
    ) else { return }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    let rect = NSRect(origin: .zero, size: size)
    let pad = CGFloat(px) * 0.08
    let iconRect = rect.insetBy(dx: pad, dy: pad)
    let radius = iconRect.width * 0.225

    // Background macOS squircle with deep sapphire -> electric sky gradient
    let bgPath = NSBezierPath(roundedRect: iconRect, xRadius: radius, yRadius: radius)
    let grad = NSGradient(colors: [
        NSColor(calibratedRed: 0.11, green: 0.45, blue: 0.96, alpha: 1.0),
        NSColor(calibratedRed: 0.06, green: 0.24, blue: 0.68, alpha: 1.0)
    ])!
    grad.draw(in: bgPath, angle: -90)

    // Subtle top gloss rim
    NSColor.white.withAlphaComponent(0.22).setStroke()
    bgPath.lineWidth = max(1, CGFloat(px) * 0.012)
    bgPath.stroke()

    // Sleek stacked drive enclosure glyph
    let w = iconRect.width
    let driveW = w * 0.64
    let driveH = w * 0.24
    let driveX = iconRect.midX - driveW / 2
    let driveY = iconRect.minY + w * 0.20

    let basePath = NSBezierPath(roundedRect: NSRect(x: driveX, y: driveY, width: driveW, height: driveH), xRadius: driveH * 0.34, yRadius: driveH * 0.34)
    NSColor.white.withAlphaComponent(0.95).setFill()
    basePath.fill()

    // Drive LED indicator dot
    let ledSize = driveH * 0.24
    let ledRect = NSRect(x: driveX + driveW - ledSize * 2.0, y: driveY + (driveH - ledSize) / 2, width: ledSize, height: ledSize)
    NSColor(calibratedRed: 0.16, green: 0.80, blue: 0.44, alpha: 1.0).setFill()
    NSBezierPath(ovalIn: ledRect).fill()

    // Drive front slot line
    let slotH = max(1.5, driveH * 0.14)
    let slotRect = NSRect(x: driveX + driveW * 0.12, y: driveY + (driveH - slotH) / 2, width: driveW * 0.50, height: slotH)
    NSColor(calibratedRed: 0.10, green: 0.36, blue: 0.84, alpha: 0.45).setFill()
    NSBezierPath(roundedRect: slotRect, xRadius: slotH / 2, yRadius: slotH / 2).fill()

    // Top expansion drive / floating layer with subtle plus/bolt
    let topY = driveY + driveH + w * 0.08
    let topW = driveW * 0.86
    let topH = driveH * 0.86
    let topX = iconRect.midX - topW / 2
    let topPath = NSBezierPath(roundedRect: NSRect(x: topX, y: topY, width: topW, height: topH), xRadius: topH * 0.34, yRadius: topH * 0.34)
    NSColor.white.withAlphaComponent(0.28).setFill()
    topPath.fill()
    NSColor.white.withAlphaComponent(0.70).setStroke()
    topPath.lineWidth = max(1, CGFloat(px) * 0.018)
    topPath.stroke()

    // Clean "+" expansion emblem in top card
    let plusSize = topH * 0.46
    let plusThick = max(1.5, topH * 0.14)
    let cx = iconRect.midX
    let cy = topY + topH / 2
    NSColor.white.setFill()
    NSBezierPath(roundedRect: NSRect(x: cx - plusSize / 2, y: cy - plusThick / 2, width: plusSize, height: plusThick), xRadius: plusThick / 2, yRadius: plusThick / 2).fill()
    NSBezierPath(roundedRect: NSRect(x: cx - plusThick / 2, y: cy - plusSize / 2, width: plusThick, height: plusSize), xRadius: plusThick / 2, yRadius: plusThick / 2).fill()

    NSGraphicsContext.restoreGraphicsState()

    if let png = rep.representation(using: .png, properties: [:]) {
        try? png.write(to: URL(fileURLWithPath: path))
    }
}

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
for (px, name) in sizes {
    renderIcon(px: px, path: "\(outDir)/\(name)")
}
SWIFT
iconutil -c icns "$ICONSET" -o "$BUILD_DIR/AppIcon.icns"

echo "=== 4. Installing /Applications/AppStage.app ==="
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
cp "$BUILD_DIR/AppStage" "$APP_BUNDLE/Contents/MacOS/AppStage"
cp "$BUILD_DIR/AppStageStub" "$APP_BUNDLE/Contents/Resources/AppStageStub"
cp "$BUILD_DIR/AppStageExec" "$APP_BUNDLE/Contents/Resources/AppStageExec"
cp "$BUILD_DIR/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
chmod +x "$APP_BUNDLE/Contents/MacOS/AppStage" "$APP_BUNDLE/Contents/Resources/AppStageStub" "$APP_BUNDLE/Contents/Resources/AppStageExec"

cat > "$APP_BUNDLE/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>AppStage</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>com.appstage.app</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>AppStage</string>
  <key>CFBundleDisplayName</key>
  <string>AppStage</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>2.2.0</string>
  <key>CFBundleVersion</key>
  <string>9</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key>
      <string>Any File or Folder</string>
      <key>CFBundleTypeRole</key>
      <string>Viewer</string>
      <key>LSHandlerRank</key>
      <string>Alternate</string>
      <key>LSItemContentTypes</key>
      <array>
        <string>public.item</string>
        <string>public.folder</string>
      </array>
    </dict>
  </array>
  <key>NSServices</key>
  <array>
    <dict>
      <key>NSMenuItem</key>
      <dict>
        <key>default</key>
        <string>Open on Mac SSD (AppStage)</string>
      </dict>
      <key>NSMessage</key>
      <string>openOnNVMeService</string>
      <key>NSPortName</key>
      <string>AppStage</string>
      <key>NSSendFileTypes</key>
      <array>
        <string>public.item</string>
        <string>public.folder</string>
      </array>
    </dict>
  </array>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "$APP_BUNDLE"

if [ -d "$HOME/.local/bin" ] && [ "${INSTALL_PATH:-/Applications/AppStage.app}" = "/Applications/AppStage.app" ]; then
  cp "$ROOT/cli/nvme-open" "$HOME/.local/bin/nvme-open"
  chmod +x "$HOME/.local/bin/nvme-open"
  ln -sf "$HOME/.local/bin/nvme-open" "$HOME/.local/bin/appstage"
  ln -sf "$HOME/.local/bin/nvme-open" "$HOME/.local/bin/nvme-run"
  ln -sf "$APP_BUNDLE/Contents/Resources/AppStageExec" "$HOME/.local/bin/appstage-exec"
fi

echo "=== BUILD COMPLETE: $APP_BUNDLE ==="
