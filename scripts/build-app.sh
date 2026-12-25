#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
APP_DIR="${REPO_ROOT}/dist/ClashPulse.app"
CONTENTS_DIR="${APP_DIR}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
ICON_SRC="${REPO_ROOT}/Assets/AppIcon.icns"

cd "${REPO_ROOT}"

echo "[build-app] Building ClashPulseApp (release)..."
swift build -c release --product ClashPulseApp

BIN_DIR="$(swift build -c release --show-bin-path)"
BINARY="${BIN_DIR}/ClashPulseApp"

if [[ ! -x "${BINARY}" ]]; then
    echo "[build-app] Error: release binary not found at ${BINARY}" >&2
    exit 1
fi

if [[ ! -f "${ICON_SRC}" ]]; then
    echo "[build-app] Error: app icon not found at ${ICON_SRC}" >&2
    exit 1
fi

echo "[build-app] Assembling ${APP_DIR}..."
rm -rf "${APP_DIR}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

cp "${BINARY}" "${MACOS_DIR}/ClashPulseApp"
chmod +x "${MACOS_DIR}/ClashPulseApp"
cp "${ICON_SRC}" "${RESOURCES_DIR}/AppIcon.icns"

printf 'APPL????' > "${CONTENTS_DIR}/PkgInfo"

cat > "${CONTENTS_DIR}/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>ClashPulse</string>
    <key>CFBundleExecutable</key>
    <string>ClashPulseApp</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.clashpulse.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>ClashPulse</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.2.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

echo "[build-app] Ad-hoc signing ${APP_DIR}..."
codesign --force --deep --sign - "${APP_DIR}"

echo "[build-app] Verifying code signature..."
codesign --verify --deep --strict --verbose=2 "${APP_DIR}"

echo "[build-app] Done: ${APP_DIR}"
