<p align="center"><img src="Artwork/PoruBot-Icon.png" width="88" alt="Иконка Chernushka"></p>

<h1 align="center">Chernushka</h1>

<p align="center"><strong>Русский</strong> · <a href="README.en.md">English</a></p>

**Chernushka — графическая оболочка для ИИ-агентов командной строки (CLI) на macOS и Windows.** Вы выбираете агента и папку проекта, пишете задачу в окне приложения и видите ответ там же. Chernushka запускает CLI выбранного агента и показывает ход его работы.

**Подключение по API-ключу встроено в приложение.** Ключ своего провайдера можно ввести прямо в окне. Если агент поддерживает вход через аккаунт, можно использовать и этот способ.

<p align="center"><strong>Chernushka 3.5.2</strong> · <a href="https://github.com/porubovsky/chernushka/releases/download/v3.5.2/Chernushka-3.5.2-macOS-universal.dmg">macOS DMG (Apple Silicon и Intel)</a> · <a href="https://github.com/porubovsky/chernushka/releases/download/v3.5.2/Chernushka-3.5.2-Windows-x64.zip">Windows x64 ZIP</a> · <a href="https://github.com/porubovsky/chernushka/releases/tag/v3.5.2">Примечания к релизу и SHA‑256</a></p>

![Интерфейс Chernushka на macOS с демонстрационным анализом продаж](Artwork/screenshots/macos-agent.png)

![Chernushka 3.5.2 на Windows в тёмной теме, режим IDE со шрифтом Manrope](Artwork/screenshots/windows-3.5.2-ide.png)

## Как начать

1. **Установите приложение.** На macOS 13+ (Intel и Apple Silicon) откройте DMG и перетащите Chernushka в «Программы». На Windows 10/11 x64 распакуйте ZIP и откройте `Chernushka.exe`.
2. **Выберите агента.** Если его CLI ещё не установлен, Chernushka скачает и запустит официальный установщик.
3. **Подключитесь и запустите задачу.** Введите API-ключ в разделе «Подключение» или выберите доступный вход через аккаунт. Укажите папку проекта и напишите, что нужно сделать. Например: «Посмотри таблицу продаж и найди самый загруженный день».

## Агенты и способы входа

| Агент | API-ключ | Вход через аккаунт |
| --- | --- | --- |
| Antigravity | Gemini из Google AI Studio | Аккаунт CLI |
| Codex | OpenAI | ChatGPT на macOS, аккаунт CLI на Windows |
| Claude Code | Anthropic | Аккаунт CLI |
| [Gateway](Gateway/README.md) | Gemini и DeepSeek через Apps Script | Файлы проекта, тесты и сборка с подтверждением команд |
| DeepSeek | Прямое подключение без CLI | Требуется API-ключ |
| Сторонние API | OpenAI, Anthropic, OpenRouter, локальные серверы | Отдельный ключ и каталог на подключение |

Для «Аккаунта CLI» кнопка «Как войти…» покажет команду входа. В режиме «ChatGPT» на macOS Chernushka использует текущую сессию Codex CLI. Если сессии ещё нет, кнопка «Войти через ChatGPT…» откроет вход в браузере.

Если хотите сохранить ключ, на macOS включите «Запоминать ключ», а на Windows нажмите «Сохранить ключ». Приложение использует Связку ключей macOS или зашифрованное хранилище профиля Windows.

## Что есть в приложении

- **Настройки запуска.** Выберите модель и уровень размышлений. Режимы «Код», «Данные» и «Вопрос» добавляют инструкции к задаче. В «Свободном» режиме отправляется введённый текст. Шаблоны можно редактировать.
- **Ход работы и ответ.** Следите за этапами, читайте и копируйте ответ по мере его поступления, останавливайте или повторяйте запрос. Если агент уже изменил файлы, остановка не отменяет эти правки.
- **Переписки.** Продолжайте сохранённые разговоры Codex и Antigravity. В списке Codex можно найти локальные разговоры CLI из других папок.
- **Расход.** Смотрите количество токенов, если CLI его сообщает. Для Claude Code и OpenRouter также доступна оценка стоимости, когда есть данные для расчёта.

На macOS «История» хранит до 150 запусков, а «Размышления» показывает текст, который передал CLI. Кнопка «Проверить обновления…» проверяет релизы на GitHub. В Windows есть светлая, тёмная и системная темы. Язык меняется в верхней строке окна и применяется при следующем запуске.

## Картинки

В режиме «Картинка» можно создать изображение через Google или OpenAI. Введите описание и при необходимости добавьте образец в PNG, JPEG или WebP до 10 МБ. Образец отправляется выбранному провайдеру вместе с запросом. Результат появится в окне и сохранится отдельным файлом в выбранной папке.

Для Google и OpenAI можно использовать API-ключ. На macOS для OpenAI также доступен вход через ChatGPT. В этом режиме генерация идёт через Codex и расходует его лимит.

![Режим «Картинка» на macOS с демонстрационным запросом и результатом](Artwork/screenshots/macos-image.png)

<details>
<summary>Доступ к файлам и командам</summary>

Выберите папку, в которой агент будет работать. В разделе «Доступ агента» можно расширить этот доступ. Настройки сохраняются между запусками. В режиме «План» расширенный доступ отключён. Для Antigravity есть отдельные переключатели для команд, других папок и запуска без песочницы в пределах разрешений ОС.

На Windows Claude Code и OpenRouter могут работать с файлами. Для запуска команд выберите Antigravity или Codex.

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

**Стабильный релиз.** Поставьте тег на нужный коммит в `main` и отправьте его на GitHub. Пример для версии 4.0.0:

```bash
git tag -a v4.0.0 -m "Chernushka 4.0.0"
git push origin v4.0.0
```

GitHub Actions подставит версию из тега в обе сборки и опубликует стабильный релиз с ZIP, DMG и `SHA256SUMS.txt` после успешных проверок.

</details>
