<p align="center"><img src="Artwork/Chernushka.png" width="100" alt="Чернушка"></p>

<h1 align="center">Chernushka 5.0.0</h1>

<p align="center"><strong>Русский</strong> · <a href="README.en.md">English</a></p>

**Чернушка перешла на Rust.** В версии 5.0.0 для macOS и Windows появился новый интерфейс с двумя темами — «Бумага» и «Сумерки». Откройте папку проекта, выберите агента или соберите команду моделей и начните диалог.

[Скачать для macOS](https://github.com/porubovsky/chernushka/releases/download/v5.0.0/Chernushka-5.0.0-macOS-universal.dmg) · [Скачать для Windows](https://github.com/porubovsky/chernushka/releases/download/v5.0.0/Chernushka-5.0.0-Windows-x64.zip) · [Контрольные суммы](https://github.com/porubovsky/chernushka/releases/download/v5.0.0/SHA256SUMS.txt)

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
