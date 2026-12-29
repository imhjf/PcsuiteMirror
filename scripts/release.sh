#!/usr/bin/env bash
# scripts/release.sh — fork local release for imhjf/PcsuiteMirror.
#
# Builds the Release .app (unsigned by Xcode, then signed with a FIXED code-signing
# certificate — self-signed or Developer ID, NO notarization needed — so macOS
# TCC/notification permissions stay bound to the stable cert across updates),
# creates zip + DMG, bumps CURRENT_PROJECT_VERSION (build number) by 1, commits
# the bump, tags v<VERSION>, pushes to origin, publishes a GitHub Release on
# imhjf/PcsuiteMirror, signs the zip with the fork's Sparkle Ed25519 private key,
# and commits + pushes an updated appcast.xml so Sparkle clients can auto-update.
#
# Fixed code-signing identity (never falls back to ad-hoc `-`):
#   CODESIGN_IDENTITY — common name or SHA-1 of a codesigning cert in keychain
#                       (default: "PcsuiteMirror Local Sign").
#   SIGN_CERT_P12 / SIGN_CERT_P12_PASSWORD — optional .p12 bundle to import into
#                       the default keychain (authorized for /usr/bin/codesign).
#
# Sparkle Ed25519 private key (base64, never commit it) is read from, in order:
#   1. SPARKLE_EDDSA_PRIVATE_KEY environment variable (base64 string), or
#   2. $SPARKLE_EDDSA_KEY_FILE if set, or
#   3. ~/.config/pcsuitemirror/eddsa-private-key.txt
# Its public half MUST match SUPublicEDKey in Config/Info.plist.
#
# Rust core: built from ../pcsuite-rs (must be imhjf/pcsuite-rs with our fixes).
# Requires: full Xcode selected (xcodebuild + license accepted), xcodegen, cargo,
#           gh (authenticated with push/release access to origin).
#
# Usage:
#   ./scripts/release.sh <version> [--notes-file <path>] [--dry-run] [--no-rust]
#
# Examples:
#   ./scripts/release.sh 0.2.1 --notes-file docs/release-notes-0.2.0.md
#   ./scripts/release.sh 0.2.1 --dry-run
#
# --dry-run: bumps + builds + fixed-cert signs + makes zip/DMG locally, but skips
#            commit, tag, push, GitHub Release and appcast, reverting project.yml
#            afterwards so the tree stays clean.
# --no-rust: skip building the Rust core (assumes ../pcsuite-rs lib already built).

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

SCHEME="PcsuiteMirror"
PROJECT="PcsuiteMirror.xcodeproj"
PRODUCT="PcsuiteMirror"
RUST_DIR="../pcsuite-rs"
RUST_BUILD="${RUST_DIR}/crates/pcsuite-ffi/build-macos.sh"
BUILD_DIR="build/DD"
GH_REPO="imhjf/PcsuiteMirror"
APPCAST="appcast.xml"
SU_PLIST="Config/Info.plist"
SPARKLE_BIN_DIR="${BUILD_DIR}/SourcePackages/artifacts/sparkle/Sparkle/bin"

VERSION=""
NOTES_FILE=""
DRY_RUN=false
BUILD_RUST=true

while [[ $# -gt 0 ]]; do
    case "$1" in
        --notes-file) NOTES_FILE="${2:?--notes-file needs a path}"; shift 2 ;;
        --dry-run)    DRY_RUN=true; shift ;;
        --no-rust)    BUILD_RUST=false; shift ;;
        -h|--help)    sed -n '1,32p' "$0"; exit 0 ;;
        -*)           echo "Unknown flag: $1" >&2; exit 1 ;;
        *)
            if [[ -z "$VERSION" ]]; then VERSION="$1"; shift
            else echo "Unexpected positional: $1" >&2; exit 1; fi
            ;;
    esac
done

usage() {
    echo "Usage: $0 <version X.Y.Z[.W]> [--notes-file PATH] [--dry-run] [--no-rust]" >&2
    exit 1
}
[[ -n "$VERSION" ]] || usage
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] \
    || { echo "ERROR: version must be X.Y.Z or X.Y.Z.W (got '$VERSION')" >&2; exit 1; }

TAG="v${VERSION}"
TITLE="v${VERSION}"
DIST_DIR="dist/${TAG}"
ZIP_ASSET="${PRODUCT}-${VERSION}.zip"
DMG_ASSET="${PRODUCT}-${VERSION}.dmg"
ZIP="${DIST_DIR}/${ZIP_ASSET}"
DMG="${DIST_DIR}/${DMG_ASSET}"
APP="${DIST_DIR}/${PRODUCT}.app"

echo "==> Version $VERSION • Tag $TAG • Assets $ZIP_ASSET + $DMG_ASSET"
echo "==> Fixed-certificate signing (not Apple-notarized unless using Developer ID + notary)"

# ── Pre-flight ──────────────────────────────────────────────────────
echo "==> Pre-flight checks"
[[ -f project.yml ]] || { echo "ERROR: project.yml missing (run from repo)" >&2; exit 1; }
[[ -x "$RUST_BUILD" ]] || { echo "ERROR: Rust build script missing at $RUST_BUILD (clone imhjf/pcsuite-rs next to this repo)" >&2; exit 1; }
command -v xcodegen  >/dev/null || { echo "ERROR: xcodegen missing (brew install xcodegen)" >&2; exit 1; }
command -v xcodebuild >/dev/null || { echo "ERROR: xcodebuild missing (install full Xcode)" >&2; exit 1; }
command -v cargo     >/dev/null || { echo "ERROR: cargo missing (brew install rust)" >&2; exit 1; }

if ! xcodebuild -version >/dev/null 2>&1; then
    echo "ERROR: xcodebuild cannot run. Run: sudo xcode-select -s /Applications/Xcode.app/Contents/Developer && sudo xcodebuild -license accept && xcodebuild -runFirstLaunch" >&2
    exit 1
fi

ED_PUBKEY="$(plutil -extract SUPublicEDKey raw -o - "$SU_PLIST" 2>/dev/null || true)"
[[ -n "$ED_PUBKEY" ]] || { echo "ERROR: SUPublicEDKey missing from $SU_PLIST" >&2; exit 1; }
[[ -f "$APPCAST" ]] || { echo "ERROR: $APPCAST missing" >&2; exit 1; }
grep -q "BEGIN-ITEMS" "$APPCAST" || { echo "ERROR: $APPCAST has no BEGIN-ITEMS marker" >&2; exit 1; }
grep -q "imhjf/PcsuiteMirror" "$APPCAST" || echo "WARN: $APPCAST items may reference a non-fork repo — check before releasing."

resolve_private_key() {
    if [[ -n "${SPARKLE_EDDSA_PRIVATE_KEY:-}" ]]; then
        printf '%s' "$SPARKLE_EDDSA_PRIVATE_KEY"
        return 0
    fi
    local key_file="${SPARKLE_EDDSA_KEY_FILE:-$HOME/.config/pcsuitemirror/eddsa-private-key.txt}"
    [[ -f "$key_file" ]] || { echo "ERROR: Sparkle private key not found. Put the base64 key in $key_file (chmod 600), or set SPARKLE_EDDSA_PRIVATE_KEY." >&2; return 1; }
    tr -d '[:space:]' < "$key_file"
}

resolve_sign_identity() {
    if [[ -n "${SIGN_CERT_P12:-}" ]]; then
        [[ -f "$SIGN_CERT_P12" ]] || { echo "ERROR: SIGN_CERT_P12 not found: $SIGN_CERT_P12" >&2; return 1; }
        security import "$SIGN_CERT_P12" -P "${SIGN_CERT_P12_PASSWORD:-}" -T /usr/bin/codesign >/dev/null \
            || { echo "ERROR: failed to import $SIGN_CERT_P12 (wrong password?)" >&2; return 1; }
        # Self-signed certs are ignored by find-identity -p codesigning until trusted for code signing.
        local cert_pem_tmp ident_hint
        ident_hint="${CODESIGN_IDENTITY:-PcsuiteMirror Local Sign}"
        if [[ "$ident_hint" != *.[0-9A-Fa-f]* ]] && [[ ! "$ident_hint" =~ ^[0-9A-Fa-f]{40}$ ]]; then
            cert_pem_tmp="$(mktemp)"
            if security find-certificate -c "$ident_hint" -p > "$cert_pem_tmp" 2>/dev/null && [[ -s "$cert_pem_tmp" ]]; then
                security add-trusted-cert -r trustRoot -p codeSign "$cert_pem_tmp" >/dev/null 2>&1 || true
            fi
            rm -f "$cert_pem_tmp"
        fi
    fi
    local ident="${CODESIGN_IDENTITY:-PcsuiteMirror Local Sign}" hash line
    line="$(security find-identity -v -p codesigning 2>/dev/null | grep -F "\"${ident}\"" | head -1 || true)"
    if [[ -z "$line" && "$ident" =~ ^[0-9A-Fa-f]{40}$ ]]; then
        line="$(security find-identity -v -p codesigning 2>/dev/null | grep -i "$ident" | head -1 || true)"
    fi
    [[ -n "$line" ]] || {
        echo "ERROR: codesigning identity '${ident}' not found in keychain (refusing ad-hoc fallback)." >&2
        echo "       Create a self-signed Code Signing cert named 'PcsuiteMirror Local Sign' in Keychain Access," >&2
        echo "       or set CODESIGN_IDENTITY=<existing cert name>, or set SIGN_CERT_P12=/path/to/cert.p12." >&2
        return 1
    }
    hash="$(echo "$line" | awk '{print $2}')"
    printf '%s\n' "$hash"
}

SIGN_HASH="$(resolve_sign_identity)" || exit 1
CERT_INFO="$(security find-identity -v -p codesigning | grep -i "$SIGN_HASH" | head -1)"
echo "    codesign identity: $CERT_INFO"

PRIVATE_KEY="$(resolve_private_key)" || exit 1
[[ -n "$PRIVATE_KEY" ]] || { echo "ERROR: Sparkle private key is empty" >&2; exit 1; }

if [[ -n "$NOTES_FILE" ]]; then
    [[ -f "$NOTES_FILE" ]] || { echo "ERROR: --notes-file not found: $NOTES_FILE" >&2; exit 1; }
fi

if [[ "$DRY_RUN" == "false" ]]; then
    command -v gh >/dev/null || { echo "ERROR: gh missing (brew install gh)" >&2; exit 1; }
    gh auth status >/dev/null 2>&1 || { echo "ERROR: gh not authenticated. Run 'gh auth login'." >&2; exit 1; }
    [[ -z "$(git status --porcelain)" ]] \
        || { echo "ERROR: working tree dirty. Commit or stash first." >&2; git status --short >&2; exit 1; }
    BRANCH="$(git rev-parse --abbrev-ref HEAD)"
    [[ "$BRANCH" == "main" ]] || { echo "ERROR: non-dry-run release must run on main (currently '$BRANCH')." >&2; exit 1; }
    if git rev-parse --verify "refs/tags/${TAG}" >/dev/null 2>&1 \
        || git ls-remote --tags origin "${TAG}" | grep -q "refs/tags/${TAG}$"; then
        echo "ERROR: tag ${TAG} already exists locally or on origin." >&2; exit 1
    fi
fi

# Regenerate project and fetch Sparkle tools before resolving versions.
xcodegen >/dev/null
echo "==> Resolving SPM packages (Sparkle sign_update)"
xcodebuild -project "$PROJECT" -scheme "$SCHEME" -derivedDataPath "$BUILD_DIR" \
    -resolvePackageDependencies >/dev/null
SIGN_UPDATE="${SPARKLE_BIN_DIR}/sign_update"
[[ -x "$SIGN_UPDATE" ]] || { echo "ERROR: sign_update not at $SIGN_UPDATE" >&2; exit 1; }

if [[ "$BUILD_RUST" == "true" ]]; then
    echo "==> Building Rust core ($RUST_BUILD)"
    "$RUST_BUILD"
fi

# ── Bump version in project.yml ─────────────────────────────────────
current_short=$(grep -E 'MARKETING_VERSION:' project.yml | head -1 | sed -E 's/.*"([^"]+)".*/\1/')
current_build=$(grep -E 'CURRENT_PROJECT_VERSION:' project.yml | head -1 | sed -E 's/.*"([0-9]+)".*/\1/')
next_build=$((current_build + 1))

echo "==> Version bump ${current_short} (build ${current_build}) → ${VERSION} (build ${next_build})"
sed -i.bak -E "s/(MARKETING_VERSION: )\"[^\"]+\"/\\1\"${VERSION}\"/" project.yml
sed -i.bak -E "s/(CURRENT_PROJECT_VERSION: )\"[^\"]+\"/\\1\"${next_build}\"/" project.yml
rm -f project.yml.bak

revert_bump() {
    git checkout -- project.yml 2>/dev/null || true
    xcodegen >/dev/null 2>&1 || true
}
trap 'echo "ERROR: release aborted; reverting project.yml." >&2; revert_bump' ERR

xcodegen >/dev/null

# ── Build the Release .app (Xcode unsigned, then fixed-cert sign) ───
echo "==> Cleaning ${DIST_DIR}"
rm -rf "${DIST_DIR}"
mkdir -p "${DIST_DIR}"

echo "==> Building Release ${PRODUCT}.app (arch $(uname -m))"
if ! xcodebuild \
        -project "$PROJECT" \
        -scheme "$SCHEME" \
        -configuration Release \
        -derivedDataPath "$BUILD_DIR" \
        CONFIGURATION_BUILD_DIR="$ROOT/$DIST_DIR" \
        ARCHS="$(uname -m)" ONLY_ACTIVE_ARCH=YES \
        CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
        build 2>&1 | tee "${DIST_DIR}/xcodebuild.log" | grep -E "(error:|BUILD SUCCEEDED|BUILD FAILED)"; then
    echo "ERROR: Release build failed (log: ${DIST_DIR}/xcodebuild.log). Reverting version bump." >&2
    revert_bump
    exit 1
fi

[[ -d "$APP" ]] || { echo "ERROR: built app missing at $APP" >&2; revert_bump; exit 1; }
rm -rf "${DIST_DIR}/${PRODUCT}.swiftmodule" "${DIST_DIR}/${PRODUCT}.app.dSYM" "${DIST_DIR}/xcodebuild.log"

echo "==> Signing ${PRODUCT}.app with fixed identity ${SIGN_HASH} (inside-out Sparkle first)"
SPARKLE_FW="$APP/Contents/Frameworks/Sparkle.framework"
if [[ -d "$SPARKLE_FW" ]]; then
    SC_SIGN=(codesign --force --sign "$SIGN_HASH")
    [[ -f "$SPARKLE_FW/Versions/B/XPCServices/Installer.xpc" ]] && "${SC_SIGN[@]}" "$SPARKLE_FW/Versions/B/XPCServices/Installer.xpc"
    [[ -d "$SPARKLE_FW/Versions/B/XPCServices/Downloader.xpc" ]] && "${SC_SIGN[@]}" --preserve-metadata=entitlements "$SPARKLE_FW/Versions/B/XPCServices/Downloader.xpc"
    [[ -f "$SPARKLE_FW/Versions/B/Autoupdate" ]] && "${SC_SIGN[@]}" "$SPARKLE_FW/Versions/B/Autoupdate"
    [[ -d "$SPARKLE_FW/Versions/B/Updater.app" ]] && "${SC_SIGN[@]}" "$SPARKLE_FW/Versions/B/Updater.app"
    "${SC_SIGN[@]}" "$SPARKLE_FW"
fi
codesign --force --sign "$SIGN_HASH" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
codesign -dvvv "$APP" 2>&1 | grep -E "^(Authority|TeamIdentifier|Identifier|Signature)" || true

# ── Package zip + DMG (no notarization / stapling in fork-local mode) ─
echo "==> Creating ${ZIP_ASSET}"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"

echo "==> Creating ${DMG_ASSET}"
DMG_STAGE="${DIST_DIR}/.dmg-stage"
rm -rf "$DMG_STAGE"
mkdir -p "$DMG_STAGE"
ditto "$APP" "${DMG_STAGE}/${PRODUCT}.app"
ln -s /Applications "${DMG_STAGE}/Applications"
hdiutil create -volname "${PRODUCT} ${VERSION}" -srcfolder "$DMG_STAGE" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$DMG_STAGE"
trap - ERR

if [[ "$DRY_RUN" == "true" ]]; then
    echo "==> [dry-run] Reverting version bump; skipping commit / tag / release / appcast."
    revert_bump
    echo "    Artifacts (signed with ${SIGN_HASH}, not Apple-notarized):"
    echo "      $ZIP"
    echo "      $DMG"
    exit 0
fi

# ── Commit + push version bump, tag, GitHub Release ─────────────────
echo "==> Committing version bump and pushing main"
git add project.yml
git commit -m "release: ${VERSION} (build ${next_build})"
git pull --rebase origin main
git push origin HEAD:main

echo "==> Tagging ${TAG}"
git tag -a "$TAG" -m "$TAG"
git push origin "$TAG"

echo "==> Creating GitHub release on ${GH_REPO}"
if [[ -n "$NOTES_FILE" ]]; then
    gh release create "$TAG" --repo "$GH_REPO" --title "$TITLE" --notes-file "$NOTES_FILE" "$ZIP" "$DMG"
else
    gh release create "$TAG" --repo "$GH_REPO" --title "$TITLE" --generate-notes "$ZIP" "$DMG"
fi

# ── Sparkle: sign zip + publish appcast item ────────────────────────
echo "==> Signing ${ZIP_ASSET} with fork Sparkle EdDSA key"
SIGN_LINE="$(printf '%s\n' "$PRIVATE_KEY" | "$SIGN_UPDATE" --ed-key-file - "$ZIP")"
ED_SIG="$(echo "$SIGN_LINE" | sed -E 's/.*sparkle:edSignature="([^"]+)".*/\1/')"
ASSET_LEN="$(echo "$SIGN_LINE" | sed -E 's/.*length="([^"]+)".*/\1/')"
if [[ -z "$ED_SIG" || -z "$ASSET_LEN" || "$ED_SIG" == "$SIGN_LINE" ]]; then
    echo "ERROR: failed to parse sign_update output: $SIGN_LINE" >&2
    echo "       The GitHub release exists; fix and add the appcast item by hand." >&2
    exit 1
fi

DOWNLOAD_URL="https://github.com/${GH_REPO}/releases/download/${TAG}/${ZIP_ASSET}"
RELEASE_LINK="https://github.com/${GH_REPO}/releases/tag/${TAG}"

NOTES_MD_FILE="$(mktemp)"
trap 'rm -f "$NOTES_MD_FILE"' EXIT
if [[ -n "$NOTES_FILE" ]]; then
    cat "$NOTES_FILE" > "$NOTES_MD_FILE"
else
    PREV_TAG="$(git describe --tags --abbrev=0 "${TAG}^" 2>/dev/null || true)"
    git log ${PREV_TAG:+"${PREV_TAG}..${TAG}"} --no-merges --pretty='- %s' \
        | grep -vE '^- (release|appcast)' > "$NOTES_MD_FILE" || true
fi
[[ -s "$NOTES_MD_FILE" ]] || printf -- '- %s\n' "$TITLE" > "$NOTES_MD_FILE"

echo "==> Updating ${APPCAST}"
python3 scripts/insert_appcast_item.py "$APPCAST" "$TAG" "$VERSION" "$next_build" \
    "$ED_SIG" "$ASSET_LEN" "$DOWNLOAD_URL" "$RELEASE_LINK" "" "$NOTES_MD_FILE"
xmllint --noout "$APPCAST" || { echo "ERROR: $APPCAST is not valid XML — not pushing." >&2; exit 1; }

git add "$APPCAST"
git commit -m "appcast: ${TAG}"
git pull --rebase origin main
git push origin HEAD:main

echo
echo "================================================================"
echo "Release ${TAG} published (signed with fixed cert ${SIGN_HASH}; TCC stays stable across builds signed by this cert)"
echo "  .zip : ${ZIP}"
echo "  .dmg : ${DMG}"
echo "  URL  : ${RELEASE_LINK}"
echo "  feed : https://raw.githubusercontent.com/${GH_REPO}/main/${APPCAST}"
echo "  Note : clients on upstream signature/pubkey must install this zip once manually."
echo "================================================================"
