#!/bin/sh
set -eu

project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
out=${1:-"$project_dir/.build/browser-package-$(date +%s)"}
if [ -e "$out" ]; then
  echo "Output already exists; choose a new package path: $out" >&2
  exit 2
fi
mkdir -p "$out/chrome" "$out/firefox" "$out/safari" "$out/native-host"

copy_common() {
  destination=$1
  mkdir -p "$destination/shared" "$destination/popup" "$destination/icons"
  cp "$project_dir/BrowserExtension/shared/background-core.js" "$destination/shared/"
  cp "$project_dir/BrowserExtension/shared/dom-agent.js" "$destination/shared/"
  cp "$project_dir/BrowserExtension/popup/popup.html" "$destination/popup/"
  cp "$project_dir/BrowserExtension/popup.js" "$destination/popup/popup.js"
  sips -s format png "$project_dir/App/AppIcon.icns" --out "$destination/icons/icon128.png" >/dev/null
}

cp "$project_dir/BrowserExtension/chrome/manifest.json" "$out/chrome/manifest.json"
cp "$project_dir/BrowserExtension/chrome/background.js" "$out/chrome/background.js"
copy_common "$out/chrome"
cp "$project_dir/BrowserExtension/firefox/manifest.json" "$out/firefox/manifest.json"
cp "$project_dir/BrowserExtension/firefox/background.js" "$out/firefox/background.js"
copy_common "$out/firefox"
cp "$project_dir/BrowserExtension/safari/manifest.json" "$out/safari/manifest.json"
copy_common "$out/safari"
cp "$project_dir/BrowserExtension/safari/background-safari.js" "$out/safari/"
cp "$project_dir/BrowserExtension/popup/popup-safari.js" "$out/safari/popup/popup.js"

embedded_host="$project_dir/.build/app/MacControl.app/Contents/Helpers/MacControlHelper.app/Contents/MacOS/mac-control-browser-host"
if [ -x "$embedded_host" ]; then
  native_path="$embedded_host"
else
  swiftc -module-cache-path "$out/module-cache" -parse-as-library \
    "$project_dir/Sources/BrowserHost/main.swift" "$project_dir/Sources/Shared/BrowserNativeWire.swift" \
    "$project_dir/Sources/Shared/Cancellation.swift" \
    -o "$out/native-host/mac-control-browser-host"
  native_path=$(cd "$out/native-host" && pwd)/mac-control-browser-host
fi

chrome_id=$(python3 - "$out/chrome/manifest.json" <<'PY'
import base64, hashlib, json, sys
key = json.load(open(sys.argv[1], encoding="utf-8"))["key"]
digest = hashlib.sha256(base64.b64decode(key)).digest()[:16]
print("".join(chr(ord("a") + nibble) for byte in digest for nibble in (byte >> 4, byte & 15)))
PY
)
cat > "$out/native-host/com.openai.maccontrol.browser.chrome.json" <<EOF
{
  "name": "com.openai.maccontrol.browser.chrome",
  "description": "MacControl Chrome bridge",
  "path": "$native_path",
  "type": "stdio",
  "allowed_origins": ["chrome-extension://$chrome_id/"]
}
EOF
cat > "$out/native-host/com.openai.maccontrol.browser.firefox.json" <<EOF
{
  "name": "com.openai.maccontrol.browser.firefox",
  "description": "MacControl Firefox bridge",
  "path": "$native_path",
  "type": "stdio",
  "allowed_extensions": ["maccontrol-browser@openai.example"]
}
EOF

if command -v xcrun >/dev/null 2>&1 && xcrun --find safari-web-extension-packager >/dev/null 2>&1; then
  xcrun safari-web-extension-packager --project-location "$out/safari-project" \
    --app-name "MacControl Browser Bridge" --bundle-identifier "tw.com.eaman.maccontrol.browserbridge" \
    --swift --macos-only --copy-resources --no-open --no-prompt "$out/safari"
  safari_app="$out/safari-project/MacControl Browser Bridge"
  safari_extension="$safari_app/MacControl Browser Bridge Extension"
  cp "$project_dir/BrowserExtension/safari/SafariWebExtensionHandler.swift" "$safari_extension/SafariWebExtensionHandler.swift"
  tail -n +3 "$project_dir/Sources/Shared/Cancellation.swift" >> "$safari_extension/SafariWebExtensionHandler.swift"
  tail -n +3 "$project_dir/Sources/Shared/BrowserNativeWire.swift" >> "$safari_extension/SafariWebExtensionHandler.swift"
  cp "$project_dir/BrowserExtension/safari/AppGroup.entitlements" "$safari_extension/MacControlBrowserBridge.entitlements"
  cp "$project_dir/BrowserExtension/safari/AppGroup.entitlements" "$safari_app/MacControlBrowserBridge.entitlements"
  python3 - "$safari_app/MacControl Browser Bridge.xcodeproj/project.xcproj" <<'PY'
import sys
path = sys.argv[1]
with open(path, encoding="utf-8") as source:
    project = source.read()
replacements = [
    ('"PRODUCT_BUNDLE_IDENTIFIER": "tw.com.eaman.maccontrol.MacControl-Browser-Bridge",',
     '"PRODUCT_BUNDLE_IDENTIFIER": "tw.com.eaman.maccontrol.MacControl-Browser-Bridge",\n        "CODE_SIGN_ENTITLEMENTS": "MacControl Browser Bridge/MacControlBrowserBridge.entitlements",'),
    ('"PRODUCT_BUNDLE_IDENTIFIER": "tw.com.eaman.maccontrol.browserbridge.Extension",',
     '"PRODUCT_BUNDLE_IDENTIFIER": "tw.com.eaman.maccontrol.MacControl-Browser-Bridge.Extension",\n        "CODE_SIGN_ENTITLEMENTS": "MacControl Browser Bridge Extension/MacControlBrowserBridge.entitlements",'),
]
for old, new in replacements:
    if project.count(old) != 1:
        raise SystemExit(f"Expected one Safari target setting: {old}")
    project = project.replace(old, new)
with open(path, "w", encoding="utf-8") as destination:
    destination.write(project)
PY
  if [ "${BUILD_SAFARI_PROJECT:-0}" = 1 ]; then
    xcodebuild -quiet -project "$safari_app/MacControl Browser Bridge.xcodeproj" \
      -scheme "MacControl Browser Bridge" -configuration Debug -sdk macosx \
      -derivedDataPath "$out/safari-derived" CODE_SIGNING_ALLOWED=NO build
  fi
else
  echo "Safari packager unavailable; shared Safari extension files were staged at $out/safari" >&2
fi

printf 'Chrome extension: %s\nFirefox extension: %s\nSafari Xcode project: %s\nNative host manifests: %s/native-host\n' \
  "$out/chrome" "$out/firefox" "$out/safari-project" "$out"
