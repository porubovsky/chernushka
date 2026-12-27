<p align="center"><img src="Artwork/PoruBot-Icon.png" width="88" alt="Chernushka icon"></p>

<h1 align="center">Chernushka</h1>

<p align="center"><a href="README.md">Русский</a> · <strong>English</strong></p>

**Chernushka is a desktop app for working with AI agents on macOS and Windows.** Open a project folder, choose a model and describe the task. Use a command-line agent (CLI) with your existing account or connect a provider directly with an API key.

**Chernushka 4.2.4** · [macOS 13+ · Intel / Apple Silicon](https://github.com/porubovsky/chernushka/releases/download/v4.2.4/Chernushka-4.2.4-macOS-universal.dmg) · [Windows x64](https://github.com/porubovsky/chernushka/releases/download/v4.2.4/Chernushka-4.2.4-Windows-x64.zip) · [Release notes](https://github.com/porubovsky/chernushka/releases/tag/v4.2.4) · [SHA-256](https://github.com/porubovsky/chernushka/releases/download/v4.2.4/SHA256SUMS.txt)

## Getting started

1. **Install the app.** On macOS, open the DMG and drag Chernushka to Applications. On Windows 10 or 11, extract the ZIP and open `Chernushka.exe`.
2. **Connect an agent.** Sign in to Codex, Claude Code or Antigravity, or add an API connection. Each connection has its own model list.
3. **Choose a folder and mode.** Use **Plan** to review the project without editing it. Switch to **Build** to make changes with the permissions you grant.

## Dictation

On Mac, click the microphone or press **⇧⌘D**. Choose English or Russian, record up to 55 seconds at a time and review the transcript. You can record more phrases before inserting the text into your draft. Apple Speech defaults to on-device recognition where available. To use [whisper.cpp](https://github.com/ggml-org/whisper.cpp), install `whisper-cli` separately and select a multilingual `.bin` model.

On Windows, click **Dictate · Win+H** to start Windows voice typing in the prompt field. Review the text before sending.

## Projects and imported chats

Folders from your history appear automatically. Expand a folder under **Imported** to see its chats. Removing a project from the list keeps its files and conversations intact.

## Web and permissions

To share a specific page, choose **Web** on Mac or **Web · URL** on Windows and paste a direct HTTPS link. Review the draft before sending it. Independent web search depends on the connection.

For DeepSeek through Claude Code, open **Access**. You can review each edit, let the agent handle routine edits or enable full access for the project. In **Build**, full access allows unsandboxed commands, network access and changes outside the project folder. **Plan** stays read-only. Direct API connections offer different tools depending on the provider.

## Work solo or as a team

On **macOS**, turn on **Team** and choose any model from your connected catalogs as the orchestrator. Pick assistants from the same or different providers. The orchestrator can handle a simple request alone or assign independent tasks to up to two assistants at a time, then review their work.

On **Windows**, Codex team mode selects models automatically from your account catalog.

## Inside the app

- **Chat and history.** Resume project conversations, search messages and follow tool activity. On Mac, scroll up to pause automatic scrolling while a reply is coming in.
- **Direct API access.** Connect OpenAI-compatible or Anthropic-compatible services, DeepSeek, a local server or [Gateway](Gateway/README.md). On Mac, supported providers can stream replies and share progress summaries.
- **Project permissions.** On Mac, enable project files and commands separately for each API connection. Assistants can read project files when allowed. In Build, review proposed edits and approve commands individually or for the current task. Unsandboxed commands can access the network and files outside the project.
- **Usage.** View token counts and estimated costs when the provider supplies usage data and rates are available.
- **Images.** Generate images with Google or OpenAI from a prompt and an optional reference image. On Mac, you can also use your ChatGPT account through Codex.

[Version 4.2 guide in Russian](WORKSPACE-4.2.md) · [Chat import script](scripts/import-chats.py)

<details>
<summary>Screenshots from earlier versions</summary>

![Chernushka on macOS showing a sample sales analysis](Artwork/screenshots/macos-agent.png)

![Chernushka 3.5.2 on Windows in dark IDE mode with the Manrope font](Artwork/screenshots/windows-3.5.2-ide.png)

![Chernushka Image mode on macOS with a sample prompt and picture](Artwork/screenshots/macos-image.png)

</details>

<details>
<summary>Build and test</summary>

Run these commands from the repository root.

**macOS.** Install Xcode Command Line Tools. The script packages a universal app for Apple Silicon and Intel, signs it ad hoc, and verifies the DMG. Run `bash macOS/tests/run.sh` to test CLI behavior without API keys.

```bash
bash macOS/package.sh artifacts/Chernushka-macOS-universal.dmg
```

**Windows x64.** Install the .NET 10 SDK and run these commands in PowerShell. The ZIP includes the .NET runtime and fonts. Extract the entire archive and open `Chernushka.exe`.

```powershell
dotnet publish Windows/Skia/Chernushka.csproj -c Release -r win-x64 --self-contained -o artifacts/windows-x64
if ($LASTEXITCODE -ne 0) { throw "Windows build failed" }
Compress-Archive -Path 'artifacts/windows-x64/*' -DestinationPath 'artifacts/Chernushka-Windows-x64.zip' -Force
```

GitHub Actions builds both archives on updates to [the `main` branch](https://github.com/porubovsky/chernushka/actions/workflows/windows-preview.yml?query=branch%3Amain).

**Stable release.** Tag the intended commit on `main` and push the tag to GitHub. For example, for version 4.2.0:

```bash
git tag -a v4.2.0 -m "Chernushka 4.2.0"
git push origin v4.2.0
```

GitHub Actions stamps both builds with the tag version and publishes a stable release with the ZIP, DMG, and `SHA256SUMS.txt` after verification passes.

</details>
