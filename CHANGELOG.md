# Changelog

## 1.1.0 - 2026-12-19

### Added
- `/wait <seconds>` command with cancellation support.
- `/download <url> [path]` handler that waits for completion.
- `/install <package...>` handler that waits for `apk add` completion.
- Anti-dim toggle that keeps the screen awake while the app is open.
- In-app updater with release notes, progress bar, hot updates, and sideloader handoff.
- `source.json` for AltStore, SideStore, and LiveContainer.
- Cleanup workflow for completed Actions runs older than 2 days.

### Changed
- Renamed all ZeroScript (`zs`) references to DeepSeek Agent (`da`).
- Hardened workspace reset so protected core and bridge files are never deleted.
- Runtime and token paths now resolve dynamically for LiveContainer compatibility.
- Release workflow now builds unsigned and signed `.ipa` artifacts.

### Fixed
- Hard path denylist in the bridge and tool executor for protected files and system paths.
- `/clear` now reports skipped protected items instead of deleting them.