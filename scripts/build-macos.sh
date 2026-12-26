#!/usr/bin/env bash
# Builds CloudDrive for release and packages it as dist/CloudDrive.dmg.
#
#   ./scripts/build-macos.sh
#
# Runs in GitHub Actions (.github/workflows/release.yml) and works on any Mac.
#
# Settings come from the environment, or from config.local when run on your Mac:
#   APP_BUNDLE_ID, GOOGLE_CLIENT_ID, MICROSOFT_CLIENT_ID, DEVELOPMENT_TEAM
#   BUILD_NUMBER                  optional; CFBundleVersion (Actions passes the run number)
#
# Signing happens only when MACOS_SIGNING_IDENTITY is set, e.g.
#   MACOS_SIGNING_IDENTITY="Developer ID Application: Your Name (TEAMID)"
#   APP_PROFILE_SPECIFIER, EXTENSION_PROFILE_SPECIFIER   names of the Developer ID provisioning profiles
#   NOTARY_KEY_PATH, NOTARY_KEY_ID, NOTARY_ISSUER_ID     App Store Connect API key, to notarize
# Without it the app is only ad-hoc signed: it opens, but the drive can't load
# (File Provider and the shared App Group need a real signature). The script says
# so and writes SIGNED=false to $GITHUB_OUTPUT so the release is marked as a prerelease.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

if [[ -f config.local ]]; then
  # Values already in the environment win over config.local.
  while IFS='=' read -r key value; do
    [[ "$key" =~ ^[A-Z_]+$ ]] || continue
    [[ -n "${!key:-}" ]] || export "$key=$value"
  done < <(grep -E '^[A-Z_]+=' config.local)
fi

APP_NAME="CloudDrive"
DERIVED="$ROOT/build-release"
APP="$DERIVED/Build/Products/Release/$APP_NAME.app"
DIST="$ROOT/dist"
DMG="$DIST/$APP_NAME.dmg"

LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

fail() { echo "error: $*" >&2; exit 1; }
note() { echo "==> $*"; }

[[ -n "${APP_BUNDLE_ID:-}" ]] || fail "APP_BUNDLE_ID is not set"
command -v xcodegen >/dev/null || fail "XcodeGen missing: brew install xcodegen"

GOOGLE_REDIRECT_SCHEME="$(printf '%s' "${GOOGLE_CLIENT_ID:-}" | awk -F. '{ for (i = NF; i > 0; i--) printf "%s%s", $i, (i > 1 ? "." : "") }')"
MICROSOFT_REDIRECT_SCHEME=""
if [[ -n "${MICROSOFT_CLIENT_ID:-}" ]]; then
  MICROSOFT_REDIRECT_SCHEME="msal$(printf '%s' "$MICROSOFT_CLIENT_ID" | tr '[:upper:]' '[:lower:]')"
fi

VERSION="$(sed -nE 's/^ *MARKETING_VERSION: *"?([^"]+)"?.*/\1/p' project.yml | head -1)"
[[ -n "$VERSION" ]] || fail "MARKETING_VERSION not found in project.yml"
note "Building $APP_NAME $VERSION (build ${BUILD_NUMBER:-1})"

SIGNED=false
if [[ -n "${MACOS_SIGNING_IDENTITY:-}" ]]; then
  [[ -n "${DEVELOPMENT_TEAM:-}" ]] || fail "DEVELOPMENT_TEAM is required to sign"
  [[ -n "${APP_PROFILE_SPECIFIER:-}" && -n "${EXTENSION_PROFILE_SPECIFIER:-}" ]] \
    || fail "APP_PROFILE_SPECIFIER and EXTENSION_PROFILE_SPECIFIER are required to sign"
  SIGNED=true
  SIGNING_SETTINGS=(
    CODE_SIGN_STYLE=Manual
    "CODE_SIGN_IDENTITY=$MACOS_SIGNING_IDENTITY"
    DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM"
    APP_PROFILE_SPECIFIER="$APP_PROFILE_SPECIFIER"
    EXTENSION_PROFILE_SPECIFIER="$EXTENSION_PROFILE_SPECIFIER"
    "OTHER_CODE_SIGN_FLAGS=--timestamp"
  )
else
  note "MACOS_SIGNING_IDENTITY not set: building UNSIGNED (the drive won't load on any Mac)"
  SIGNING_SETTINGS=(CODE_SIGNING_ALLOWED=NO DEVELOPMENT_TEAM="${DEVELOPMENT_TEAM:-}")
fi

note "Generating the Xcode project"
xcodegen generate --spec project.yml --quiet

note "Building (Release)"
rm -rf "$DERIVED"
xcodebuild \
  -project "$APP_NAME.xcodeproj" \
  -scheme "$APP_NAME" \
  -configuration Release \
  -derivedDataPath "$DERIVED" \
  -destination "generic/platform=macOS" \
  APP_BUNDLE_ID="$APP_BUNDLE_ID" \
  GOOGLE_CLIENT_ID="${GOOGLE_CLIENT_ID:-}" \
  GOOGLE_REDIRECT_SCHEME="$GOOGLE_REDIRECT_SCHEME" \
  MICROSOFT_CLIENT_ID="${MICROSOFT_CLIENT_ID:-}" \
  MICROSOFT_REDIRECT_SCHEME="$MICROSOFT_REDIRECT_SCHEME" \
  MARKETING_VERSION="$VERSION" \
  CURRENT_PROJECT_VERSION="${BUILD_NUMBER:-1}" \
  "${SIGNING_SETTINGS[@]}" \
  build | { command -v xcbeautify >/dev/null && xcbeautify || cat; }
[[ -d "$APP" ]] || fail "build finished but $APP is missing"
# This copy has the same sign-in URL schemes as the installed app. If macOS knows
# about it, it may hand a Google or Microsoft sign-in reply to this copy instead,
# and sign-in in the real app never finishes. Only the DMG is wanted from here.
"$LSREGISTER" -u "$APP" 2>/dev/null || true

if [[ "$SIGNED" == true ]]; then
  note "Checking the signature"
  codesign --verify --deep --strict --verbose=2 "$APP"
else
  # Apple silicon won't open an app with no signature at all; ad-hoc is the minimum.
  note "Ad-hoc signing"
  codesign --force --deep --sign - "$APP"
fi

note "Creating $DMG"
rm -rf "$DIST"
mkdir -p "$DIST"
if command -v create-dmg >/dev/null; then
  create-dmg \
    --volname "$APP_NAME" \
    --window-size 540 360 \
    --icon-size 110 \
    --icon "$APP_NAME.app" 140 170 \
    --app-drop-link 400 170 \
    --hide-extension "$APP_NAME.app" \
    --no-internet-enable \
    "$DMG" "$APP" \
    || [[ -f "$DMG" ]] # create-dmg exits 2 when it only couldn't set the window layout
else
  note "create-dmg not installed: using hdiutil"
  STAGING="$(mktemp -d)"
  cp -R "$APP" "$STAGING/"
  ln -s /Applications "$STAGING/Applications"
  hdiutil create -volname "$APP_NAME" -srcfolder "$STAGING" -fs HFS+ -format UDZO -ov "$DMG"
  rm -rf "$STAGING"
fi
[[ -f "$DMG" ]] || fail "no DMG was created"

if [[ "$SIGNED" == true ]]; then
  codesign --sign "$MACOS_SIGNING_IDENTITY" --timestamp "$DMG"
  if [[ -n "${NOTARY_KEY_PATH:-}" && -n "${NOTARY_KEY_ID:-}" && -n "${NOTARY_ISSUER_ID:-}" ]]; then
    note "Notarizing (this usually takes a few minutes)"
    xcrun notarytool submit "$DMG" \
      --key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID" --wait
    xcrun stapler staple "$DMG"
  else
    note "Notary key not set: signed but NOT notarized (Gatekeeper will still block it)"
    SIGNED=false
  fi
fi

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  echo "SIGNED=$SIGNED" >> "$GITHUB_OUTPUT"
  echo "VERSION=$VERSION" >> "$GITHUB_OUTPUT"
fi
note "Done: $DMG ($(du -h "$DMG" | cut -f1)), signed and notarized: $SIGNED"
