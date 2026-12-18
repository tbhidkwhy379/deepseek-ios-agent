# deepseek-ios-agent
a ipa for DeepSeek to turn into a agent running on your phone.(credit Claude and Freebuff)

## Downloads

Version 1.0.8 release: https://github.com/tbhidkwhy379/deepseek-ios-agent/releases/tag/v1.0.8

- [DeepSeekAgent-1.0.8.ipa](https://github.com/tbhidkwhy379/deepseek-ios-agent/releases/download/v1.0.8/DeepSeekAgent-1.0.8.ipa) — the unsigned app file.
- [deepseek-ios-agent-1.0.8-source.zip](https://github.com/tbhidkwhy379/deepseek-ios-agent/releases/download/v1.0.8/deepseek-ios-agent-1.0.8-source.zip) — the source code.

Version 1.0.8 adds:

- **Faster command replies.** The prompt tells DeepSeek to write `|~|` on its own line after a command block. The agent sees `|~|`, clicks DeepSeek's Stop button, and runs the command. Every command result starts with `Result:`.
- **Send files as files.** The agent can use `/file <path>` to attach files from the workspace. The file goes into the chat as a file attachment, not as pasted text. Each file must be under 8 MB.
- **Clear all files.** Open ⚙ Settings and tap **Clear all files** twice. This deletes every file and folder in the workspace. Stop the agent before you do this.

Version 1.0.7 added the draggable agent panel, the background mode choice (**Off**, **Silent audio**, **Location**) in ⚙ Settings, and the changeable app icon. Upload your image to the repository root as `app-icon.png` (1024×1024 works best), then run the **Build unsigned IPA** workflow and enter a version.

Version 1.0.6 has Python 3 inside the app. The app starts `bridge.py` by itself, so you do not need to start it by hand. The built-in bridge runs `/py` code (it can read and write files in the app's `workspace` folder).

Some commands need the iSH app: `/linux`, `/node` and `/github` run in the iSH shell. To use them, open iSH and run `cd /workspace && python3 bridge.py`. The app uses the iSH bridge when it is on. Use the **Bridge?** button in the agent panel to see which bridge is active.

Version 1.0.5 sends the same browser name (user agent) as real Safari on iOS 26 and newer.

Older versions are still here: https://github.com/tbhidkwhy379/deepseek-ios-agent/releases

### Install with SideStore

The IPA is unsigned, so you must sign it before you install it.

1. Download `DeepSeekAgent-1.0.8.ipa` on your iPhone.
2. Open SideStore and tap the **+** button.
3. Pick the IPA file.
4. SideStore signs the app with your Apple ID and installs it.
5. Open the Settings app and trust the developer profile if iOS asks you to.

## Disclaimer & Terms of Service

This project is an independent, non-commercial tool provided for educational and personal use only. Users are responsible for complying with DeepSeek's Terms of Service and applicable usage policies. Automated interaction with consumer web interfaces may result in rate limiting, CAPTCHAs, or account restrictions—if you run heavy or continuous agent workflows, toggle on **API Fallback Mode** and use an official API key.

## License
This project is licensed under the **PolyForm Noncommercial License 1.0.0**.
You are free to use, modify, and share this code for non-commercial purposes, **but you may not sell it** or use it for commercial gain.

Required Notice: Copyright 2026 tbhidkwhy379 (https://github.com/tbhidkwhy379/deepseek-ios-agent)
