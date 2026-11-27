#!/bin/bash
# Build, sign, notarize and publish a release of Remote as a drag-to-Applications disk image.
#   scripts/release.sh 0.3              build, notarize and verify Remote-0.3.dmg and .zip, then ask before publishing
#   scripts/release.sh 0.3 --no-publish the same, but stop before tagging; the files stay in build/release/0.3
#   scripts/release.sh 0.3 --yes        publish without asking
#   scripts/release.sh 0.3 --dry-run    build, sign and package only: no notarization, no git checks, no publishing;
#                                       the files are named Remote-0.3-dryrun.* so they can't pass for a release
# Publishing tags v<version> at HEAD, pushes the tag and creates the GitHub release with the .dmg, the .zip and
# SHA256SUMS. Run it from the public checkout (the one with an origin remote), with a clean tree at origin/main.
# SIGN_ID: the codesign identity, default the first "Developer ID Application" one in the keychain.
# NOTARY_PROFILE: the notarytool keychain profile, default remote-notary (xcrun notarytool store-credentials).
# BUILD: CFBundleVersion, default the version.
set -euo pipefail
cd "$(dirname "$0")/.."

die() { echo "release.sh: $*" >&2; exit 1; }
step() { printf '\n== %s\n' "$*"; }

VERSION="" PUBLISH=1 DRY=0 YES=0
for a in "$@"; do
  case "$a" in
    --no-publish) PUBLISH=0 ;;
    --dry-run) DRY=1 PUBLISH=0 ;;
    --yes) YES=1 ;;
    -h|--help) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) die "unknown option $a" ;;
    *) [ -z "$VERSION" ] || die "give one version"; VERSION=$a ;;
  esac
done
[ -n "$VERSION" ] || die "usage: scripts/release.sh <version> [--no-publish | --dry-run] [--yes]"
[[ "$VERSION" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]] || die "the version must look like 0.3 or 1.2.1, not $VERSION"
[ "${DEV_TOOLS:-0}" = 1 ] && die "DEV_TOOLS=1 compiles in the test hooks; never release such a build"
BUILD=${BUILD:-$VERSION}
TAG=v$VERSION
NOTARY_PROFILE=${NOTARY_PROFILE:-remote-notary}
NAME=Remote-$VERSION
[ $DRY = 1 ] && NAME=$NAME-dryrun
OUT=build/release/$VERSION
APP=build/Remote.app
HOST="$APP/Contents/Library/LoginItems/Remote Host.app"
DMG=$OUT/$NAME.dmg
ZIP=$OUT/$NAME.zip

# --- Preflight: everything that can fail before a 10-minute build and two notarizations.
if [ -z "${SIGN_ID:-}" ]; then
  SIGN_ID=$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: .*\)"$/\1/p' | head -1)
  [ -n "$SIGN_ID" ] || die "no Developer ID Application identity in the keychain"
fi
TEAM=$(sed -n 's/.*(\([A-Z0-9]*\))$/\1/p' <<<"$SIGN_ID")
[ -n "$TEAM" ] || die "can't read the team ID from SIGN_ID ($SIGN_ID)"

if [ $DRY = 0 ]; then
  xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1 ||
    die "notarytool profile $NOTARY_PROFILE doesn't work; set it up with xcrun notarytool store-credentials"
fi
if [ $PUBLISH = 1 ]; then
  git remote get-url origin >/dev/null 2>&1 || die "no origin remote: run this from the public checkout"
  [ -z "$(git status --porcelain)" ] || die "the tree has uncommitted changes"
  git fetch -q origin
  [ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || die "HEAD isn't origin/main: commit, push, then release"
  git rev-parse -q --verify "refs/tags/$TAG" >/dev/null && die "tag $TAG already exists here"
  git ls-remote --exit-code --tags origin "refs/tags/$TAG" >/dev/null && die "tag $TAG already exists on origin"
  REPO=$(gh repo view --json nameWithOwner -q .nameWithOwner) || die "gh can't see the repository (gh auth status?)"
  gh release view "$TAG" -R "$REPO" >/dev/null 2>&1 && die "release $TAG already exists on $REPO"
fi

# --- Build and sign.
step "Build $VERSION ($BUILD), signed by $SIGN_ID"
SIGN_ID="$SIGN_ID" VERSION="$VERSION" BUILD="$BUILD" scripts/bundle.sh
check_sig() { # bundle: bundle.sh doesn't stop on a codesign error, so check what it produced
  local d; d=$(codesign -dvv "$1" 2>&1)
  grep -q "^TeamIdentifier=$TEAM\$" <<<"$d" && grep -q '^CodeDirectory .*(runtime)' <<<"$d" && grep -q '^Timestamp=' <<<"$d" ||
    die "$1 isn't signed with team $TEAM, the hardened runtime and a timestamp"
}
check_sig "$HOST"
check_sig "$APP"
[ "$(plutil -extract CFBundleShortVersionString raw -o - "$APP/Contents/Info.plist")" = "$VERSION" ] ||
  die "Info.plist doesn't carry version $VERSION"
rm -rf "$OUT"
mkdir -p "$OUT"

notarize() { # file: submit, wait, require Accepted, print Apple's log otherwise
  local json id status
  json=$(xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --output-format json) ||
    die "upload of $1 failed: $json"
  id=$(plutil -extract id raw -o - - <<<"$json")
  echo "submitted $1 as $id; waiting (the first submissions of a new team can take an hour)"
  xcrun notarytool wait "$id" --keychain-profile "$NOTARY_PROFILE" --timeout 3h >/dev/null 2>&1 || true
  status=$(xcrun notarytool info "$id" --keychain-profile "$NOTARY_PROFILE" --output-format json |
    plutil -extract status raw -o - -)
  echo "$1: $status"
  if [ "$status" != Accepted ]; then
    [ "$status" = "In Progress" ] && die "still in progress after 3 hours; check with: xcrun notarytool info $id --keychain-profile $NOTARY_PROFILE"
    xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" >&2 || true
    die "Apple didn't accept $1 ($status)"
  fi
}

# --- Notarize the app and staple it, so the copy people drag out of the disk image opens offline too.
if [ $DRY = 0 ]; then
  step "Notarize Remote.app"
  ditto -c -k --keepParent "$APP" "$OUT/notarize-app.zip"
  notarize "$OUT/notarize-app.zip"
  rm -f "$OUT/notarize-app.zip"
  xcrun stapler staple -q "$APP"
  xcrun stapler validate -q "$APP"
fi

# --- The disk image: Remote.app next to a link to /Applications, the usual drag-to-install window.
step "Disk image"
STAGE=$(mktemp -d -t remote-dmg)
MNT=""
cleanup() { [ -n "$MNT" ] && hdiutil detach -quiet "$MNT" 2>/dev/null; rm -rf "$STAGE"; }
trap cleanup EXIT
ditto "$APP" "$STAGE/Remote.app"
ln -s /Applications "$STAGE/Applications"
mkdir "$STAGE/.background"
swift scripts/dmg-background.swift "$STAGE/bg1.png" 1
swift scripts/dmg-background.swift "$STAGE/bg2.png" 2
tiffutil -cathidpicheck "$STAGE/bg1.png" "$STAGE/bg2.png" -out "$STAGE/.background/background.tiff" >/dev/null 2>&1
rm "$STAGE/bg1.png" "$STAGE/bg2.png"
# Lay the window out on a writable image (Finder saves it in the volume's .DS_Store), then compress it. The layout
# needs Finder scripting; if that fails or isn't allowed the image keeps Finder's default layout, which still works.
[ -e /Volumes/Remote ] && die "eject the disk image mounted at /Volumes/Remote first"
hdiutil create -quiet -volname Remote -srcfolder "$STAGE" -fs HFS+ -format UDRW -ov "$OUT/rw.dmg"
hdiutil attach -quiet -readwrite -noverify -noautoopen -mountpoint /Volumes/Remote "$OUT/rw.dmg"
MNT=/Volumes/Remote
osascript >/dev/null <<'AS' || echo "release.sh: couldn't lay out the disk image window; it keeps Finder's default layout" >&2
-- Finder only saves a window's size to .DS_Store after the window is reopened and resized, so this sets it, reopens
-- the window, nudges the size and sets it again, the same dance create-dmg does. 540 x 380 is the background's size,
-- plus 28 for the title bar.
with timeout of 90 seconds
  tell application "Finder"
    tell disk "Remote"
      open
      set current view of container window to icon view
      set toolbar visible of container window to false
      set statusbar visible of container window to false
      set bounds of container window to {200, 120, 740, 528}
      set vo to icon view options of container window
      set arrangement of vo to not arranged
      set icon size of vo to 128
      set text size of vo to 13
      set background picture of vo to file ".background:background.tiff"
      set position of item "Remote.app" of container window to {140, 170}
      set position of item "Applications" of container window to {400, 170}
      close
      open
      delay 1
      tell container window
        set statusbar visible to true
        set bounds to {200, 120, 730, 518}
      end tell
      update without registering applications
    end tell
    delay 1
    tell disk "Remote"
      tell container window
        set statusbar visible to false
        set bounds to {200, 120, 740, 528}
      end tell
      update without registering applications
    end tell
    delay 2
    tell disk "Remote" to close
  end tell
end timeout
AS
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -f "$MNT/.DS_Store" ] && break; /bin/sleep 1; done
[ -f "$MNT/.DS_Store" ] || echo "release.sh: Finder didn't save the window layout; the disk image keeps the default one" >&2
sync
hdiutil detach -quiet "$MNT"
MNT=""
hdiutil convert -quiet "$OUT/rw.dmg" -format UDZO -imagekey zlib-level=9 -ov -o "$DMG"
rm -f "$OUT/rw.dmg"
codesign -s "$SIGN_ID" --timestamp -i dev.remote.dmg "$DMG"
if [ $DRY = 0 ]; then
  notarize "$DMG"
  xcrun stapler staple -q "$DMG"
fi
ditto -c -k --keepParent "$APP" "$ZIP"

# --- Verify what people will download, the way Gatekeeper sees it.
step "Verify"
codesign --verify --strict "$DMG"
MNT=$(mktemp -d -t remote-mnt)
hdiutil attach -quiet -nobrowse -readonly -mountpoint "$MNT" "$DMG"
[ -d "$MNT/Remote.app" ] && [ -L "$MNT/Applications" ] || die "the disk image lacks Remote.app or the Applications link"
codesign --verify --strict --deep "$MNT/Remote.app"
if [ $DRY = 0 ]; then
  xcrun stapler validate -q "$DMG"
  spctl -a -t open --context context:primary-signature -vv "$DMG" 2>&1 | grep -q 'source=Notarized Developer ID' ||
    die "Gatekeeper doesn't accept $DMG as notarized"
  spctl -a -vv "$MNT/Remote.app" 2>&1 | grep -q 'source=Notarized Developer ID' ||
    die "Gatekeeper doesn't accept Remote.app inside the disk image as notarized"
  echo "Gatekeeper: $DMG and the Remote.app in it are Notarized Developer ID"
fi
hdiutil detach -quiet "$MNT"
rmdir "$MNT"
MNT=""
(cd "$OUT" && shasum -a 256 "$NAME.dmg" "$NAME.zip" >SHA256SUMS)
cat "$OUT/SHA256SUMS"

if [ $PUBLISH = 0 ]; then
  step "Done, not published: $OUT"
  [ $DRY = 1 ] && echo "dry run: unnotarized, for checking the build and the disk image only"
  exit 0
fi

# --- Publish.
PREV=$(git describe --tags --abbrev=0 2>/dev/null || true)
NOTES=$OUT/notes.md
{
  echo "**Install:** open \`$NAME.dmg\` and drag Remote to Applications, on both Macs. Requires macOS 14 or later."
  echo "See [docs/USAGE.md](https://github.com/$REPO/blob/$TAG/docs/USAGE.md) to set up the host and the client. \`$NAME.zip\` holds the same app."
  echo
  echo "Signed with a Developer ID and notarized by Apple."
  echo
  echo "## Changes"
  git log --format='- %s' ${PREV:+"$PREV..HEAD"}
  echo
  echo "## SHA-256"
  echo '```'
  cat "$OUT/SHA256SUMS"
  echo '```'
} >"$NOTES"
step "Publish $TAG ($(git rev-parse --short HEAD)) to $REPO"
cat "$NOTES"
if [ $YES = 0 ]; then
  [ -t 0 ] || die "not a terminal; pass --yes to publish without asking"
  read -r -p "Publish $TAG to $REPO? [y/N] " ans
  [ "$ans" = y ] || [ "$ans" = Y ] || { echo "not published; the files are in $OUT"; exit 0; }
fi
git tag -a "$TAG" -m "Remote $VERSION"
git push -q origin "$TAG"
gh release create "$TAG" "$DMG" "$ZIP" "$OUT/SHA256SUMS" -R "$REPO" --verify-tag --title "Remote $VERSION" --notes-file "$NOTES"
