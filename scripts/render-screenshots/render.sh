#!/bin/bash
# Render the README screenshots (docs/images/*.png) offline from the real SwiftUI views with fake data.
# Builds the render-screenshots target (this harness, linked against RemoteUI); never captures the screen.
# Usage: render.sh [OUTDIR]   (default docs/images)
set -euo pipefail
cd "$(dirname "$0")/../.."
OUT=${1:-docs/images}
# The harness empties its own defaults domain (named after the process); also drop the empty plist cfprefsd leaves
# behind, even on failure.
trap 'rm -f ~/Library/Preferences/render-screenshots.plist' EXIT
mkdir -p "$OUT"
swift run -c release render-screenshots "$OUT"
