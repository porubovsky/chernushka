<p align="center"><img src="Artwork/Chernushka.png" width="100" alt="Чернушка"></p>

<h1 align="center">Chernushka Lite 5.0.1</h1>

<p align="center"><strong>Русский</strong> · <a href="README.en.md">English</a></p>

**Чернушка — приложение на Rust для работы с ИИ-агентами.** В основной версии есть встроенная локальная диктовка Telegram TinyASR. Для меньшего размера загрузки выбирайте Лайт с системной диктовкой.

| Версия | macOS 13+ · Intel и Apple Silicon | Windows 10/11 · x64 |
|---|---|---|
| Чернушка · TinyASR | [Скачать DMG](https://github.com/porubovsky/chernushka/releases/download/v5.0.1/Chernushka-5.0.1-macOS-universal.dmg) | [Скачать ZIP](https://github.com/porubovsky/chernushka/releases/download/v5.0.1/Chernushka-5.0.1-Windows-x64.zip) |
| Чернушка Лайт · Apple Speech / Win+H | [Скачать DMG](https://github.com/porubovsky/chernushka/releases/download/v5.0.1/Chernushka-Lite-5.0.1-macOS-universal.dmg) | [Скачать ZIP](https://github.com/porubovsky/chernushka/releases/download/v5.0.1/Chernushka-Lite-5.0.1-Windows-x64.zip) |

Установите один вариант. Обе версии используют общий профиль. После перехода проверьте выбор диктовки в настройках. Системный голосовой ввод Windows использует онлайн-службу. В обеих версиях можно подключить Whisper отдельно.

[Контрольные суммы](https://github.com/porubovsky/chernushka/releases/download/v5.0.1/SHA256SUMS.txt) · [Что нового](https://github.com/porubovsky/chernushka/releases/tag/v5.0.1) · [Исходники Лайт](https://github.com/porubovsky/chernushka/tree/lite/Rust)

![Тема «Бумага» — план работы в чате проекта](Artwork/screenshots/paper.png)

## Установка

- **macOS 13+ · Apple Silicon и Intel.** Откройте DMG и перетащите Chernushka Rust в «Программы». У приложения локальная подпись ad hoc, без нотариального заверения Apple.
- **Windows 10 и 11 · x64.** Распакуйте ZIP и запустите Chernushka.exe. Оставьте WebView2Loader.dll рядом с программой. Нужен [Microsoft Edge WebView2 Runtime](https://developer.microsoft.com/microsoft-edge/webview2/). Сборка без цифровой подписи. Запуск на Windows пока не проверен.

## Первый диалог

1. В настройках выберите нужные движки. Для CLI используйте аккаунт установленного клиента, для прямого API сохраните ключ.
2. Откройте папку проекта. В режиме **План** попросите агента изучить код и предложить изменения.
3. Переключитесь на **Правки**, проверьте уровень доступа и поручите агенту внести изменения. Полный доступ разрешает работу за пределами проекта.

![Тема «Сумерки» — тот же диалог в тёмном оформлении](Artwork/screenshots/dusk.png)

На скриншотах показан интерфейс версии для Mac с демонстрационной перепиской.

## Исходный код и документация

Ядро написано на Rust. Интерфейс работает в системном WebKit на Mac и WebView2 на Windows.

[macOS](Rust/macOS/) · [Windows](Rust/Windows/) · [Что перенесено из 4.2.4 на Mac](Rust/macOS/PARITY.ru.md) · [Документация предыдущей версии](https://github.com/porubovsky/chernushka/tree/v4.2.4)
