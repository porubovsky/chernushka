# Проверка переноса ключей и восстановления каталога

Используйте нового локального пользователя ОС или одноразовую виртуальную машину без синхронизации паролей. Отключите сеть. Не запускайте запросы к моделям. Сделайте снимок виртуальной машины до первого запуска. Если папка приложения, её старая версия или одна из тестовых записей уже существует, начните с чистого профиля.

## macOS

1. Убедитесь, что в `~/Library/Application Support` нет папок `Chernushka` и `Chernushka Preview`. В «Связке ключей» проверьте отсутствие обеих записей, указанных ниже.
2. Создайте искусственный ключ в Терминале.

```sh
security add-generic-password -s local.antigravity.tasks.api-key -a DEEPSEEK_API_KEY -w fixture-chernushka-offline-123456789
```

3. Запустите приложение, откройте подключения и завершите приложение. При запросе Связки разрешите доступ к тестовой записи. В папке приложения должен появиться `connections.json` с идентификатором `legacy-DEEPSEEK_API_KEY`. Проверьте копию и исходник в том же профиле. Обе команды должны вывести OK.

```sh
for entry in local.antigravity.tasks.api-key:DEEPSEEK_API_KEY local.antigravity.tasks.connection:legacy-DEEPSEEK_API_KEY
do
  test "$(security find-generic-password -s "${entry%:*}" -a "${entry#*:}" -w)" = fixture-chernushka-offline-123456789 && echo OK
done
```

## Windows

1. В PowerShell под новым пользователем создайте тестовый ключ через DPAPI.

```powershell
Add-Type -AssemblyName System.Security
$root = Join-Path $env:LOCALAPPDATA 'Chernushka'
if ((Test-Path $root) -or (Test-Path "$root 4 Preview")) { throw 'Нужен чистый профиль' }
New-Item -ItemType Directory -Path $root
$legacy = Join-Path $root 'DEEPSEEK_API_KEY.bin'
$expected = 'fixture-chernushka-offline-123456789'
$scope = [Security.Cryptography.DataProtectionScope]::CurrentUser
[IO.File]::WriteAllBytes($legacy,[Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::UTF8.GetBytes($expected),$null,$scope))
```

2. Запустите приложение, откройте подключения, завершите приложение. В том же окне PowerShell проверьте оба файла.

```powershell
foreach ($file in @($legacy,(Join-Path $root 'connections/legacy-DEEPSEEK_API_KEY.bin'))) {
  $plain = [Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($file),$null,$scope)
  if ([Text.Encoding]::UTF8.GetString($plain) -cne $expected) { throw 'Ключ не совпадает' }
  'OK'
}
```

## Обе платформы

1. Откройте `connections.json` в папке приложения. Ожидается версия 2, одна запись DeepSeek, отсутствие строки `fixture-chernushka`. Сохраните копию файла за пределами папки приложения.
2. При закрытом приложении замените массив `models` этой записи на `["offline-a","offline-b"]`. Сохраните UTF-8 без BOM. Дважды запустите приложение без сети. Сверьте массив после каждого выхода. Не должно быть дублей или потери ключа. Повторите проверку обоих хранилищ.
3. При закрытом приложении замените весь JSON на один символ `{`. При следующем запуске проверьте уведомление о повреждении. Закройте приложение. Найдите новый файл `*.bak` рядом с реестром и проверьте, что он содержит исходный символ. Ключи должны оставаться доступными. Восстановите исправную копию JSON и повторите проверку.
4. Для проверки отката верните снимок профиля со старым ключом до первого запуска или запустите предыдущую сборку в копии тестового профиля с исходным хранилищем. Убедитесь, что она читает старый ключ без повторного ввода. Удалите одноразовый профиль после проверки.
