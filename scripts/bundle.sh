#!/bin/bash
# Build the release binaries and assemble the one app, build/Remote.app:
#   Contents/MacOS/Remote                                           UI and client session   dev.remote.rclient
#   Contents/Library/LoginItems/Remote Host.app/Contents/MacOS/rhost   the hosting helper   dev.remote.rhost
#   Contents/Library/LaunchAgents/dev.remote.host.plist              its SMAppService agent
# SIGN_ID: the codesign identity, default "-": ad-hoc, with an explicit designated requirement on the bundle id, so
# the TCC grants (Screen Recording, Accessibility) survive rebuilds. A team identity ("Developer ID Application: …")
# signs with the hardened runtime, a timestamp and the default DR (which includes the team).
# DEV_TOOLS=1: compile in the test hooks (REMOTE_DEV_TOOLS: the helper logging pairing codes, SIGUSR1, --pair-cli, …),
# for scripts/e2e-pairing.sh --bundle. Never ship such a build.
set -euo pipefail
cd "$(dirname "$0")/.."
SIGN_ID=${SIGN_ID:--}
blog=$(mktemp -t remote-bundle); trap 'rm -f "$blog"' EXIT
DEV=()
[ "${DEV_TOOLS:-0}" = 1 ] && DEV=(-Xswiftc -DREMOTE_DEV_TOOLS) && echo "bundle.sh: DEV_TOOLS=1: test hooks compiled in; don't ship this build" >&2
if ! swift build -c release ${DEV[@]+"${DEV[@]}"} >"$blog" 2>&1; then
  grep -E "error" "$blog" | head -40 >&2
  echo "bundle.sh: release build failed" >&2
  exit 1
fi
grep -E "warning: |Build" "$blog" | grep -v "^warning: " | tail -5 || true

APP=build/Remote.app
HOST="$APP/Contents/Library/LoginItems/Remote Host.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$HOST/Contents/MacOS" "$APP/Contents/Library/LaunchAgents"
cp .build/release/Remote "$APP/Contents/MacOS/Remote"
cp .build/release/rhost "$HOST/Contents/MacOS/rhost"

info() { # plist name exe bundleid lsuielement extra-keys
  cat > "$1" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$4</string>
<key>CFBundleName</key><string>$2</string>
<key>CFBundleDisplayName</key><string>$2</string>
<key>CFBundleExecutable</key><string>$3</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.2</string>
<key>CFBundleVersion</key><string>2</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><$5/>
<key>NSHighResolutionCapable</key><true/>
<key>NSLocalNetworkUsageDescription</key><string>Remote finds and connects to your other Macs on the local network.</string>
<key>NSBonjourServices</key><array><string>_rremote._tcp</string></array>
$6
</dict></plist>
PL
}
info "$APP/Contents/Info.plist" Remote Remote dev.remote.rclient false ""
info "$HOST/Contents/Info.plist" "Remote Host" rhost dev.remote.rhost true "<key>LSBackgroundOnly</key><true/>"

# The SMAppService agent (SMAppService.agent(plistName: "dev.remote.host.plist")). BundleProgram is relative to
# Remote.app. No log paths: the plist can't name the user's home, so rhost logs to ~/Library/Logs/Remote Host.log.
cat > "$APP/Contents/Library/LaunchAgents/dev.remote.host.plist" <<'PL'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>dev.remote.host</string>
<key>BundleProgram</key><string>Contents/Library/LoginItems/Remote Host.app/Contents/MacOS/rhost</string>
<key>ProgramArguments</key><array><string>rhost</string></array>
<key>EnvironmentVariables</key><dict><key>RHOST_LAUNCHD</key><string>1</string></dict>
<key>MachServices</key><dict><key>dev.remote.host.xpc</key><true/></dict>
<key>RunAtLoad</key><true/>
<key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
<key>ThrottleInterval</key><integer>5</integer>
<key>ExitTimeOut</key><integer>20</integer>
<key>LimitLoadToSessionType</key><string>Aqua</string>
<key>ProcessType</key><string>Interactive</string>
<key>AssociatedBundleIdentifiers</key><array><string>dev.remote.rclient</string></array>
</dict></plist>
PL
for p in "$APP/Contents/Info.plist" "$HOST/Contents/Info.plist" "$APP/Contents/Library/LaunchAgents/dev.remote.host.plist"; do
  plutil -lint -s "$p"
done

# Inner bundle first, then the outer one; never --deep.
sign() { # path bundleid
  if [ "$SIGN_ID" = "-" ]; then
    codesign -f -s - -i "$2" -r="designated => identifier \"$2\"" "$1" 2>&1 | grep -v "replacing existing" || true
  else
    codesign -f -s "$SIGN_ID" --options runtime --timestamp -i "$2" "$1" 2>&1 | grep -v "replacing existing" || true
  fi
}
sign "$HOST" dev.remote.rhost
sign "$APP" dev.remote.rclient
codesign --verify --strict "$HOST"
codesign --verify --strict --deep "$APP"
codesign -d -r- "$HOST" 2>&1 | grep designated | sed 's/^/Remote Host: /'
codesign -d -r- "$APP" 2>&1 | grep designated | sed 's/^/Remote: /'
echo "built $APP"
