# Contributing

Thanks for helping improve OpenWords.

## Development Setup

Requirements:

- macOS on Apple Silicon
- Xcode Command Line Tools
- Swift Package Manager

Run:

```bash
swift run openwords-tests
swift build --product openwords
```

For local manual testing:

```bash
./scripts/start-background.sh
./scripts/stop.sh
```

## Pull Requests

Please keep changes focused and include:

- A short description of the user-facing behavior.
- The verification command you ran.
- Any privacy or permission implications.

Do not commit generated audio, logs, `.build`, local config, credentials, or machine-specific paths.

## Versioning

OpenWords uses semantic versioning once releases begin:

- Patch: bug fixes and documentation-only changes.
- Minor: backwards-compatible features.
- Major: breaking behavior or configuration changes.

Update `Version.current` in `Sources/openwords/main.swift` and `CHANGELOG.md` when preparing a release.
