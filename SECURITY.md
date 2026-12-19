# Security Policy

## Supported Versions

Control Tower supports the latest signed release published on GitHub Releases:

| Version | Supported |
| ------- | --------- |
| 1.2.x   | Yes       |
| < 1.2.0 | No        |

## Signing & Verification

Official Control Tower releases are signed with Developer ID (`Mohana Krishna Padda`, Team ID `F64K3AV394`), notarized by Apple with the hardened runtime enabled, and verified with Sparkle EdDSA signatures in `appcast.xml`.

You can verify an installed copy locally with:

```bash
spctl --assess --type execute --verbose /Applications/ControlTower.app
codesign --verify --deep --strict --verbose=2 /Applications/ControlTower.app
```

## Privacy & Local Credential Handling

- Control Tower collects zero telemetry, requires no account, and stores usage history strictly in a local SQLite database on your Mac.
- Provider credentials stay in your existing local CLI sessions or macOS Keychain; Control Tower never triggers background keychain password prompts.
- Network requests go only to official provider endpoints you connect, plus optional update checks against the signed `appcast.xml` release feed.

## Reporting a Vulnerability

If you discover a security issue, credential exposure risk, or signing issue in Control Tower:

1. **Do not** open a public issue with exploit details before a fix is available.
2. Report privately via [GitHub Security Advisories](https://github.com/krishcdbry/ControlTower/security/advisories/new) or via [krishcdbry.com](https://krishcdbry.com).
3. Include your macOS version, Control Tower version (`ct --version`), and clear reproduction steps.

We aim to acknowledge reports within 48 hours and ship a notarized fix promptly.
