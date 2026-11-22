# Security

Remote lets one Mac fully control another, so security reports matter.

## Reporting a vulnerability

Please report it privately through GitHub: on this repository's **Security** tab, choose **Report a vulnerability**.
Don't open a public issue. Include what you found, how to reproduce it, and which version (commit) you tested.

## Scope

The threat model, what pairing protects and what it doesn't, is in [docs/PAIRING.md](docs/PAIRING.md). In short:

- In scope: anything that lets an unpaired device connect, watch, or send input; ways to learn or guess a pairing
  code beyond the one online guess per pairing window; key leaks; ways around revocation.
- Out of scope: attacks by malware already running as the same user.

Pairing is the only way in, so a report that an unpaired device got a session
is always in scope.
