# deepseek-ios-agent
a ipa for DeepSeek to turn into a agent running on your phone.(credit Claude and Freebuff)

## Downloads

Version 1.0.7 release: https://github.com/tbhidkwhy379/deepseek-ios-agent/releases/tag/v1.0.7

- [DeepSeekAgent-1.0.7.ipa](https://github.com/tbhidkwhy379/deepseek-ios-agent/releases/download/v1.0.7/DeepSeekAgent-1.0.7.ipa) — the unsigned app file.
- [deepseek-ios-agent-1.0.7-source.zip](https://github.com/tbhidkwhy379/deepseek-ios-agent/releases/download/v1.0.7/deepseek-ios-agent-1.0.7-source.zip) — the source code.

Version 1.0.7 adds:

- **Drag the agent panel.** Touch the 🤖 Agent pill and drag it. A tap still opens and closes the panel. The app remembers the place.
- **Run in the background.** Open ⚙ Settings and pick **Run in background**: **Off**, **Silent audio** or **Location**. Silent audio plays a quiet loop. Location uses the phone's location and shows a blue arrow. Both keep the app awake. Choose the one you like. Location asks for permission the first time.
- **Change the app icon.** Upload your image to the repository root as `app-icon.png` (a square image works best, 1024×1024). You can also use `app-icon.jpg`, `app-icon.jpeg`, `AppIcon.png` or `logo.png`. The build uses it as the app icon. If no image is there, the build uses the default robot icon. Run the **Build unsigned IPA** workflow and enter a version to make a release.

Version 1.0.6 has Python 3 inside the app. The app starts `bridge.py` by itself, so you do not need to start it by hand. The built-in bridge runs `/py` code (it can read and write files in the app's `workspace` folder).

Some commands need the iSH app: `/linux`, `/node` and `/github` run in the iSH shell. To use them, open iSH and run `cd /workspace && python3 bridge.py`. The app uses the iSH bridge when it is on. Use the **Bridge?** button in the agent panel to see which bridge is active.

Version 1.0.5 sends the same browser name (user agent) as real Safari on iOS 26 and newer.

Older versions are still here: https://github.com/tbhidkwhy379/deepseek-ios-agent/releases

### Install with SideStore

The IPA is unsigned, so you must sign it before you install it.

1. Download `DeepSeekAgent-1.0.7.ipa` on your iPhone.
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
