#!/bin/bash
# Builds, signs and notarizes a Nems release, and publishes it on GitHub Releases.
#
#   scripts/release.sh 1.1               build, then a draft release on GitHub
#   scripts/release.sh 1.1 --publish     build, then publish right away
#   scripts/release.sh 1.1 --no-publish  build only (a dry run)
#   scripts/release.sh 1.1 --publish-only [--publish]
#                                        upload what an earlier run built, e.g. after
#                                        `gh` failed past the slow notarization
#
# Output, in build/release/<version>/ (all four go on the release):
#   Nems-<version>.dmg   the download, signed, notarized and stapled
#   Nems.dmg             the same, under the name behind the website's link:
#                        https://github.com/<repo>/releases/latest/download/Nems.dmg
#   Nems-<version>.zip   the update Sparkle installs, signed with the Sparkle key
#   appcast.xml          the update feed; the app reads it from
#                        https://github.com/<repo>/releases/latest/download/appcast.xml
#
# A draft isn't the "latest" release: the website's link and every installed copy's
# update move to this version only once it's published (on GitHub, or
# `gh release edit v<version> --draft=false --repo <repo>`).
#
# One-time setup:
#   - Config/Secrets.xcconfig and Config/release.env, from the *.example files next to
#     them, with NEMS_UPDATE_FEED_URL and NEMS_UPDATE_PUBLIC_KEY set;
#   - `brew install gh`, then `gh auth login`;
#   - dmgbuild, which makes the disk image: `uv tool install dmgbuild` (or pipx);
#   - Sparkle's signing key, made once in the login keychain, under its own account so
#     it's Nems's alone (SPARKLE_ACCOUNT in Config/release.env):
#       build/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys --account nems
#     It prints the public key for NEMS_UPDATE_PUBLIC_KEY. Back the private key up
#     (`generate_keys --account nems -x <file>`, somewhere safe): without it, installed
#     copies can never be updated again;
#   - a notarytool keychain profile (see Config/release.env.example).
set -euo pipefail

usage() { echo "usage: scripts/release.sh <version, e.g. 1.1> [--publish | --no-publish | --publish-only [--publish]]" >&2; exit 2; }
VERSION="${1:-}"; [[ -n "$VERSION" ]] || usage; shift
[[ "$VERSION" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]] || { echo "The version is like 1.1 or 1.1.2, not “${VERSION}”." >&2; exit 2; }
BUILD=1 PUBLISH=1 DRAFT=1
for flag in "$@"; do
    case "$flag" in
        --publish) DRAFT=0 ;;
        --no-publish) PUBLISH=0 ;;
        --publish-only) BUILD=0 ;;
        *) usage ;;
    esac
done
[[ $BUILD == 1 || $PUBLISH == 1 ]] || usage

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
fail() { echo "error: $*" >&2; exit 1; }
step() { echo; echo "==> $*"; }

# MARK: - Settings

[[ -f Config/Secrets.xcconfig ]] || fail "missing Config/Secrets.xcconfig (copy Config/Secrets.example.xcconfig)."
[[ -f Config/release.env ]] || fail "missing Config/release.env (copy Config/release.env.example)."
# shellcheck source=/dev/null
source Config/release.env
: "${DEVELOPER_ID_IDENTITY:?set in Config/release.env}"
: "${NOTARY_PROFILE:?set in Config/release.env}"
: "${GITHUB_REPOSITORY:?set in Config/release.env (owner/name)}"
DOWNLOAD_BASE_URL="${DOWNLOAD_BASE_URL:-https://github.com/$GITHUB_REPOSITORY/releases/download}"
SPARKLE_ACCOUNT="${SPARKLE_ACCOUNT:-nems}"

setting() { grep -E "^[[:space:]]*$1[[:space:]]*=" Config/Secrets.xcconfig | tail -1 | sed -E 's/^[^=]*=[[:space:]]*//; s/\$\(\)//g; s/[[:space:]]+$//'; }
TEAM_ID="$(setting NEMS_TEAM_ID)"
FEED_URL="$(setting NEMS_UPDATE_FEED_URL)"
PUBLIC_KEY="$(setting NEMS_UPDATE_PUBLIC_KEY)"
[[ -n "$TEAM_ID" ]] || fail "NEMS_TEAM_ID is empty in Config/Secrets.xcconfig."
# A copy built without these can never update itself: its users would have to reinstall.
[[ -n "$FEED_URL" ]] || fail "NEMS_UPDATE_FEED_URL is empty in Config/Secrets.xcconfig (https:/\$()/github.com/$GITHUB_REPOSITORY/releases/latest/download/appcast.xml)."
[[ -n "$PUBLIC_KEY" ]] || fail "NEMS_UPDATE_PUBLIC_KEY is empty in Config/Secrets.xcconfig (see the setup at the top of scripts/release.sh)."
EXPECTED_FEED="https://github.com/$GITHUB_REPOSITORY/releases/latest/download/appcast.xml"
[[ "$FEED_URL" == "$EXPECTED_FEED" ]] || echo "warning: the update feed is $FEED_URL, not this repository's $EXPECTED_FEED." >&2

OUT="$ROOT/build/release/$VERSION"
WORK="$ROOT/build/release-work"
DERIVED="$ROOT/build/DerivedData"
TAG="v$VERSION"
DMG="Nems-$VERSION.dmg"
ZIP="Nems-$VERSION.zip"

# MARK: - Before the long part

if [[ $PUBLISH == 1 ]]; then
    command -v gh >/dev/null || fail "gh isn't installed (brew install gh)."
    gh auth status >/dev/null 2>&1 || fail "gh isn't signed in (gh auth login)."
    gh release view "$TAG" --repo "$GITHUB_REPOSITORY" >/dev/null 2>&1 \
        && fail "$GITHUB_REPOSITORY already has a release $TAG."
fi

if [[ $BUILD == 1 ]]; then
    command -v dmgbuild >/dev/null || fail "dmgbuild isn't installed (uv tool install dmgbuild)."
    if ! git diff --quiet || ! git diff --cached --quiet; then
        [[ $PUBLISH == 0 ]] || fail "uncommitted changes: a release is built from a commit (the tag points at it)."
        echo "warning: uncommitted changes; fine for a dry run." >&2
    fi
    COMMIT="$(git rev-parse HEAD)"
    if [[ $PUBLISH == 1 ]]; then
        gh api "repos/$GITHUB_REPOSITORY/commits/$COMMIT" --silent 2>/dev/null \
            || fail "commit ${COMMIT:0:7} isn't on $GITHUB_REPOSITORY yet: push it first."
    fi

    step "Checking the Sparkle key"
    xcodebuild -resolvePackageDependencies -project Nems.xcodeproj -scheme Nems -derivedDataPath "$DERIVED" -quiet
    SPARKLE_BIN="$(find "$DERIVED/SourcePackages/artifacts" -type d -path '*Sparkle/bin' | head -1)"
    [[ -x "$SPARKLE_BIN/generate_appcast" ]] || fail "Sparkle's tools not found under $DERIVED."
    if [[ -z "${SPARKLE_PRIVATE_KEY_FILE:-}" ]]; then
        KEYCHAIN_KEY="$("$SPARKLE_BIN/generate_keys" --account "$SPARKLE_ACCOUNT" -p 2>/dev/null)" \
            || fail "no Sparkle key for account “${SPARKLE_ACCOUNT}” in the login keychain: run $SPARKLE_BIN/generate_keys --account $SPARKLE_ACCOUNT once."
        [[ "$KEYCHAIN_KEY" == "$PUBLIC_KEY" ]] \
            || fail "the Sparkle key in the keychain doesn't match NEMS_UPDATE_PUBLIC_KEY: installed copies would refuse the update."
    fi
fi

# Waits for Apple's notary service; stops with its log when it doesn't accept the file.
notarize() {
    local file="$1" result id status
    echo "Waiting for Apple's notary service (usually a few minutes)…"
    result="$(xcrun notarytool submit "$file" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json)"
    id="$(plutil -extract id raw - <<<"$result" 2>/dev/null || true)"
    status="$(plutil -extract status raw - <<<"$result" 2>/dev/null || true)"
    if [[ "$status" != "Accepted" ]]; then
        echo "$result" >&2
        [[ -n "$id" ]] && xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" >&2 || true
        fail "notarization of $(basename "$file") ended as “${status:-unknown}”."
    fi
}

# Fails unless the disk image's window has its background picture and large icons:
# reads them back from its .DS_Store (the "icvp" record, a property list).
check_dmg_window() {
    local mount
    mount="$(mktemp -d)"
    hdiutil attach -quiet -nobrowse -readonly -mountpoint "$mount" "$1"
    python3 - "$mount/.DS_Store" <<'PY' || { hdiutil detach -quiet "$mount"; fail "the disk image's window has no background or the wrong icon size."; }
import plistlib, struct, sys
data = open(sys.argv[1], "rb").read()
start = data.find(b"icvpblob") + 8
length = struct.unpack(">I", data[start:start + 4])[0]
view = plistlib.loads(data[start + 4:start + 4 + length])
print(f"window: background type {view.get('backgroundType')}, icon size {view.get('iconSize')}")
sys.exit(0 if view.get("backgroundType") == 2 and "backgroundImageAlias" in view and view.get("iconSize") == 128 else 1)
PY
    hdiutil detach -quiet "$mount"
}

# MARK: - Build

if [[ $BUILD == 1 ]]; then
    # Sparkle compares CFBundleVersion: a timestamp always goes up.
    BUILD_NUMBER="$(date -u +%Y%m%d%H%M)"
    rm -rf "$WORK" "$OUT"; mkdir -p "$WORK" "$OUT"

    step "Archiving Nems $VERSION ($BUILD_NUMBER)"
    xcodebuild archive \
        -project Nems.xcodeproj -scheme Nems -configuration Release \
        -destination 'generic/platform=macOS' \
        -derivedDataPath "$DERIVED" \
        -archivePath "$WORK/Nems.xcarchive" \
        MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
        -quiet

    step "Exporting with Developer ID"
    cat > "$WORK/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key><string>developer-id</string>
    <key>teamID</key><string>$TEAM_ID</string>
    <key>signingStyle</key><string>manual</string>
    <key>signingCertificate</key><string>$DEVELOPER_ID_IDENTITY</string>
</dict>
</plist>
EOF
    xcodebuild -exportArchive -archivePath "$WORK/Nems.xcarchive" \
        -exportOptionsPlist "$WORK/ExportOptions.plist" -exportPath "$WORK/export" -quiet
    APP="$WORK/export/Nems.app"
    BUILT_FEED="$(/usr/libexec/PlistBuddy -c 'Print NemsUpdateFeedURL' "$APP/Contents/Info.plist" 2>/dev/null || true)"
    [[ "$BUILT_FEED" == "$FEED_URL" ]] || fail "the built app's update feed is “${BUILT_FEED}”, not $FEED_URL."

    step "Notarizing the app"
    ditto -c -k --keepParent "$APP" "$WORK/notarize.zip"
    notarize "$WORK/notarize.zip"
    xcrun stapler staple -q "$APP"
    spctl --assess --type execute "$APP" || fail "Gatekeeper doesn't accept the app."

    step "The update archive"
    ditto -c -k --keepParent "$APP" "$OUT/$ZIP"

    step "The disk image"
    # One file with both resolutions, so the window is sharp on Retina screens.
    tiffutil -cathidpicheck Packaging/dmg/background.png Packaging/dmg/background@2x.png -out "$WORK/background.tiff" >/dev/null
    # The window's layout is in Packaging/dmg/settings.py.
    dmgbuild -s Packaging/dmg/settings.py -D app="$APP" -D background="$WORK/background.tiff" "Nems" "$OUT/$DMG"
    check_dmg_window "$OUT/$DMG"
    codesign --force --sign "$DEVELOPER_ID_IDENTITY" --timestamp "$OUT/$DMG"
    step "Notarizing the disk image"
    notarize "$OUT/$DMG"
    xcrun stapler staple -q "$OUT/$DMG"
    spctl --assess --type open --context context:primary-signature "$OUT/$DMG" \
        || fail "Gatekeeper doesn't accept the disk image."
    cp "$OUT/$DMG" "$OUT/Nems.dmg"

    step "The update feed"
    # Only this version: Sparkle needs the newest, and --download-url-prefix would give
    # older archives this release's address.
    mkdir -p "$WORK/appcast"
    cp "$OUT/$ZIP" "$WORK/appcast/"
    KEY_ARGS=(--account "$SPARKLE_ACCOUNT")
    [[ -n "${SPARKLE_PRIVATE_KEY_FILE:-}" ]] && KEY_ARGS=(--ed-key-file "$SPARKLE_PRIVATE_KEY_FILE")
    "$SPARKLE_BIN/generate_appcast" ${KEY_ARGS[@]+"${KEY_ARGS[@]}"} \
        --download-url-prefix "${DOWNLOAD_BASE_URL%/}/$TAG/" \
        --link "https://github.com/$GITHUB_REPOSITORY" \
        "$WORK/appcast"
    cp "$WORK/appcast/appcast.xml" "$OUT/appcast.xml"
    grep -q 'sparkle:edSignature' "$OUT/appcast.xml" || fail "the appcast has no Sparkle signature."
    grep -q "${DOWNLOAD_BASE_URL%/}/$TAG/$ZIP" "$OUT/appcast.xml" || fail "the appcast doesn't point at $TAG/$ZIP."

    echo "$COMMIT" > "$OUT/commit"
    step "Built in $OUT"
    ls -lh "$OUT"
fi

# MARK: - Publish

if [[ $PUBLISH == 1 ]]; then
    for file in "$DMG" Nems.dmg "$ZIP" appcast.xml commit; do
        [[ -f "$OUT/$file" ]] || fail "missing $OUT/$file: build it first (without --publish-only)."
    done
    COMMIT="$(cat "$OUT/commit")"
    step "Creating the GitHub release $TAG on $GITHUB_REPOSITORY$([[ $DRAFT == 1 ]] && echo " (draft)")"
    DRAFT_ARGS=()
    [[ $DRAFT == 1 ]] && DRAFT_ARGS=(--draft)
    gh release create "$TAG" \
        "$OUT/$DMG" "$OUT/Nems.dmg" "$OUT/$ZIP" "$OUT/appcast.xml" \
        --repo "$GITHUB_REPOSITORY" \
        --target "$COMMIT" \
        --title "Nems $VERSION" \
        --generate-notes \
        ${DRAFT_ARGS[@]+"${DRAFT_ARGS[@]}"}
    if [[ $DRAFT == 1 ]]; then
        echo
        echo "Draft ready. Publish it when the notes look right:"
        echo "  gh release edit $TAG --draft=false --repo $GITHUB_REPOSITORY"
    fi
fi
