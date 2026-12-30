<p align="center"><img src="Artwork/Chernushka.png" width="100" alt="Chernushka"></p>

<h1 align="center">Chernushka Lite 5.0.1</h1>

<p align="center"><a href="README.md">Русский</a> · <strong>English</strong></p>

**Chernushka is a Rust app for working with AI agents.** Choose the regular version for built-in offline dictation with Telegram TinyASR, or Lite for a smaller download with system dictation.

| Edition | macOS 13+ · Intel and Apple Silicon | Windows 10/11 · x64 |
|---|---|---|
| Chernushka · TinyASR | [Download DMG](https://github.com/porubovsky/chernushka/releases/download/v5.0.1/Chernushka-5.0.1-macOS-universal.dmg) | [Download ZIP](https://github.com/porubovsky/chernushka/releases/download/v5.0.1/Chernushka-5.0.1-Windows-x64.zip) |
| Chernushka Lite · Apple Speech / Win+H | [Download DMG](https://github.com/porubovsky/chernushka/releases/download/v5.0.1/Chernushka-Lite-5.0.1-macOS-universal.dmg) | [Download ZIP](https://github.com/porubovsky/chernushka/releases/download/v5.0.1/Chernushka-Lite-5.0.1-Windows-x64.zip) |

Install one edition at a time. Both use the same local profile. Check your dictation setting after switching. Windows voice typing uses an online service. External Whisper is optional in both editions.

[Checksums](https://github.com/porubovsky/chernushka/releases/download/v5.0.1/SHA256SUMS.txt) · [Release notes](https://github.com/porubovsky/chernushka/releases/tag/v5.0.1) · [Lite source](https://github.com/porubovsky/chernushka/tree/lite/Rust)

![Paper theme with a project chat](Artwork/screenshots/paper.png)

## Installation

- **macOS 13+ · Apple Silicon and Intel.** Open the DMG and drag Chernushka Rust into Applications. The app is ad hoc signed and has no Apple notarization.
- **Windows 10 and 11 · x64.** Extract the ZIP and run Chernushka.exe. Keep WebView2Loader.dll alongside it. Requires [Microsoft Edge WebView2 Runtime](https://developer.microsoft.com/microsoft-edge/webview2/). This unsigned build has yet to be tested on Windows.

## First conversation

1. Select the engines you use in Settings. Sign in through the installed CLI client or save an API key for direct API access.
2. Open a project folder. Use Plan to inspect the code and discuss changes.
3. Switch to editing and check permissions before asking the agent to make changes. Full access allows work outside the project folder.

![Dusk theme with the same project chat](Artwork/screenshots/dusk.png)

Both screenshots show the Mac interface with a sample conversation.

## Source and documentation

The Rust core uses the system WebKit on Mac and WebView2 on Windows for the interface.

[macOS](Rust/macOS/) · [Windows](Rust/Windows/) · [Mac feature comparison with 4.2.4 (Russian)](Rust/macOS/PARITY.ru.md) · [Previous documentation](https://github.com/porubovsky/chernushka/blob/v4.2.4/README.en.md)
