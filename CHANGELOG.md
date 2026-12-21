# Changelog

## 1.0.9 - 2026-12-21

### Added
- **Copy diagnostics** button in Settings. It copies the app version, runtime and background state, watchdog and recovery events, recent agent events, and the end of the runtime log. No tokens or files are included.

### Changed
- README: removed the API Fallback Mode and API key claim. The app has no API key setting.
- README: updated the download links to version 1.0.9.
- Changelog: moved the unreleased 1.1.0 notes to version 1.0.7, which is the version that shipped those changes.

## 1.0.8 - 2026-12-20

### Added
- **Start** now starts the embedded runtime and agent session without sending a prompt.
- **Send Prompt** button to send the system prompt at any time when idle.
- `/pip <package...>` handler that waits for `pip install` completion.

### Changed
- Removed silent audio background running. The background setting now offers only **Off** and **Location**.
- Background mode now keeps the whole app and bridge running. Location mode keeps the runtime alive with no time limit. Without location, the app holds background time and saves sockets only when that time ends.

### Fixed
- Embedded iSH Linux server crash when the app is backgrounded while online: the app keeps the runtime and bridge running in the background, checks the bridge with a watchdog, and recovers it if it stops answering. iSH still saves and reopens sockets as a last resort when background time ends, `da_bridge.py` guards broken connections and restarts its listener, and the app checks and recovers the bridge on return.
- Background watchdog and bridge recovery are now serialized: late health checks, stale background timers, and foreground/background changes cannot suspend or resume iSH at the wrong time.

## 1.0.7 - 2026-12-19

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

- v1.0.6 (2026-12-18): Unsigned IPA for SideStore and full source code.
- v1.0.5 (2026-12-18): Unsigned IPA for SideStore and full source code.
- v1.0.4 (2026-12-17): Unsigned IPA for SideStore and full source code.
- v1.0.3 (2026-12-17): Unsigned IPA for SideStore and full source code.
- v1.0.2 (2026-12-17): Unsigned IPA for SideStore and full source code.
- v1.0.1 (2026-12-17): Unsigned IPA for SideStore and full source code.
- v1.0 (2026-12-17): Unsigned IPA for SideStore and full source code.

Candidate releases kept for manual approval (not deleted): v1.0.6, v1.0.5, v1.0.4, v1.0.3, v1.0.2, v1.0.1, v1.0. Latest two kept: v1.0.8, v1.0.7.