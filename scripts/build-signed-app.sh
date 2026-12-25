#!/bin/zsh

set -euo pipefail

ROOT="${0:A:h:h}"
IDENTITY="${ZIGKVM_SIGNING_IDENTITY:-ZigKVM Local Signing}"
BUNDLE_ID="${ZIGKVM_BUNDLE_ID:-local.zigkvm}"
INSTALLED_APP="${ZIGKVM_INSTALLED_APP:-$HOME/Applications/ZigKVM.app}"
SHORT_VERSION="${ZIGKVM_VERSION:-1.0.0}"

fail() {
    print -u2 "error: $*"
    exit 1
}

[[ "$(uname -s)" == "Darwin" ]] || fail "this script requires macOS"
[[ "$SHORT_VERSION" =~ '^[0-9]+(\.[0-9]+){0,2}$' ]] || fail "ZIGKVM_VERSION must contain one to three numeric components"
[[ "$BUNDLE_ID" =~ '^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$' ]] || fail "ZIGKVM_BUNDLE_ID must be a conservative reverse-DNS name"

for tool in zig codesign security plutil git openssl shasum awk; do
    command -v "$tool" >/dev/null 2>&1 || fail "required tool not found: $tool"
done

security find-key -s -t private -l "$IDENTITY" >/dev/null 2>&1 || fail "no private key named '$IDENTITY' was found"

cd "$ROOT"
zig build test
zig build

BUILD_NUMBER="$(git rev-list --count HEAD)"
GIT_REVISION="$(git rev-parse --short HEAD)"
if [[ -n "$(git status --porcelain)" ]]; then
    GIT_REVISION="${GIT_REVISION}-dirty"
fi

STAGING="$(mktemp -d "$ROOT/zig-out/signed-app.XXXXXX")"
trap 'exit_status=$?; if (( exit_status != 0 )); then rm -rf "$STAGING"; fi' EXIT
APP_DIR="$STAGING/ZigKVM.app"

security find-certificate -c "$IDENTITY" -p > "$STAGING/signing-cert.pem"
CERT_COUNT="$(grep -c -- '-----BEGIN CERTIFICATE-----' "$STAGING/signing-cert.pem")"
[[ "$CERT_COUNT" == "1" ]] || fail "expected exactly one certificate named '$IDENTITY', found $CERT_COUNT"
CERT_HASH="$(openssl x509 -in "$STAGING/signing-cert.pem" -outform DER | shasum -a 1 | awk '{print $1}')"
CERT_HASH="$(print -r -- "$CERT_HASH" | tr 'A-F' 'a-f')"
[[ "$CERT_HASH" =~ '^[0-9a-f]{40}$' ]] || fail "could not hash the signing certificate"

EXPECTED_REQUIREMENT="identifier \"$BUNDLE_ID\" and certificate leaf = H\"$CERT_HASH\""
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp "$ROOT/scripts/app/Info.plist" "$APP_DIR/Contents/Info.plist"
cp "$ROOT/zig-out/bin/zigkvm" "$APP_DIR/Contents/MacOS/zigkvm"
cp "$ROOT/ZigKVM.icns" "$APP_DIR/Contents/Resources/ZigKVM.icns"
plutil -replace CFBundleIdentifier -string "$BUNDLE_ID" "$APP_DIR/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$SHORT_VERSION" "$APP_DIR/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$BUILD_NUMBER" "$APP_DIR/Contents/Info.plist"
plutil -replace ZigKVMGitRevision -string "$GIT_REVISION" "$APP_DIR/Contents/Info.plist"
plutil -replace ZigKVMDesignatedRequirement -string "$EXPECTED_REQUIREMENT" "$APP_DIR/Contents/Info.plist"
plutil -lint "$APP_DIR/Contents/Info.plist"

codesign --force --options runtime --sign "$CERT_HASH" --identifier "$BUNDLE_ID" -r "=designated => $EXPECTED_REQUIREMENT" "$APP_DIR"
codesign --verify --deep --strict --verbose=2 "$APP_DIR"
ACTUAL_REQUIREMENT="$(codesign -d -r- "$APP_DIR" 2>&1 | awk '/^designated => / { sub(/^designated => /, ""); print }')"
[[ -n "$ACTUAL_REQUIREMENT" && "$ACTUAL_REQUIREMENT" != *$'\n'* ]] || fail "expected exactly one explicit designated requirement"
[[ "$ACTUAL_REQUIREMENT" == "$EXPECTED_REQUIREMENT" ]] || fail "unexpected designated requirement: $ACTUAL_REQUIREMENT"

REQUIREMENT_CHANGED=0
if [[ -d "$INSTALLED_APP" ]]; then
    INSTALLED_REQUIREMENT="$(codesign -d -r- "$INSTALLED_APP" 2>&1 | awk '/^designated => / { sub(/^designated => /, ""); print }')" || fail "cannot read the installed designated requirement"
    [[ "$ACTUAL_REQUIREMENT" == "$INSTALLED_REQUIREMENT" ]] || REQUIREMENT_CHANGED=1
fi
if (( REQUIREMENT_CHANGED )) && [[ "${ZIGKVM_ALLOW_REQUIREMENT_CHANGE:-0}" != "1" ]]; then
    fail "the designated requirement differs from $INSTALLED_APP; refusing to build an update unless ZIGKVM_ALLOW_REQUIREMENT_CHANGE=1 is set"
fi

print "Signed app: $APP_DIR"
print "Designated requirement: $ACTUAL_REQUIREMENT"
if (( REQUIREMENT_CHANGED )); then
    print "Warning: the requirement changed; Input Monitoring must be granted again after installation."
elif [[ -d "$INSTALLED_APP" ]]; then
    print "The requirement matches the installed app; its permission grant should be retained."
else
    print "No installed app was found at $INSTALLED_APP; Input Monitoring must be granted after installation."
fi
print "The running LaunchAgent was not changed. Follow the signed-app installation steps in README.md."
