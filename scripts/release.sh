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
#   ./scripts/release.sh <version> [--notes-file <path>] [--dry-run] [--no-rust] [--overwrite]
#
# Examples:
#   ./scripts/release.sh 0.2.1 --notes-file docs/release-notes-0.2.0.md
#   ./scripts/release.sh 0.2.1 --dry-run
#   ./scripts/release.sh 0.2.1 --overwrite --no-rust
#
# --dry-run: bumps + builds + fixed-cert signs + makes zip/DMG locally, but skips
#            commit, tag, push, GitHub Release and appcast, reverting project.yml
#            afterwards so the tree stays clean.
# --no-rust: skip building the Rust core (assumes ../pcsuite-rs lib already built).
# --overwrite: allow re-publishing an existing tag / GitHub release of the SAME
#            version: overwrites the release assets with --clobber AND replaces
#            (not duplicates) the matching appcast.xml item. Without this flag,
#            an existing tag or release aborts in pre-flight before any build
#            or upload, so assets can never be clobbered without appcast sync.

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
OVERWRITE=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --notes-file) NOTES_FILE="${2:?--notes-file needs a path}"; shift 2 ;;
        --dry-run)    DRY_RUN=true; shift ;;
        --no-rust)    BUILD_RUST=false; shift ;;
        --overwrite)  OVERWRITE=true; shift ;;
        -h|--help)    sed -n '1,45p' "$0"; exit 0 ;;
        -*)           echo "Unknown flag: $1" >&2; exit 1 ;;
        *)
            if [[ -z "$VERSION" ]]; then VERSION="$1"; shift
            else echo "Unexpected positional: $1" >&2; exit 1; fi
            ;;
    esac
done

usage() {
    echo "Usage: $0 <version X.Y.Z[.W]> [--notes-file PATH] [--dry-run] [--no-rust] [--overwrite]" >&2
    exit 1
}
[[ -n "$VERSION" ]] || usage
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] \
    || { echo "ERROR: version must be X.Y.Z or X.Y.Z.W (got '$VERSION')" >&2; exit 1; }

TAG="v${VERSION}"
TITLE="v${VERSION}"
DIST_DIR="dist/${TAG}"
APP="${DIST_DIR}/${PRODUCT}.app"
echo "==> Version $VERSION • Tag $TAG"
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
# sign_update only accepts a 32-byte seed (or 96-byte legacy blob); local key files
# are often 64 bytes (seed || publicKey), so normalize to the 32-byte seed here.
PRIVATE_KEY="$(printf '%s' "$PRIVATE_KEY" | python3 -c '
import sys, base64
raw = base64.b64decode(sys.stdin.read().strip())
if len(raw) == 64:
    raw = raw[:32]
if len(raw) != 32:
    sys.exit("ERROR: Sparkle private key must decode to 32 (seed) or 64 (seed+pub) bytes")
print(base64.b64encode(raw).decode())
')" || exit 1

# Derive the public key with CryptoKit and require it to match SUPublicEDKey:
# sign_update --verify only proves signature/private-key self-consistency, not
# that the installed app can verify the feed.
PUB_CHECK_DIR="$(mktemp -d)"
PUB_CHECK_SWIFT="$PUB_CHECK_DIR/pubcheck.swift"
cat > "$PUB_CHECK_SWIFT" <<'SWIFT'
import Foundation
import CryptoKit
let seedB64 = readLine(strippingNewline: true) ?? ""
let seed = Data(base64Encoded: seedB64.trimmingCharacters(in: .whitespacesAndNewlines))!
let expected = CommandLine.arguments[1]
do {
    let priv = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
    let derived = priv.publicKey.rawRepresentation.base64EncodedString()
    if derived != expected {
        FileHandle.standardError.write("ERROR: private key derives SUPublicEDKey \(derived), but Info.plist has \(expected)\n".data(using: .utf8)!)
        exit(1)
    }
    print("    Sparkle public key verified: \(derived)")
} catch {
    FileHandle.standardError.write("ERROR: invalid 32-byte Ed25519 seed: \(error)\n".data(using: .utf8)!)
    exit(1)
}
SWIFT
printf '%s\n' "$PRIVATE_KEY" | swift "$PUB_CHECK_SWIFT" "$ED_PUBKEY" || { rm -rf "$PUB_CHECK_DIR"; exit 1; }
rm -rf "$PUB_CHECK_DIR"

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
    TAG_EXISTS=false
    if git rev-parse --verify "refs/tags/${TAG}" >/dev/null 2>&1 \
        || git ls-remote --tags origin "refs/tags/${TAG}" | grep -q "refs/tags/${TAG}$"; then
        TAG_EXISTS=true
    fi
    RELEASE_EXISTS=false
    if gh release view "$TAG" --repo "$GH_REPO" >/dev/null 2>&1; then
        RELEASE_EXISTS=true
    fi
    if [[ "$TAG_EXISTS" == "true" || "$RELEASE_EXISTS" == "true" ]]; then
        if [[ "$OVERWRITE" != "true" ]]; then
            echo "ERROR: ${TAG} already exists (tag=${TAG_EXISTS}, GitHub release=${RELEASE_EXISTS})." >&2
            echo "       Bump to a new version, or pass --overwrite to re-publish and update appcast." >&2
            exit 1
        fi
        echo "==> --overwrite: will re-publish existing ${TAG} and replace its appcast item"
    fi
fi

# Sync baseline BEFORE computing next_build / asset names so two machines do not
# derive colliding build numbers from stale local project.yml, and build
# reproducibly from the remote main tip.
if [[ "$DRY_RUN" == "false" ]]; then
    echo "==> Syncing local main with origin/main before version bump"
    git pull --rebase origin main
fi
current_short=$(grep -E 'MARKETING_VERSION:' project.yml | head -1 | sed -E 's/.*"([^"]+)".*/\1/')
current_build=$(grep -E 'CURRENT_PROJECT_VERSION:' project.yml | head -1 | sed -E 's/.*"([0-9]+)".*/\1/')
next_build=$((current_build + 1))
# Immutable per-build asset names; upload NEVER uses --clobber, so a name collision
# fails safely instead of overwriting a zip an existing appcast item points to.
ZIP_ASSET="${PRODUCT}-${VERSION}-b${next_build}.zip"
DMG_ASSET="${PRODUCT}-${VERSION}-b${next_build}.dmg"
ZIP="${DIST_DIR}/${ZIP_ASSET}"
DMG="${DIST_DIR}/${DMG_ASSET}"
echo "==> Assets: $ZIP_ASSET + $DMG_ASSET"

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

# ── Bump version in project.yml (snapshot + trap BEFORE first edit) ──



# Snapshot-based revert (NOT `git checkout -- project.yml`) so a --dry-run on a
# tree that already had local edits to project.yml cannot discard user changes.
PROJECT_YML_SNAPSHOT="$(mktemp)"
cp project.yml "$PROJECT_YML_SNAPSHOT"
BUMP_COMMITTED=false
revert_bump() {
    if [[ -n "${PROJECT_YML_SNAPSHOT:-}" && -f "$PROJECT_YML_SNAPSHOT" ]]; then
        cp "$PROJECT_YML_SNAPSHOT" project.yml
        rm -f "$PROJECT_YML_SNAPSHOT"
        PROJECT_YML_SNAPSHOT=""
    fi
    xcodegen >/dev/null 2>&1 || true
}
NOTES_MD_FILE=""
APPCAST_STAGED=""
on_exit() {
    local rc=$?
    trap - EXIT INT TERM
    if [[ "${BUMP_COMMITTED:-false}" != "true" && -n "${PROJECT_YML_SNAPSHOT:-}" && -f "$PROJECT_YML_SNAPSHOT" ]]; then
        echo "==> Release did not commit; restoring original project.yml snapshot." >&2
        revert_bump
    fi
    rm -f "${NOTES_MD_FILE:-}" "${APPCAST_STAGED:-}" "${PROJECT_YML_SNAPSHOT:-}" 2>/dev/null || true
    exit "$rc"
}
trap on_exit EXIT
trap 'exit 130' INT TERM
echo "==> Version bump ${current_short} (build ${current_build}) → ${VERSION} (build ${next_build})"
sed -i.bak -E "s/(MARKETING_VERSION: )\"[^\"]+\"/\\1\"${VERSION}\"/" project.yml
sed -i.bak -E "s/(CURRENT_PROJECT_VERSION: )\"[^\"]+\"/\\1\"${next_build}\"/" project.yml
rm -f project.yml.bak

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
# ── Sign zip with EdDSA + pre-build/validate appcast BEFORE touching GitHub ──
echo "==> Signing ${ZIP_ASSET} with fork Sparkle EdDSA key"
SIGN_LINE="$(printf '%s\n' "$PRIVATE_KEY" | "$SIGN_UPDATE" --ed-key-file - "$ZIP")"
ED_SIG="$(echo "$SIGN_LINE" | sed -E 's/.*sparkle:edSignature="([^"]+)".*/\1/')"
ASSET_LEN="$(echo "$SIGN_LINE" | sed -E 's/.*length="([^"]+)".*/\1/')"
EXPECTED_LEN="$(stat -f%z "$ZIP")"
if [[ -z "$ED_SIG" || -z "$ASSET_LEN" || "$ED_SIG" == "$SIGN_LINE" || "$ASSET_LEN" != "$EXPECTED_LEN" ]]; then
    echo "ERROR: failed to sign zip or length mismatch: $SIGN_LINE (expected length $EXPECTED_LEN)" >&2
    revert_bump
    exit 1
fi
printf '%s\n' "$PRIVATE_KEY" | "$SIGN_UPDATE" --verify --ed-key-file - "$ZIP" "$ED_SIG" \
    || { echo "ERROR: sign_update self-verification failed; aborting before release." >&2; revert_bump; exit 1; }

DOWNLOAD_URL="https://github.com/${GH_REPO}/releases/download/${TAG}/${ZIP_ASSET}"
RELEASE_LINK="https://github.com/${GH_REPO}/releases/tag/${TAG}"

NOTES_MD_FILE="$(mktemp)"
if [[ -n "$NOTES_FILE" ]]; then
    cat "$NOTES_FILE" > "$NOTES_MD_FILE"
else
    PREV_TAG="$(git describe --tags --abbrev=0 "${TAG}^" 2>/dev/null || true)"
    git log ${PREV_TAG:+"${PREV_TAG}..${TAG}"} --no-merges --pretty='- %s' \
        | grep -vE '^- (release|appcast)' > "$NOTES_MD_FILE" || true
fi
[[ -s "$NOTES_MD_FILE" ]] || printf -- '- %s\n' "$TITLE" > "$NOTES_MD_FILE"

# Build + validate appcast from current $APPCAST base (callable again after rebase
# so concurrent feed entries merged by rebase are preserved).
build_staged_appcast() {
    local out="$1"
    cp "$APPCAST" "$out"
    python3 - "$out" "$VERSION" <<'PYDEDUP'
import sys, re
path, version = sys.argv[1], sys.argv[2]
s = open(path).read()
items = re.findall(r'\s*<item>.*?</item>', s, flags=re.S)
removed = 0
for item in items:
    if f'<sparkle:shortVersionString>{version}</sparkle:shortVersionString>' in item:
        s = s.replace(item, '', 1)
        removed += 1
open(path, 'w').write(s)
if removed:
    print(f"==> Replacing {removed} existing appcast item(s) for {version}")
PYDEDUP
    python3 scripts/insert_appcast_item.py "$out" "$TAG" "$VERSION" "$next_build" \
        "$ED_SIG" "$ASSET_LEN" "$DOWNLOAD_URL" "$RELEASE_LINK" "" "$NOTES_MD_FILE"
    xmllint --noout "$out"
}

# Pre-validate appcast BEFORE any upload.
APPCAST_STAGED="$(mktemp)"
if ! build_staged_appcast "$APPCAST_STAGED"; then
    echo "ERROR: staged appcast invalid; aborting before release." >&2
    revert_bump
    exit 1
fi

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
BUMP_COMMITTED=true
git pull --rebase origin main
git push origin HEAD:main

echo "==> Tagging ${TAG}"
if git rev-parse --verify "refs/tags/${TAG}" >/dev/null 2>&1; then
    git tag -d "$TAG" >/dev/null
fi
git tag -a "$TAG" -m "$TAG"
if [[ "$OVERWRITE" == "true" ]]; then
    git push -f origin "$TAG"
else
    git push origin "$TAG"
fi

if gh release view "$TAG" --repo "$GH_REPO" >/dev/null 2>&1; then
    if [[ "$OVERWRITE" != "true" ]]; then
        echo "ERROR: GitHub release ${TAG} appeared while building; refusing to overwrite without --overwrite." >&2
        exit 1
    fi
    # Never pass --clobber: assets are named per build, so a name collision
    # aborts here rather than overwriting a zip an existing feed item references.
    echo "==> GitHub release ${TAG} exists — uploading new build assets (no clobber)"
    gh release upload "$TAG" --repo "$GH_REPO" "$ZIP" "$DMG"
    if [[ -n "$NOTES_FILE" ]]; then
        gh release edit "$TAG" --repo "$GH_REPO" --notes-file "$NOTES_FILE"
    fi
else
    echo "==> Creating GitHub release on ${GH_REPO}"
    if [[ -n "$NOTES_FILE" ]]; then
        gh release create "$TAG" --repo "$GH_REPO" --title "$TITLE" --notes-file "$NOTES_FILE" "$ZIP" "$DMG"
    else
        gh release create "$TAG" --repo "$GH_REPO" --title "$TITLE" --generate-notes "$ZIP" "$DMG"
    fi
fi

# Assets are now on GitHub: re-stage appcast from the rebased feed (preserving any
# concurrent entries pulled in by rebase), then commit and push.
echo "==> Publishing ${APPCAST}"
if ! build_staged_appcast "$APPCAST_STAGED"; then
    echo "ERROR: post-rebase appcast staging failed; run release again to restore feed." >&2
    exit 1
fi
cp "$APPCAST_STAGED" "$APPCAST"
xmllint --noout "$APPCAST" || { echo "ERROR: $APPCAST is not valid XML after copy!" >&2; exit 1; }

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
