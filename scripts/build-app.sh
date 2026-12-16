#!/bin/sh
# Builds MacControl.app as a universal (Apple silicon + Intel) app in .build/app.
#   sh scripts/build-app.sh          ad-hoc signed, for testing on this Mac
#   sh scripts/build-app.sh --sign   signed with Developer ID for distribution; sh scripts/notarize.sh then
#                                    notarizes it and makes the DMG
# The identity comes from MACCONTROL_SIGN_IDENTITY, defaulting to the project's Developer ID.
set -eu

project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
sign=0
for arg in "$@"; do
  case "$arg" in
    --sign) sign=1 ;;
    *) echo "Unknown option: $arg (use --sign)" >&2; exit 2 ;;
  esac
done
identity="${MACCONTROL_SIGN_IDENTITY:-Developer ID Application: chienchung Yu (LYK4LV2859)}"
bundle_id="tw.com.eaman.MacControl"
out="$project_dir/.build/app"
app="$out/MacControl.app"
cache="$project_dir/.build/module-cache"
version=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$project_dir/App/Info.plist")

if [ "$sign" = 1 ] && ! security find-identity -v -p codesigning | grep -Fq "\"$identity\""; then
  echo "The signing identity \"$identity\" is not in the keychain." >&2
  echo "Import the Developer ID certificate and its private key first (see docs/APP.md)." >&2
  exit 1
fi

rm -rf "$out"
mkdir -p "$out/obj" "$cache"

# Builds one universal executable from the given sources.
universal() {
  name=$1; shift
  for arch in arm64 x86_64; do
    swiftc -O -parse-as-library -module-cache-path "$cache" -target "$arch-apple-macos14" \
      "$@" -o "$out/obj/$name-$arch"
  done
  lipo -create "$out/obj/$name-arm64" "$out/obj/$name-x86_64" -output "$out/obj/$name"
}

# MacControl.app alone owns the private CGVirtualDisplay object. Keep the Objective-C ARC shim out of
# MacControlHelper so only the menu app can create or release the virtual display lifecycle.
universal_app() {
  name=$1; shift
  sdk=$(xcrun --sdk macosx --show-sdk-path)
  for arch in arm64 x86_64; do
    xcrun --sdk macosx clang -fobjc-arc -target "$arch-apple-macos14" -isysroot "$sdk" \
      -c "$project_dir/App/Sources/AgentDisplayPrivateAPI.m" -o "$out/obj/AgentDisplayPrivateAPI-$arch.o"
    swiftc -O -parse-as-library -module-cache-path "$cache" -target "$arch-apple-macos14" \
      "$@" "$out/obj/AgentDisplayPrivateAPI-$arch.o" -o "$out/obj/$name-$arch"
  done
  lipo -create "$out/obj/$name-arm64" "$out/obj/$name-x86_64" -output "$out/obj/$name"
}

version_source=$(sh "$project_dir/scripts/write-version.sh" "$out/obj")
universal mac-control-mcp "$project_dir"/Sources/MacControl/*.swift "$project_dir"/Sources/Shared/*.swift "$version_source"
universal mac-exec-mcp "$project_dir"/Sources/MacExec/*.swift "$project_dir"/Sources/Shared/*.swift "$version_source"
universal mac-control-browser-host "$project_dir"/Sources/BrowserHost/*.swift "$project_dir/Sources/Shared/BrowserNativeWire.swift" "$project_dir/Sources/Shared/Cancellation.swift"
. "$project_dir/scripts/sources.sh"
(
  set -- "$project_dir"/App/Sources/*.swift
  set -f; IFS=$line_break
  universal_app MacControl "$@" $(project_files "$app_sandbox_sources")
)

mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources/sandbox"
cp "$project_dir/App/Info.plist" "$app/Contents/Info.plist"
cp "$out/obj/MacControl" "$app/Contents/MacOS/MacControl"
cp "$out/obj/mac-exec-mcp" "$app/Contents/Helpers/"
# Keep a signed helper app in the bundle as the source copied into Application Support on first use, where it
# has an independent TCC identity under Accessibility and Screen Recording.
helper="$app/Contents/Helpers/MacControlHelper.app"
mkdir -p "$helper/Contents/MacOS" "$helper/Contents/Resources"
cp "$project_dir/App/HelperInfo.plist" "$helper/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" \
  -c "Set :CFBundleVersion $(/usr/libexec/PlistBuddy -c "Print CFBundleVersion" "$project_dir/App/Info.plist")" \
  "$helper/Contents/Info.plist"
cp "$out/obj/mac-control-mcp" "$helper/Contents/MacOS/mac-control-mcp"
cp "$out/obj/mac-control-browser-host" "$helper/Contents/MacOS/mac-control-browser-host"
cp "$project_dir/App/AppIcon.icns" "$helper/Contents/Resources/AppIcon.icns"
cp "$project_dir/THIRD_PARTY_NOTICES.md" "$helper/Contents/Resources/THIRD_PARTY_NOTICES.md"
cp "$project_dir/sandbox/Dockerfile" "$app/Contents/Resources/sandbox/Dockerfile"
cp "$project_dir/App/AppIcon.icns" "$app/Contents/Resources/AppIcon.icns"
# Translations are kept as JSON; a binary plist is a valid .strings file and needs no escaping.
for table in "$project_dir"/App/Localization/*.json; do
  language=$(basename "$table" .json)
  mkdir -p "$app/Contents/Resources/$language.lproj"
  plutil -convert binary1 -o "$app/Contents/Resources/$language.lproj/Localizable.strings" "$table"
  mkdir -p "$helper/Contents/Resources/$language.lproj"
  plutil -convert binary1 -o "$helper/Contents/Resources/$language.lproj/Localizable.strings" "$table"
done
rm -rf "$out/obj"

if [ "$sign" = 1 ]; then
  signer="$identity"
  extra="--timestamp"
else
  signer="-"
  extra=""
fi
# Helpers first, then the app that contains them. The hardened runtime is required for notarization.
# shellcheck disable=SC2086
codesign --force --options runtime $extra --sign "$signer" -i "$bundle_id.browser-host" "$helper/Contents/MacOS/mac-control-browser-host"
# shellcheck disable=SC2086
codesign --force --options runtime $extra --entitlements "$project_dir/App/Helper.entitlements" --sign "$signer" "$helper"
# shellcheck disable=SC2086
codesign --force --options runtime $extra --sign "$signer" -i "$bundle_id.exec" "$app/Contents/Helpers/mac-exec-mcp"
# shellcheck disable=SC2086
codesign --force --options runtime $extra --sign "$signer" "$app"
codesign --verify --deep --strict "$app"
echo "Built $app ($version, $( [ "$sign" = 1 ] && echo "signed by $identity" || echo "ad-hoc signed" ))."

if [ "$sign" = 1 ]; then
  echo "Notarize it and make the DMG with: sh scripts/notarize.sh"
fi
