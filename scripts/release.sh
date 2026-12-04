#!/bin/bash
# Bark release pipeline: archive -> Developer ID export -> notarize -> staple
# -> verify -> Sparkle-sign -> appcast -> GitHub Release + gh-pages.
#
# Usage:
#   ./scripts/release.sh --check                 preflight only (is this machine release-ready?)
# Every non-check run (staged or --publish) must start on main, clean, with HEAD pushed to origin/main.
#   ./scripts/release.sh 1.0.0                   build + notarize + stage locally, push NOTHING
#   ./scripts/release.sh 1.0.0 --publish         the real thing: commit, tag, GH Release, appcast
#   ./scripts/release.sh 1.0.0 --publish --notes "Fixed X"
#
# One-time machine setup (both interactive, Apple ID required):
#   1. Xcode > Settings > Accounts: sign in to the LAB37 team (the export uses Xcode cloud signing)
#   2. xcrun notarytool store-credentials AC_NOTARY --key AuthKey_XXX.p8 --key-id XXX --issuer <uuid>
set -euo pipefail

cd "$(dirname "$0")/.."

TEAM_ID="4D2U237VRC"
PROFILE="AC_NOTARY"
REPO="delarc0/bark-mac"
LOG=/tmp/bark-release.log
# The key pair Bark and Oswald share, as a file: the login keychain's copy cannot be read by an unattended run.
ED_KEY="$HOME/.config/sparkle/oswald-ed25519.key"

bold() { printf '  \033[1m%s\033[0m\n' "$*"; }
step() { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
STAGED=0
PUB_STEP=0
fail() {
  printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2
  [ "$STAGED" = 1 ] && printf 'To reset staged changes: git checkout -- project.yml distribution/appcast.xml BarkKit/Package.resolved\n' >&2
  [ "$PUB_STEP" -gt 0 ] && remaining_steps >&2
  exit 1
}

# After the release commit a rerun stops at "appcast already has X", so a failure prints what is left, ready to paste.
remaining_steps() {
  local wt="build/ghpages-wt"
  printf '\033[1;31mPUBLISH INCOMPLETE:\033[0m the "Release %s" commit exists; do not rerun release.sh. Paste what is left (it stops at the first step that fails):\n' "$VERSION"
  printf '  cd %q &&\n' "$PWD"
  [ "$PUB_STEP" -le 1 ] && printf '  git push origin main &&\n'
  [ "$PUB_STEP" -le 2 ] && printf '  gh release create %q %q %q --repo %q --title %q --notes %q &&\n' \
    "v${VERSION}" "$DMG" "$ZIP" "$REPO" "Bark ${VERSION}" "$NOTES"
  if [ "$PUB_STEP" -le 3 ]; then
    printf '  rm -rf %s && git worktree prune &&\n' "$wt"
    printf '  git fetch origin gh-pages && git worktree add --detach %s FETCH_HEAD &&\n' "$wt"
    printf '  cp distribution/appcast.xml %s/appcast.xml && touch %s/.nojekyll &&\n' "$wt" "$wt"
    printf '  git -C %s add appcast.xml .nojekyll && git -C %s commit -m %q &&\n' "$wt" "$wt" "appcast: Bark ${VERSION}"
    printf '  git -C %s push origin HEAD:refs/heads/gh-pages && git worktree remove --force %s &&\n' "$wt" "$wt"
  fi
  printf '  { gh api repos/%s/pages >/dev/null 2>&1 || gh api repos/%s/pages -X POST -f "source[branch]=gh-pages" -f "source[path]=/"; }\n' "$REPO" "$REPO"
}

# A release whose models were never uploaded would update every user into an app that cannot fetch a
# model, so every file the app's two default manifests download must answer.
check_models() {
  local model_ids model_code id model name url ok
  model_ids=$(sed -nE 's/^ *static let (general|swedish) = ModelID\.([A-Za-z0-9]+)$/\2/p' App/Models.swift)
  model_code=$(grep -v '^[[:space:]]*//' BarkKit/Sources/BarkEngine/ModelStore.swift)
  if [ "$(echo "$model_ids" | grep -c .)" != 2 ]; then
    echo "  models: could not read the app's model ids from App/Models.swift"
    PREFLIGHT_OK=0
  fi
  for id in $model_ids; do
    model=$(sed -nE "s/^ *public static let ${id} = \"([^\"]+)\"$/\1/p" <<<"$model_code")
    if [ -z "$model" ] || ! grep -q "manifest(ModelID\.${id}, published: true," <<<"$model_code"; then
      echo "  models: ${id} is not marked published in ModelStore.swift - BarkKit/scripts/publish-models.sh --upload first"
      PREFLIGHT_OK=0
      continue
    fi
    ok=1
    for name in config.json weights.safetensors tokenizer.json; do
      url="https://github.com/${REPO}/releases/download/model-${model}/${name}"
      if ! curl -fsIL --max-time 30 -o /dev/null "$url"; then
        echo "  models: ${id} not downloadable: ${url} - upload with BarkKit/scripts/publish-models.sh --upload"
        ok=0
        PREFLIGHT_OK=0
      fi
    done
    if [ "$ok" = 1 ]; then bold "models: ${id} answers for every file of the release model-${model}"; fi
  done
}

preflight() {
  step "Preflight"
  [ -f project.yml ] || fail "project.yml not found (script must live in scripts/ under the repo root)"
  command -v xcodegen >/dev/null || { echo "  xcodegen: MISSING (brew install xcodegen)"; PREFLIGHT_OK=0; }
  if security find-identity -v -p codesigning | grep -q "Developer ID Application: .*(${TEAM_ID})"; then
    bold "cert: Developer ID Application (${TEAM_ID}) in the keychain"
  else
    echo "  cert: none local; the export signs through Xcode cloud signing (needs the LAB37 team in Xcode > Accounts) and the DMG ships unsigned, notarized"
  fi
  if xcrun notarytool history --keychain-profile "$PROFILE" >/dev/null 2>&1; then
    bold "notary: keychain profile ${PROFILE} works"
  else
    echo "  notary: MISSING - xcrun notarytool store-credentials ${PROFILE} --key AuthKey.p8 --key-id <id> --issuer <uuid>"
    PREFLIGHT_OK=0
  fi
  if [ -f "$ED_KEY" ] && openssl pkeyutl -help 2>&1 | grep -q -- -rawin; then
    bold "sparkle: EdDSA private key file present, openssl can check its signature"
  else
    echo "  sparkle: no key at ${ED_KEY} (export once: generate_keys -x ${ED_KEY} && chmod 600), or openssl lacks -rawin (brew install openssl)"
    PREFLIGHT_OK=0
  fi
  if gh auth status >/dev/null 2>&1; then
    bold "gh: authenticated"
  else
    echo "  gh: NOT authenticated (gh auth login)"
    PREFLIGHT_OK=0
  fi
  check_models
  if [ -n "$(git status --porcelain)" ]; then
    echo "  git: working tree DIRTY - commit or stash first, releases must be reproducible"
    PREFLIGHT_OK=0
  else
    bold "git: clean tree at $(git rev-parse --short HEAD)"
  fi
  [ "$PREFLIGHT_OK" = 1 ] || fail "preflight failed - fix the items above"
  bold "preflight OK"
}

PREFLIGHT_OK=1
MODE_CHECK=0
PUBLISH=0
NOTES=""
VERSION=""
while [ $# -gt 0 ]; do
  case "$1" in
    --check) MODE_CHECK=1 ;;
    --publish) PUBLISH=1 ;;
    --notes) NOTES="${2:?--notes needs a value}"; shift ;;
    -*) fail "unknown flag: $1" ;;
    *) VERSION="$1" ;;
  esac
  shift
done

if [ "$MODE_CHECK" = 1 ]; then
  preflight
  exit 0
fi

[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "usage: release.sh X.Y.Z [--publish] [--notes \"...\"]"
preflight

step "Release guard (main, clean, pushed)"
BRANCH=$(git rev-parse --abbrev-ref HEAD)
[ "$BRANCH" = "main" ] || fail "releases are cut from main only (on '${BRANCH}')"
[ -z "$(git status --porcelain)" ] || fail "working tree is dirty - commit first, releases must be reproducible"
git fetch origin main >/dev/null 2>&1 || fail "could not fetch origin/main"
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || fail "HEAD is not origin/main - push (or pull) first so the release is exactly what is on main"
bold "on main at $(git rev-parse --short HEAD), matches origin/main"

step "Tests"
(cd BarkKit && swift test) >"$LOG" 2>&1 || { tail -40 "$LOG"; fail "swift test failed (full log: $LOG)"; }
bold "swift test passed"

step "Version ${VERSION}"
git rev-parse -q --verify "refs/tags/v${VERSION}" >/dev/null && fail "tag v${VERSION} already exists"
git ls-remote --exit-code --tags origin "refs/tags/v${VERSION}" >/dev/null 2>&1 && fail "tag v${VERSION} already exists on origin"
grep -q "Bark-${VERSION}.zip" distribution/appcast.xml && fail "appcast already has ${VERSION}"
CUR_BUILD=$(sed -n 's/.*CURRENT_PROJECT_VERSION: "\([0-9]*\)".*/\1/p' project.yml)
[ -n "$CUR_BUILD" ] || fail "could not read CURRENT_PROJECT_VERSION from project.yml"
BUILD=$((CUR_BUILD + 1))
STAGED=1
sed -i '' \
  -e "s/MARKETING_VERSION: \"[^\"]*\"/MARKETING_VERSION: \"${VERSION}\"/" \
  -e "s/CURRENT_PROJECT_VERSION: \"[^\"]*\"/CURRENT_PROJECT_VERSION: \"${BUILD}\"/" \
  project.yml
xcodegen >/dev/null
bold "MARKETING_VERSION=${VERSION}  CURRENT_PROJECT_VERSION=${BUILD}"

step "Archive (Release)"
rm -rf build/Bark.xcarchive build/export
xcodebuild -project Bark.xcodeproj -scheme Bark -configuration Release \
  -destination "generic/platform=macOS" \
  -derivedDataPath build -archivePath build/Bark.xcarchive \
  archive >"$LOG" 2>&1 || { tail -40 "$LOG"; fail "archive failed (full log: $LOG)"; }
# The archive adds Sparkle's pin to this tracked file; the guard above proved it clean.
git checkout -- BarkKit/Package.resolved
bold "archived"

step "Export with Developer ID"
xcodebuild -exportArchive -archivePath build/Bark.xcarchive \
  -exportPath build/export -exportOptionsPlist distribution/ExportOptions.plist -allowProvisioningUpdates \
  >>"$LOG" 2>&1 || { tail -40 "$LOG"; fail "export failed (full log: $LOG)"; }
APP="build/export/Bark.app"
[ -d "$APP" ] || fail "export produced no app"
bold "exported and re-signed with Developer ID"

# Submit a file and wait until Apple accepts it. `wait` dies on transient
# network loss while the submission keeps processing server-side, so retry it.
notarize() {
  local submit sub_id status
  submit=$(xcrun notarytool submit "$1" --keychain-profile "$PROFILE" 2>&1) || { echo "$submit"; fail "notarytool submit failed for $1"; }
  sub_id=$(echo "$submit" | awk '/^  id:/ {print $2; exit}')
  [ -n "$sub_id" ] || { echo "$submit"; fail "no submission id in notarytool output"; }
  bold "submitted ${sub_id} ($1), waiting (a team's first submissions can take up to an hour)"
  for attempt in $(seq 1 40); do
    xcrun notarytool wait "$sub_id" --keychain-profile "$PROFILE" && break
    echo "  wait dropped (attempt ${attempt}, likely a network blip), retrying in 30s"
    sleep 30
  done
  status=$(xcrun notarytool info "$sub_id" --keychain-profile "$PROFILE" 2>&1 | awk '/status:/ {print $2; exit}')
  if [ "$status" != "Accepted" ]; then
    xcrun notarytool log "$sub_id" --keychain-profile "$PROFILE" || true
    fail "notarization status: ${status:-unknown} ($1)"
  fi
}

step "Notarize + staple"
NZIP="build/Bark-${VERSION}-notarize.zip"
rm -f "$NZIP"
ditto -c -k --keepParent "$APP" "$NZIP"
notarize "$NZIP"
xcrun stapler staple "$APP" >/dev/null
rm -f "$NZIP"
bold "notarized and stapled"

step "Verify"
codesign --verify --deep --strict "$APP" || fail "codesign verify failed"
codesign -d --verbose=2 "$APP" 2>&1 | grep "flags=.*runtime" >/dev/null || fail "hardened runtime flag missing"
codesign -d --entitlements - "$APP" 2>/dev/null | grep "audio-input" >/dev/null || fail "audio-input entitlement missing (mic would be dead in this build)"
xcrun stapler validate "$APP" >/dev/null || fail "staple didn't validate"
spctl --assess --type execute -vv "$APP" 2>&1 | grep "Notarized Developer ID" >/dev/null || fail "Gatekeeper assessment failed"
bold "signed, notarized, stapled, mic entitlement intact"

step "DMG (drag-to-Applications, the human download)"
DMG="build/Bark-${VERSION}.dmg"
DMG_ROOT="build/dmg-root"
rm -f "$DMG"
rm -rf "$DMG_ROOT"
mkdir -p "$DMG_ROOT"
ditto "$APP" "$DMG_ROOT/Bark.app"
ln -s /Applications "$DMG_ROOT/Applications"
hdiutil create -volname "Bark" -srcfolder "$DMG_ROOT" -ov -format UDZO -quiet "$DMG"
rm -rf "$DMG_ROOT"
# Sign by certificate hash: the bare name goes ambiguous the day a renewal
# cert coexists with the old one in the keychain.
CERT_HASH=$(security find-identity -v -p codesigning | grep "Developer ID Application: .*(${TEAM_ID})" | head -1 | awk '{print $2}' || true)
# Cloud signing cannot sign a DMG; without a local cert it ships unsigned, notarized and stapled.
[ -n "$CERT_HASH" ] && codesign --force --sign "$CERT_HASH" --timestamp "$DMG"
notarize "$DMG"
xcrun stapler staple "$DMG" >/dev/null
xcrun stapler validate "$DMG" >/dev/null || fail "DMG staple didn't validate"
bold "DMG built, signed, notarized, stapled"

step "Sparkle-sign"
ZIP="build/Bark-${VERSION}.zip"
rm -f "$ZIP"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
SIGN_UPDATE=$(find build/SourcePackages/artifacts -type f -path '*/bin/sign_update' 2>/dev/null | head -1)
[ -n "$SIGN_UPDATE" ] || fail "sign_update not found under build/SourcePackages (did the archive resolve packages?)"
ED_LINE=$("$SIGN_UPDATE" --ed-key-file "$ED_KEY" "$ZIP") || fail "sign_update failed with the key at $ED_KEY"
# A signature from another key is refused by every installed Bark: it must verify under the app's SUPublicEDKey.
SIG=$(echo "$ED_LINE" | sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p')
[ -n "$SIG" ] || fail "sign_update printed no signature"
PUB=$(plutil -extract SUPublicEDKey raw "$APP/Contents/Info.plist") || fail "the built app has no SUPublicEDKey"
{ printf '\060\052\060\005\006\003\053\145\160\003\041\000'; echo "$PUB" | base64 -D; } > build/sparkle-pub.der
echo "$SIG" | base64 -D > build/sparkle-sig.bin
openssl pkeyutl -verify -pubin -inkey build/sparkle-pub.der -keyform DER -rawin -in "$ZIP" -sigfile build/sparkle-sig.bin >/dev/null \
  || fail "the signature does not verify under the app's public key: $ED_KEY is not the key Bark ships with"
bold "$ED_LINE"

step "Appcast"
PUBDATE=$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')
URL="https://github.com/${REPO}/releases/download/v${VERSION}/Bark-${VERSION}.zip"
ITEM_FILE=$(mktemp)
cat > "$ITEM_FILE" <<EOF

        <item>
            <title>Version ${VERSION}</title>
            <sparkle:version>${BUILD}</sparkle:version>
            <sparkle:shortVersionString>${VERSION}</sparkle:shortVersionString>
            <sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
            <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>
            <pubDate>${PUBDATE}</pubDate>
            <enclosure
                url="${URL}"
                ${ED_LINE}
                type="application/octet-stream" />
        </item>
EOF
sed -i '' "/<language>en<\/language>/r ${ITEM_FILE}" distribution/appcast.xml
rm -f "$ITEM_FILE"
xmllint --noout distribution/appcast.xml || fail "appcast.xml is not valid XML after insertion"
bold "distribution/appcast.xml updated"

if [ "$PUBLISH" != 1 ]; then
  step "Staged only - nothing pushed"
  cat <<EOF
  Built and verified locally:
    ${ZIP}
    distribution/appcast.xml + project.yml carry the v${VERSION} staging (uncommitted)

  To publish for real, reset the staging and re-run with --publish:
    git checkout -- project.yml distribution/appcast.xml
    ./scripts/release.sh ${VERSION} --publish
EOF
  exit 0
fi

[ -n "$NOTES" ] || NOTES="Bark ${VERSION} - signed and notarized (Developer ID).

**Install:** download \`Bark-${VERSION}.dmg\`, drag Bark to Applications, open. Existing installs update from the menu bar instead."

step "Publish: commit release to main"
git add project.yml distribution/appcast.xml
git commit -m "Release ${VERSION}"
STAGED=0
PUB_STEP=1
trap 'fail "publish step failed"' ERR
git push origin main
bold "pushed release commit"

step "Publish: GitHub Release"
PUB_STEP=2
gh release create "v${VERSION}" "$DMG" "$ZIP" --repo "$REPO" --title "Bark ${VERSION}" --notes "$NOTES"
bold "release v${VERSION} live"

step "Publish: appcast to gh-pages"
PUB_STEP=3
WT="build/ghpages-wt"
rm -rf "$WT"
git worktree prune
# Detached checkout of the remote tip: immune to a stale local gh-pages branch
# and to the branch being checked out in some other worktree.
if git ls-remote --exit-code --heads origin gh-pages >/dev/null 2>&1; then
  git fetch origin gh-pages || fail "could not fetch origin/gh-pages"
  git worktree add --detach "$WT" FETCH_HEAD
else
  git worktree list | grep -q " \[gh-pages\]" && fail "local gh-pages branch is checked out in another worktree (git worktree list)"
  git worktree add --orphan -b gh-pages "$WT"
fi
cp distribution/appcast.xml "$WT/appcast.xml"
touch "$WT/.nojekyll"
git -C "$WT" add appcast.xml .nojekyll
git -C "$WT" commit -m "appcast: Bark ${VERSION}" >/dev/null
git -C "$WT" push origin HEAD:refs/heads/gh-pages
PUB_STEP=4
git worktree remove --force "$WT"
gh api "repos/${REPO}/pages" >/dev/null 2>&1 || \
  gh api "repos/${REPO}/pages" -X POST -f "source[branch]=gh-pages" -f "source[path]=/" >/dev/null
bold "appcast live (Pages deploy takes ~1 min)"

step "Done"
cat <<EOF
  Bark ${VERSION} (build ${BUILD}) released.
    Release: https://github.com/${REPO}/releases/tag/v${VERSION}
    Appcast: https://delarc0.github.io/bark-mac/appcast.xml
    Direct:  ${URL}

  Existing installs: menu bar > Check for Updates.
  Sanity check: curl -sI ${URL} | head -1
EOF
