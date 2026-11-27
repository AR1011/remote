# Contributing

Thanks for taking a look. Issues and pull requests are welcome.

## Build

You need an Apple Silicon Mac with macOS 14 or later and a Swift 6 toolchain (the Xcode Command Line Tools are
enough).

```sh
swift build                 # debug build of every target
scripts/bundle.sh           # release build -> build/Remote.app, ad-hoc signed
```

## Tests

These run on one Mac and need no permissions (the helper streams synthetic frames):

```sh
.build/debug/pairing-selftest     # pairing, keys, TLS suites, authentication
.build/debug/discovery-selftest   # Bonjour, Tailscale and manual addresses
scripts/e2e-pairing.sh            # two identities, the real helper and client, end to end
```

CI runs the same steps on every pull request.

## Performance changes

Remote exists to be fast, so measure changes that touch capture, encoding, the transport or presentation, and put the
numbers in the pull request. `scripts/bench.sh` runs repeatable cases against a second Mac paired with this one, and the headless client
reports per-stage latency; both are described in [docs/USAGE.md](docs/USAGE.md#testing-and-benchmarks). Say which
Macs, which macOS versions and which network (Wi-Fi or wired) you tested on, and compare against `main` on the same
setup.

## Releases

Maintainers release with `scripts/release.sh <version>` from a clean checkout at `origin/main`. It needs a
Developer ID Application certificate and a notarytool profile (`xcrun notarytool store-credentials remote-notary`).
The script builds and signs `Remote.app`, notarizes and staples it, wraps it in a disk image with the
drag-to-Applications window, notarizes that too, checks both with Gatekeeper, and asks before it tags `v<version>`
and creates the GitHub release. `--dry-run` builds and signs the disk image without notarizing or publishing, to check
the window; `--no-publish` stops before tagging.

## Style

- Keep changes small and focused; one topic per pull request.
- Match the surrounding code. Comments explain why, and cite a measurement where one drove a decision.
- No new dependencies without a good reason.
- Remote uses private CoreGraphics interfaces for its virtual displays. Keep that surface as small as it is now.

## Security

Please don't open a public issue for a security problem. See [SECURITY.md](SECURITY.md).
