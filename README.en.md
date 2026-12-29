<p align="center"><img src="Artwork/Chernushka.png" width="100" alt="Chernushka"></p>

<h1 align="center">Chernushka 5.0.0</h1>

<p align="center"><a href="README.md">Русский</a> · <strong>English</strong></p>

**Chernushka has moved to Rust.** Version 5.0.0 brings a new interface to macOS and Windows with Paper and Dusk themes. Open a project folder and work with one AI agent or a team of models.

[Download for macOS](https://github.com/porubovsky/chernushka/releases/download/v5.0.0/Chernushka-5.0.0-macOS-universal.dmg) · [Download for Windows](https://github.com/porubovsky/chernushka/releases/download/v5.0.0/Chernushka-5.0.0-Windows-x64.zip) · [Checksums](https://github.com/porubovsky/chernushka/releases/download/v5.0.0/SHA256SUMS.txt)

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
