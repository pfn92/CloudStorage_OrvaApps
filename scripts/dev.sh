#!/usr/bin/env bash
# Developer commands for CloudDrive. Used by VS Code tasks; also runnable directly.
#   ./scripts/dev.sh check | generate | build | run | logs | test | status | clean
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

# Personal settings (team ID, bundle ID) live in config.local, which is git-ignored.
if [[ -f config.local ]]; then
  # shellcheck disable=SC1091
  source config.local
fi

APP_NAME="CloudDrive"
DERIVED="$ROOT/build"
PRODUCT="$DERIVED/Build/Products/Debug/$APP_NAME.app"
INSTALL_DIR="${INSTALL_DIR:-/Applications}"
LOG_SUBSYSTEM="app.clouddrive"

fail() { echo "error: $*" >&2; exit 1; }

# Google redirects sign-in to the reversed client ID, e.g.
# 123-abc.apps.googleusercontent.com → com.googleusercontent.apps.123-abc
GOOGLE_REDIRECT_SCHEME="$(printf '%s' "${GOOGLE_CLIENT_ID:-}" | awk -F. '{ for (i = NF; i > 0; i--) printf "%s%s", $i, (i > 1 ? "." : "") }')"
# Microsoft redirects sign-in to msal<client ID>://auth.
MICROSOFT_REDIRECT_SCHEME=""
if [[ -n "${MICROSOFT_CLIENT_ID:-}" ]]; then
  MICROSOFT_REDIRECT_SCHEME="msal$(printf '%s' "$MICROSOFT_CLIENT_ID" | tr '[:upper:]' '[:lower:]')"
fi
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

require_config() {
  [[ -n "${DEVELOPMENT_TEAM:-}" ]] || fail "DEVELOPMENT_TEAM is not set. Copy config.local.example to config.local and fill it in."
  [[ -n "${APP_BUNDLE_ID:-}" ]] || fail "APP_BUNDLE_ID is not set in config.local."
}

cmd_check() {
  local ok=1
  if xcodebuild -version >/dev/null 2>&1; then
    echo "✓ Xcode: $(xcodebuild -version | head -1)"
  else
    echo "✗ Xcode not active. Install Xcode from the App Store, then run:"
    echo "    sudo xcode-select -s /Applications/Xcode.app/Contents/Developer"
    ok=0
  fi
  if command -v xcodegen >/dev/null; then echo "✓ XcodeGen"; else echo "✗ XcodeGen missing: brew install xcodegen"; ok=0; fi
  if [[ -n "${DEVELOPMENT_TEAM:-}" ]]; then echo "✓ DEVELOPMENT_TEAM=$DEVELOPMENT_TEAM"; else echo "✗ config.local missing DEVELOPMENT_TEAM"; ok=0; fi
  if [[ -n "${APP_BUNDLE_ID:-}" ]]; then echo "✓ APP_BUNDLE_ID=$APP_BUNDLE_ID"; else echo "✗ config.local missing APP_BUNDLE_ID"; ok=0; fi
  if [[ "${GOOGLE_CLIENT_ID:-}" == *.apps.googleusercontent.com ]]; then
    echo "✓ GOOGLE_CLIENT_ID set"
  else
    echo "• GOOGLE_CLIENT_ID not set (optional until you connect Google Drive; see README)"
  fi
  if [[ -n "${MICROSOFT_CLIENT_ID:-}" ]]; then
    echo "✓ MICROSOFT_CLIENT_ID set"
  else
    echo "• MICROSOFT_CLIENT_ID not set (optional until you connect OneDrive; see README)"
  fi
  [[ $ok == 1 ]] && echo "All set." || exit 1
}

cmd_generate() {
  command -v xcodegen >/dev/null || fail "XcodeGen missing: brew install xcodegen"
  xcodegen generate --spec project.yml --quiet
  echo "Generated $APP_NAME.xcodeproj"
}

cmd_build() {
  require_config
  cmd_generate
  xcodebuild \
    -project "$APP_NAME.xcodeproj" \
    -scheme "$APP_NAME" \
    -configuration Debug \
    -derivedDataPath "$DERIVED" \
    -allowProvisioningUpdates \
    DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" \
    APP_BUNDLE_ID="$APP_BUNDLE_ID" \
    GOOGLE_CLIENT_ID="${GOOGLE_CLIENT_ID:-}" \
    GOOGLE_REDIRECT_SCHEME="$GOOGLE_REDIRECT_SCHEME" \
    MICROSOFT_CLIENT_ID="${MICROSOFT_CLIENT_ID:-}" \
    MICROSOFT_REDIRECT_SCHEME="$MICROSOFT_REDIRECT_SCHEME" \
    build | { command -v xcbeautify >/dev/null && xcbeautify || cat; }
  echo "Built $PRODUCT"
}

cmd_run() {
  cmd_build
  # File Provider extensions register most reliably from /Applications.
  pkill -x "$APP_NAME" 2>/dev/null || true
  rm -rf "${INSTALL_DIR:?}/$APP_NAME.app"
  ditto "$PRODUCT" "$INSTALL_DIR/$APP_NAME.app"
  # Make sure sign-in redirects open the installed copy, not the one in build/ or a
  # release build (scripts/build-macos.sh): they register the same URL schemes.
  "$LSREGISTER" -u "$PRODUCT" 2>/dev/null || true
  "$LSREGISTER" -u "$ROOT/build-release/Build/Products/Release/$APP_NAME.app" 2>/dev/null || true
  "$LSREGISTER" -f "$INSTALL_DIR/$APP_NAME.app" 2>/dev/null || true
  open "$INSTALL_DIR/$APP_NAME.app"
  echo "Launched $INSTALL_DIR/$APP_NAME.app. Look for the drive icon in the menu bar."
}

cmd_logs() {
  echo "Streaming logs for $LOG_SUBSYSTEM (Ctrl-C to stop)…"
  log stream --level debug --style compact --predicate "subsystem == \"$LOG_SUBSYSTEM\""
}

cmd_test() {
  swift test --package-path Packages/SyncCore
}

cmd_status() {
  echo "Registered File Provider extensions matching CloudDrive:"
  pluginkit -m -v -p com.apple.fileprovider-nonui | grep -i clouddrive || echo "  (none: run the app from /Applications first)"
}

cmd_clean() {
  rm -rf "$DERIVED" "$APP_NAME.xcodeproj" Packages/SyncCore/.build
  echo "Cleaned build outputs."
}

case "${1:-}" in
  check|generate|build|run|logs|test|status|clean) "cmd_$1" ;;
  *) echo "usage: $0 {check|generate|build|run|logs|test|status|clean}"; exit 2 ;;
esac
