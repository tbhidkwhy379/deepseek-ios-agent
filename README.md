# deepseek-ios-agent

An unsigned iOS app (IPA) that turns DeepSeek Chat into a coding agent on your iPhone. It opens `chat.deepseek.com` in a web view, runs the agent inside the page, and includes an embedded Alpine Linux runtime (based on iSH) with `git`, `node`, `npm`, `python3` and `pip`.

Credit to Claude and Freebuff. The Linux shell is based on [iSH](https://github.com/ish-app/ish), Copyright (c) the iSH contributors, licensed under GPL-3.0.

## Features

- **Embedded Alpine Linux terminal.** No separate iSH app is needed. The app boots the iSH Linux kernel inside itself, installs packages on first start, and runs `da_bridge.py` inside Alpine on `127.0.0.1:8765`.
- **Tools that work out of the box.** `git`, `node`, `npm`, `python3`, and `pip`/`pip3`. On first start the app runs `apk update && apk add --no-cache git nodejs npm python3 py3-pip ca-certificates curl github-cli`.
- **Working pip.** The rootfs sets `break-system-packages = true` in `/etc/pip.conf` and links `pip` to `pip3` if it is missing. `ca-certificates` and DNS (`/etc/resolv.conf`) are set up so HTTPS works for `pip install`, `npm`, and `git clone`. Use `/pip <package...>` to install Python packages and wait for the result. For compiled pip packages, run `apk add build-base python3-dev` in a `/linux` command.
- **Shared workspace.** The guest's `/workspace` is the app's `Documents/workspace` folder. The Files app, the Linux shell, `da_bridge.py`, the agent's `/file` attachments and **Clear all files** all use that same folder.
- **Runtime log.** Open ⚙ Settings and tap **Runtime log** to watch Linux boot output and first-start package installation live.
- **Copy diagnostics.** Open ⚙ Settings and tap **Copy diagnostics** to copy the app version, runtime state, background state, watchdog and recovery events, agent events and the end of the runtime log. Paste it into a bug report. No tokens or files are included.
- **GitHub access token.** Paste a token in ⚙ Settings. It is stored in the iOS Keychain and sent only to the local bridge for `/github` (`git push`, `gh`). The bridge hides it from command output and never shows it to the AI. Use a token with `repo` access, plus `workflow` if the agent edits workflow files, or a fine-grained token for the repositories you want.
- **Saved DeepSeek login.** Your DeepSeek session cookies and local storage are saved securely in the iOS Keychain (with a private file fallback). They are restored on launch, so updating the IPA does not log you out.
- **Agent inside DeepSeek.** The draggable 🤖 Agent panel reads command blocks, runs them through the local bridge, and returns results that start with `Result:`. Command results use `/py`, `/node`, `/linux`, `/github`, `/file` and `/compact`. **Start** starts the runtime and session without sending a prompt. **Send Prompt** sends the system prompt to DeepSeek at any time when idle.
- **Command replies.** The prompt tells DeepSeek to put `|~|` after a command block. The agent sees `|~|` and clicks DeepSeek's Stop button to end the reply.
- **Send files as files.** `/file <path>` sends files from the workspace as real chat attachments, not pasted text. Each file must be under 8 MB.
- **Clear all files.** Open ⚙ Settings and tap **Clear all files** twice. This deletes user files in `/workspace` only; protected core and bridge files are kept. Stop the agent first.
- **In-app updates.** Open ⚙ Settings → **Update** to check the latest GitHub release, read the notes, download the `.ipa`, and hand it to a sideloader or share sheet. Updates never delete workspace files.
- **Keep screen awake.** Open ⚙ Settings and turn **Keep screen awake** on. It is on by default and turns off when the app is backgrounded.
- **AltStore source.** Use `https://raw.githubusercontent.com/tbhidkwhy379/deepseek-ios-agent/main/source.json`.
- **Background mode.** In ⚙ Settings, choose **Run in background**: **Off** or **Location**. Location keeps the whole app and bridge running when you leave it. Without location, the app keeps running for the background time iOS allows. Silent audio is removed.
- **Background recovery.** The app does not suspend iSH when it goes to the background. A watchdog checks the bridge while the app is hidden and recovers it if it stops answering. `da_bridge.py` guards broken connections and restarts its listener if it fails. If background time ends, iSH saves its listening sockets and reopens them when the app returns.
- **Custom app icon.** Upload your own image to change the app icon.

## Download

Latest release: **Version 1.0.9** — https://github.com/tbhidkwhy379/deepseek-ios-agent/releases/tag/v1.0.9

- [DeepSeekAgent-1.0.9.ipa](https://github.com/tbhidkwhy379/deepseek-ios-agent/releases/download/v1.0.9/DeepSeekAgent-1.0.9.ipa) — the unsigned app file.
- [deepseek-ios-agent-1.0.9-source.zip](https://github.com/tbhidkwhy379/deepseek-ios-agent/releases/download/v1.0.9/deepseek-ios-agent-1.0.9-source.zip) — the complete source code, including the vendored iSH core.

Older versions are still here: https://github.com/tbhidkwhy379/deepseek-ios-agent/releases

## Install from source (AltStore / SideStore / LiveContainer)

You can install or update the app straight from the source URL inside a supported sideloader. This works as a download method on the following apps:

- **AltStore** — add the source URL, then tap **Install** next to DeepSeek Agent.
- **SideStore** — add the source URL, then tap **Install** next to DeepSeek Agent.
- **LiveContainer** — add the source URL, then install DeepSeek Agent from the source list.

Source URL:

`https://raw.githubusercontent.com/tbhidkwhy379/deepseek-ios-agent/main/source.json`

Steps:

1. Open your sideloader app (AltStore, SideStore or LiveContainer).
2. Add the source URL above.
3. Find **DeepSeek Agent** in the source list.
4. Tap **Install** (or **Get**) to download and sign the app.
5. Trust the developer profile in iOS Settings if asked.

Updates appear automatically in the sideloader when a new version is published.

## How to use

1. Open the app and log in to DeepSeek.
2. On first launch, wait for the Alpine Linux runtime to finish its first-start package install. Open ⚙ Settings → **Runtime log** to see progress.
3. Tap the 🤖 Agent pill to open the panel.
4. Tap **Start**. The app checks the embedded Linux bridge and the DeepSeek page, then starts the session without sending a prompt.
5. Tap **Send Prompt** to send the system prompt to DeepSeek. Tap it again at any time when the agent is idle to send the prompt again.
6. Type your task in the DeepSeek chat box and send it.
7. Use **Bridge?** to check the runtime and tools. It should show `embedded Alpine Linux (iSH)` and a ✓ for `python`, `node` and `git`.
8. Use **Stop** to stop the agent, **Compact** to start a fresh chat with a summary, and ⚙ Settings for the background mode, timeouts, GitHub token and **Clear all files**.

### First-start install

The Alpine rootfs is generated at build time and is not stored in Git. On first launch the app copies it into Application Support and runs the package install inside the embedded Linux shell. The shell shares the app's network. If the install fails, keep the app open and connected, then reopen the app or use **Runtime log** to read the error. Later launches skip the install.

The base image has `apk` and `ca-certificates`; the app adds:

```
apk update && apk add --no-cache git nodejs npm python3 py3-pip ca-certificates
```

Optional tools (not installed by default, to keep the IPA smaller):

```
apk add build-base python3-dev   # compile Python C extensions
apk add github-cli              # gh command
```

### Agent commands

| Command | What it does |
| --- | --- |
| `/py <code or file.py>` | Runs Python 3. Uses the embedded Linux runtime (or the in-app Python fallback). |
| `/node <code or file.js>` | Runs Node.js in Alpine. |
| `/linux <shell command>` | Runs an Alpine shell command in `/workspace`. |
| `/github <git or gh command>` | Runs git or the GitHub CLI in `/workspace`. Uses the saved token. |
| `/file <path>` | Sends a workspace file to the chat as an attachment. |
| `/compact <summary>` | Starts a new chat and continues from the summary. |
| `/wait <seconds>` | Waits 1-300 seconds, then returns `Wait finished (<N>s)`. |
| `/download <url> [path]` | Downloads one http(s) file into `/workspace` and waits. |
| `/install <package...>` | Runs `apk add --no-cache` and waits for completion. |
| `/pip <package...>` | Runs `pip install` for Python packages (and `-r requirements.txt`) and waits for completion. |
## Disclaimer & Terms of Service

This project is an independent, non-commercial tool provided for educational and personal use only. Users are responsible for complying with DeepSeek's Terms of Service and applicable usage policies. Automated interaction with consumer web interfaces may result in rate limiting, CAPTCHAs, or account restrictions. Use light and careful workflows.

## License

This project is licensed under the **GNU General Public License, version 3.0 or later** (GPL-3.0-or-later). The full license text is in [LICENSE](LICENSE). You can use, modify, and share this project under GPL-3.0. Any distributed version must include the source code and the same license.

Required Notice: Copyright 2026 tbhidkwhy379 (https://github.com/tbhidkwhy379/deepseek-ios-agent)

### iSH and third-party notices

This app includes the iSH core (Linux shell for iOS) from https://github.com/ish-app/ish, vendored at commit `35bf43d137364ebbbc155be7d1d7aa980b49333d`.

- iSH is Copyright (c) the iSH contributors and is licensed under **GPL-3.0**. The upstream license notes and contributor list are in [ish/LICENSE.md](ish/LICENSE.md).
- The additional terms for App Store distribution are in [ish/LICENSE.IOS](ish/LICENSE.IOS) and apply to iSH and this app.
- Changes and the list of vendored files are in [ish/VENDORED.md](ish/VENDORED.md). The host glue is in [ISHHost.m](ISHHost.m), [LinuxRuntimeManager.swift](LinuxRuntimeManager.swift), and the scripts in [scripts/](scripts/).
- The app also uses BeeWare Python-Apple-support (Python 3 for iOS) and Alpine Linux packages downloaded inside the app. Those components keep their own licenses.
- The complete corresponding source for this app is this repository and the source zip attached to each release. No additional permission is needed to obtain it; it is publicly available here under GPL-3.0.
