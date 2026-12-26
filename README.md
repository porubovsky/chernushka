<p align="center"><img src="Artwork/PoruBot-Icon.png" width="88" alt="Иконка Chernushka"></p>

<h1 align="center">Chernushka</h1>

<p align="center"><strong>Русский</strong> · <a href="README.en.md">English</a></p>

**Chernushka — графическая оболочка для ИИ-агентов на macOS и Windows.** Откройте папку проекта, выберите модель и опишите задачу. Можно работать через агента командной строки (CLI) со своим аккаунтом или подключить сервис напрямую по API-ключу.

**Chernushka 4.2.2** · [macOS 13+ · Intel / Apple Silicon](https://github.com/porubovsky/chernushka/releases/download/v4.2.2/Chernushka-4.2.2-macOS-universal.dmg) · [Windows x64](https://github.com/porubovsky/chernushka/releases/download/v4.2.2/Chernushka-4.2.2-Windows-x64.zip) · [Что нового](https://github.com/porubovsky/chernushka/releases/tag/v4.2.2) · [SHA-256](https://github.com/porubovsky/chernushka/releases/download/v4.2.2/SHA256SUMS.txt)

## Как начать

1. **Установите приложение.** На Mac откройте DMG и перетащите Chernushka в «Программы». На Windows 10 или 11 распакуйте ZIP и запустите `Chernushka.exe`.
2. **Подключите агента.** Войдите в Codex, Claude Code или Antigravity либо добавьте подключение по API-ключу. У каждого подключения свой список моделей.
3. **Выберите папку и режим.** В **Plan** агент изучит проект и предложит план без правок. В **Build** он сможет изменить файлы и выполнить разрешённые команды.

## Веб и разрешения

Чтобы показать модели конкретную страницу, нажмите **Веб** на Mac или **Веб · URL** на Windows и вставьте прямую HTTPS-ссылку. Проверьте текст в черновике перед отправкой. Самостоятельный поиск зависит от выбранного подключения.

Для DeepSeek через Claude Code откройте **Доступ**. Можно запрашивать разрешение на каждую правку, доверить обычные правки агенту или включить полный доступ для проекта. В **Build** полный доступ разрешает команды без песочницы, работу с сетью и изменение файлов за пределами проекта. В **Plan** запись остаётся запрещённой. При прямом подключении к API набор инструментов зависит от провайдера.

## Одна модель или команда

На **Mac** включите «Команду» и назначьте оркестратором любую модель из подключённых каталогов. Помощников можно выбрать у того же провайдера или у других. Оркестратор решает, справится ли сам, распределяет независимые задачи и проверяет результат. Параллельно могут работать два помощника.

На **Windows** в режиме «Команда» для Codex модели подбираются автоматически из каталога аккаунта.

## Что умеет Chernushka

- **Чат и история.** Продолжайте переписки по проектам, ищите сообщения и следите за действиями агента. На Mac можно прокрутить чат вверх и читать предыдущие сообщения, пока приходит ответ.
- **Прямое подключение по API.** Работайте через сервисы с API в формате OpenAI или Anthropic, DeepSeek, локальные серверы и [Gateway](Gateway/README.md). На Mac текст ответа и сводки появляются по мере поступления, если сервис поддерживает их передачу.
- **Доступ к проекту.** На Mac для каждого API можно отдельно разрешить работу с файлами и запуск команд. Помощникам доступно только чтение. В Build можно проверять правки и разрешать команды по одной или до конца задачи. Команды вне песочницы могут обращаться к сети и файлам за пределами проекта.
- **Расход токенов.** Если сервис передаёт статистику, вы увидите расход токенов. При наличии тарифов приложение рассчитает примерную стоимость.
- **Картинки.** Создавайте изображения через Google или OpenAI по описанию и образцу. На Mac можно использовать аккаунт ChatGPT через Codex.

[Руководство по версии 4.2](WORKSPACE-4.2.md) · [Скрипт импорта переписок](scripts/import-chats.py)

<details>
<summary>Скриншоты предыдущих версий</summary>

![Интерфейс Chernushka на macOS с демонстрационным анализом продаж](Artwork/screenshots/macos-agent.png)

![Chernushka 3.5.2 на Windows в тёмной теме, режим IDE со шрифтом Manrope](Artwork/screenshots/windows-3.5.2-ide.png)

![Режим «Картинка» на macOS с демонстрационным запросом и результатом](Artwork/screenshots/macos-image.png)

</details>

<details>
<summary>Сборка и тесты</summary>

Выполняйте команды из корня репозитория.

**macOS.** Установите Xcode Command Line Tools. Скрипт упакует универсальное приложение для Apple Silicon и Intel, подпишет его ad hoc и проверит DMG. Команда `bash macOS/tests/run.sh` запускает тесты CLI без API-ключей.

```bash
bash macOS/package.sh artifacts/Chernushka-macOS-universal.dmg
```

**Windows x64.** Установите .NET 10 SDK и выполните в PowerShell. ZIP включает среду .NET и шрифты. Для запуска распакуйте весь архив и откройте `Chernushka.exe`.

```powershell
dotnet publish Windows/Skia/Chernushka.csproj -c Release -r win-x64 --self-contained -o artifacts/windows-x64
if ($LASTEXITCODE -ne 0) { throw "Windows build failed" }
Compress-Archive -Path 'artifacts/windows-x64/*' -DestinationPath 'artifacts/Chernushka-Windows-x64.zip' -Force
```

GitHub Actions собирает оба архива при обновлении [ветки `main`](https://github.com/porubovsky/chernushka/actions/workflows/windows-preview.yml?query=branch%3Amain).

**Стабильный релиз.** Поставьте тег на нужный коммит в `main` и отправьте его на GitHub. Пример для версии 4.2.0:

```bash
git tag -a v4.2.0 -m "Chernushka 4.2.0"
git push origin v4.2.0
```

GitHub Actions подставит версию из тега в обе сборки и опубликует стабильный релиз с ZIP, DMG и `SHA256SUMS.txt` после успешных проверок.

</details>
