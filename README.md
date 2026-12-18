# deepseek-ios-agent

An unsigned iOS app (IPA) that turns DeepSeek Chat into a coding agent on your iPhone. It opens `chat.deepseek.com` in a web view and runs the agent scripts inside the app. Credit to Claude and Freebuff.

## Features

- **Agent inside DeepSeek.** The app adds a small agent panel to chat.deepseek.com. The agent reads the model's command blocks, runs them, and sends the results back.
- **Coding tools.** Use `/py`, `/node`, `/linux` and `/github` for Python, Node.js, shell commands and git/GitHub.
- **Built-in Python 3.** The app carries its own Python and starts `bridge.py` by itself. `/py` works without any extra app. Files live in the app's `workspace` folder, which you can open in the Files app.
- **iSH shell support.** `/linux`, `/node` and `/github` run in the iSH app. Open iSH and run `cd /workspace && python3 bridge.py`. The app uses the iSH bridge when it is on. Tap **Bridge?** in the agent panel to see which bridge is active.
- **Draggable panel.** Touch and drag the 🤖 Agent pill to move the panel. A tap opens or closes it. The app remembers the place.
- **Background modes.** In ⚙ Settings, choose **Run in background**: **Off**, **Silent audio** or **Location**. Both audio and location keep the app awake when you leave it. The agent keeps working while the app is hidden.
- **Command replies.** Every command result starts with `Result:`. The prompt tells DeepSeek to put `|~|` after a command block. The agent sees `|~|` and clicks DeepSeek's Stop button to end the reply.
- **Send files as files.** The agent can use `/file <path>` to send files from the workspace as real chat attachments, not pasted text. Each file must be under 8 MB.
- **Clear all files.** Open ⚙ Settings and tap **Clear all files** twice. This deletes every file and folder in the workspace. Stop the agent first.
- **Custom app icon.** Upload your own image to change the app icon.

## Download

Latest release: **Version 1.0.8** — https://github.com/tbhidkwhy379/deepseek-ios-agent/releases/tag/v1.0.8

- [DeepSeekAgent-1.0.8.ipa](https://github.com/tbhidkwhy379/deepseek-ios-agent/releases/download/v1.0.8/DeepSeekAgent-1.0.8.ipa) — the unsigned app file.
- [deepseek-ios-agent-1.0.8-source.zip](https://github.com/tbhidkwhy379/deepseek-ios-agent/releases/download/v1.0.8/deepseek-ios-agent-1.0.8-source.zip) — the source code.

Older versions are still here: https://github.com/tbhidkwhy379/deepseek-ios-agent/releases

## Install with SideStore

The IPA is unsigned, so you must sign it before you install it.

1. Download `DeepSeekAgent-1.0.8.ipa` on your iPhone.
2. Open SideStore and tap the **+** button.
3. Pick the IPA file.
4. SideStore signs the app with your Apple ID and installs it.
5. Open the Settings app and trust the developer profile if iOS asks you to.

## How to use

1. Open the app and log in to DeepSeek.
2. Tap the 🤖 Agent pill to open the panel.
3. Tap **Start**. The agent sends its instructions to DeepSeek.
4. Type your task in the DeepSeek chat box and send it.
5. Use **Stop** to stop the agent, **Compact** to start a fresh chat with a summary, and **Bridge?** to check the bridge.
6. Open ⚙ Settings to change the agent options, pick a background mode, or clear workspace files.

### Agent commands

| Command | What it does |
| --- | --- |
| `/py <code or file.py>` | Runs Python 3. Works in the app. |
| `/node <code or file.js>` | Runs Node.js. Needs the iSH bridge. |
| `/linux <shell command>` | Runs a shell command in `/workspace`. Needs the iSH bridge. |
| `/github <git or gh command>` | Runs git or the GitHub CLI. Needs the iSH bridge. |
| `/file <path>` | Sends a workspace file to the chat as an attachment. |
| `/compact <summary>` | Starts a new chat and continues from the summary. |

## Build and release

Every push to `main` runs the **Build unsigned IPA** workflow and makes an IPA artifact.

To publish a release, run the workflow by hand and enter a version, for example `1.0.9`. The workflow creates the release with the IPA and source zip.

### Change the app icon

Upload your image to the repository root as `app-icon.png`. A 1024×1024 square image works best. You can also use `app-icon.jpg`, `app-icon.jpeg`, `AppIcon.png` or `logo.png`. The build uses this image as the app icon. If no image is there, the build uses the default robot icon.

## Disclaimer & Terms of Service

This project is an independent, non-commercial tool provided for educational and personal use only. Users are responsible for complying with DeepSeek's Terms of Service and applicable usage policies. Automated interaction with consumer web interfaces may result in rate limiting, CAPTCHAs, or account restrictions—if you run heavy or continuous agent workflows, toggle on **API Fallback Mode** and use an official API key.

## License
This project is licensed under the **PolyForm Noncommercial License 1.0.0**.
You are free to use, modify, and share this code for non-commercial purposes, **but you may not sell it** or use it for commercial gain.

Required Notice: Copyright 2026 tbhidkwhy379 (https://github.com/tbhidkwhy379/deepseek-ios-agent)
