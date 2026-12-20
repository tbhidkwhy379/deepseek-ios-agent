# Changelog

## 1.0.8 - 2026-12-20

### Added
- **Start** now starts the embedded runtime and agent session without sending a prompt.
- **Send Prompt** / **Resend Prompt** button to send the system prompt again at any time when idle.
- `/pip <package...>` handler that waits for `pip install` completion.

### Changed
- Removed silent audio background running. The background setting now offers only **Off** and **Location**.

### Fixed
- Embedded iSH Linux server crash when the app is backgrounded while online: iSH now saves and reopens the bridge listening socket on background/foreground, `da_bridge.py` guards broken connections and restarts its listener, and the app checks and recovers the bridge on return.

## 1.1.0 - 2026-12-19

### Added
- `/wait <seconds>` command with cancellation support.
- `/download <url> [path]` handler that waits for completion.
- `/install <package...>` handler that waits for `apk add` completion.
- `/pip <package...>` handler that waits for `pip install` completion.
- Anti-dim toggle that keeps the screen awake while the app is open.
- In-app updater with release notes, progress bar, hot updates, and sideloader handoff.
- `source.json` for AltStore, SideStore, and LiveContainer.
- Cleanup workflow for completed Actions runs older than 2 days.

### Changed
- Renamed all legacy agent prefixes to DeepSeek Agent (`da`).
- Hardened workspace reset so protected core and bridge files are never deleted.
- Runtime and token paths now resolve dynamically for LiveContainer compatibility.
- Release workflow now builds unsigned and signed `.ipa` artifacts.

### Fixed
- Hard path denylist in the bridge and tool executor for protected files and system paths.
- `/clear` now reports skipped protected items instead of deleting them.

## Older releases (archived notes)

- v1.0.7 (2026-12-18): Unsigned IPA for SideStore and full source code.
- v1.0.6 (2026-12-18): Unsigned IPA for SideStore and full source code.
- v1.0.5 (2026-12-18): Unsigned IPA for SideStore and full source code.
- v1.0.4 (2026-12-17): Unsigned IPA for SideStore and full source code.
- v1.0.3 (2026-12-17): Unsigned IPA for SideStore and full source code.
- v1.0.2 (2026-12-17): Unsigned IPA for SideStore and full source code.
- v1.0.1 (2026-12-17): Unsigned IPA for SideStore and full source code.
- v1.0 (2026-12-17): Unsigned IPA for SideStore and full source code.

Candidate releases kept for manual approval (not deleted): v1.0.6, v1.0.5, v1.0.4, v1.0.3, v1.0.2, v1.0.1, v1.0. Latest two kept: v1.0.8, v1.0.7.