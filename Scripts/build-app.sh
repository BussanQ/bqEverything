#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
output=".build/app/EverythingMac.app"
identity="${SIGN_IDENTITY:-EverythingMac}"
python="${PYTHON:-python3}"
if ! "$python" -c 'from PIL import Image; Image.Resampling.LANCZOS' 2>/dev/null; then
    env_dir=".build/icons-env"
    if [[ ! -x "$env_dir/bin/python3" ]]; then
        "$python" -m venv "$env_dir"
    fi
    python="$env_dir/bin/python3"
    if ! "$python" -c 'from PIL import Image; Image.Resampling.LANCZOS' 2>/dev/null; then
        "$python" -m pip install --disable-pip-version-check 'Pillow>=9.1'
    fi
fi
"$python" Scripts/generate-icons.py
swift build -c release
bin_dir="$(swift build -c release --show-bin-path)"
# Start with an empty bundle. Publish only after the signature and privacy checks pass.
mkdir -p .build/app
stage="$(mktemp -d .build/app/.package.XXXXXXXX)"
trap 'rm -r "$stage"' EXIT
app="$stage/EverythingMac.app"
executable="$app/Contents/MacOS/EverythingMac"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 "$bin_dir/EverythingMac" "$executable"
if codesign --display "$executable" >/dev/null 2>&1; then
    codesign --remove-signature "$executable"
fi
xcrun strip -S "$executable"
# SwiftPM may add an absolute Xcode toolchain path even in release builds.
rpaths="$(xcrun otool -l "$executable" | awk '
    $1 == "cmd" { in_rpath = ($2 == "LC_RPATH") }
    in_rpath && $1 == "path" {
        sub(/^[[:space:]]*path /, "")
        sub(/ \(offset [0-9]+\)$/, "")
        print
    }')"
while IFS= read -r path; do
    case "$path" in
        /System/*|/usr/lib/*) ;;
        /*) xcrun install_name_tool -delete_rpath "$path" "$executable" ;;
    esac
done <<< "$rpaths"
install -m 644 .build/icons/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleName</key><string>EverythingMac</string>
  <key>CFBundleDisplayName</key><string>EverythingMac</string>
  <key>CFBundleExecutable</key><string>EverythingMac</string>
  <key>CFBundleIdentifier</key><string>local.everythingmac.app</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSSupportsAutomaticTermination</key><false/>
  <key>NSSupportsSuddenTermination</key><false/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST
plutil -lint "$app/Contents/Info.plist"
if [[ "$identity" != "-" ]]; then
    identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"
    if ! grep -Fq -- "$identity" <<< "$identities"; then
        echo "找不到签名身份 ${identity}，回退到临时签名。重新构建后可能需要重新授予完全磁盘访问权限。" >&2
        identity="-"
    fi
fi
codesign --force --sign "$identity" --timestamp=none "$app"
codesign --verify --strict --verbose=2 "$app"
"$python" Scripts/verify-app.py "$app"
if [[ -e "$output" ]]; then
    mv "$output" "$stage/previous.app"
fi
if ! mv "$app" "$output"; then
    if [[ -e "$stage/previous.app" ]]; then mv "$stage/previous.app" "$output"; fi
    exit 1
fi
echo "Built $output"
