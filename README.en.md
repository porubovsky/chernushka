<p align="center"><img src="Artwork/PoruBot-Icon.png" width="88" alt="Chernushka icon"></p>

<h1 align="center">Chernushka</h1>

<p align="center"><a href="README.md">Русский</a> · <strong>English</strong></p>

**Chernushka is a graphical interface for command-line AI agents on macOS and Windows.** Pick an agent and a project folder, write a task in the app, and read the answer in the same window. Chernushka runs the selected agent's CLI and shows its progress.

**API key setup is built in.** Enter your provider's key in the app, or sign in with an account if the agent supports it.

<p align="center"><strong>Chernushka 3.5.2</strong> · <a href="https://github.com/porubovsky/chernushka/releases/download/v3.5.2/Chernushka-3.5.2-macOS-universal.dmg">macOS DMG (Apple Silicon and Intel)</a> · <a href="https://github.com/porubovsky/chernushka/releases/download/v3.5.2/Chernushka-3.5.2-Windows-x64.zip">Windows x64 ZIP</a> · <a href="https://github.com/porubovsky/chernushka/releases/tag/v3.5.2">Release notes and SHA‑256</a></p>

![Chernushka on macOS showing a sample sales analysis](Artwork/screenshots/macos-agent.png)

![Chernushka 3.5.2 on Windows in dark IDE mode with the Manrope font](Artwork/screenshots/windows-3.5.2-ide.png)

## Getting started

1. **Install the app.** On macOS 13+ (Intel and Apple Silicon), open the DMG and drag Chernushka to Applications. On Windows 10/11 x64, extract the ZIP and open `Chernushka.exe`.
2. **Pick an agent.** If its CLI is missing, Chernushka downloads and runs the official installer.
3. **Connect and run a task.** Enter your key under Connection or choose a supported account sign-in option. Select a project folder and describe the task. For example: “Look at the sales spreadsheet and find the busiest day.”

## Agents and sign-in options

| Agent | API key | Account sign-in |
| --- | --- | --- |
| Antigravity | Gemini key from Google AI Studio | CLI account |
| Codex | OpenAI | ChatGPT on macOS, CLI account on Windows |
| Claude Code | Anthropic | CLI account |
| DeepSeek | Direct API without CLI | API key required |
| External APIs | OpenAI, Anthropic, OpenRouter, local servers | Separate credentials and catalogs |

For a CLI account, **How to sign in…** shows the sign-in command. With **ChatGPT** on macOS, Chernushka uses your current Codex CLI session. If you need to sign in, **Sign in with ChatGPT…** opens the sign-in page in your browser.

To keep a key, use **Remember key** on macOS or **Save key** on Windows. The app uses macOS Keychain or encrypted storage tied to your Windows profile.

## What you can do

- **Set up a run.** Choose a model and thinking level. **Code**, **Data**, and **Question** add instructions to the task. **Freeform** sends your text as written. You can customize the templates.
- **Follow the run and read the answer.** See the steps and copy the answer as it comes in. You can stop or repeat the request. Stopping leaves any file changes the agent has already made.
- **Continue conversations.** Reopen saved Codex and Antigravity conversations. The Codex picker also finds local CLI conversations from other folders.
- **Check usage.** See token counts when the CLI reports them. Cost estimates are also available for Claude Code and OpenRouter when there is enough information to calculate them.

On macOS, **History** keeps up to 150 runs and **Thinking** shows text supplied by the CLI. **Check for updates…** checks GitHub releases. On Windows, you can choose a light, dark, or system theme. Change the language in the toolbar and restart the app to apply it.

## Images

Use **Image** to create a picture with Google or OpenAI. Enter a description and optionally attach a PNG, JPEG, or WebP reference up to 10 MB. The reference is sent to the selected provider with your request. The result appears in the app and is saved as a separate file in the working folder.

Google and OpenAI support API key access. On macOS, OpenAI also offers ChatGPT sign-in. That option uses your Codex usage limits.

![Chernushka Image mode on macOS with a sample prompt and picture](Artwork/screenshots/macos-image.png)

<details>
<summary>File and command access</summary>

Choose the folder the agent will work in. Use **Agent access** to allow broader access. Settings are saved between runs. Plan mode leaves broader access disabled. Antigravity has separate controls for commands, other folders, and running commands outside the sandbox within your operating system permissions.

On Windows, Claude Code and OpenRouter can work with files. To run shell commands, choose Antigravity or Codex.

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

**Stable release.** Tag the intended commit on `main` and push the tag to GitHub. For example, for version 4.0.0:

```bash
git tag -a v4.0.0 -m "Chernushka 4.0.0"
git push origin v4.0.0
```

GitHub Actions stamps both builds with the tag version and publishes a stable release with the ZIP, DMG, and `SHA256SUMS.txt` after verification passes.

</details>
