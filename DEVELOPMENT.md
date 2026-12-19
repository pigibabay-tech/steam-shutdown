# steam-shutdown — технические заметки

Технические подробности для разработки и сборки. Пользовательская часть —
в [README.md](README.md).

## Структура репозитория

```
src/        исходники: steam-shutdown.cmd (batch-заголовок + PowerShell-часть)
tests/      Pester-тесты ядра (SteamShutdown.Tests.ps1)
dist/       собранный exe (в git не попадает, публикуется в Releases)
LICENSE     лицензия MIT
README.md   описание для пользователя
ROADMAP.md  планы развития
```

Собранный `dist\steam-shutdown.exe` в git не входит: в репозитории только
исходник, а в GitHub Releases кладётся один exe.

## Устройство исходника

`src\steam-shutdown.cmd` состоит из двух частей:

1. **Batch-заголовок** (всё до строки `#:PSMAIN`) — консольный запуск для
   отладки и скриптов: находит в этом же файле маркер `#:PSMAIN`, вырезает
   PowerShell-часть во временный `.ps1` в `%TEMP%`, запускает его с `-Console`
   и переданными ключами, затем удаляет временный файл.
2. **PowerShell-часть** (всё после `#:PSMAIN`) — ядро, консольный режим и
   WinForms-GUI. Именно она подаётся на вход ps2exe при сборке exe.

Версия хранится в `$script:AppVersion` (`1.1.0`); версия ресурса exe — `1.1.0.0`.

### Параметры

`-Test`, `-Once`, `-Force`, `-AllowIdle`, `-Console`.

- exe без `-Console`: интерактивный запуск открывает GUI. `-Test` сразу
  открывает экран теста, `-Once` — экран проверки.
- `.cmd` всегда добавляет `-Console`: консольный режим, как в v1.0.x.
- exe с `-Console` и `steam-shutdown.cmd` работают консольно.
- Если окружение неинтерактивное (`[Environment]::UserInteractive` = false),
  программа тоже уходит в консольный режим — GUI в нём не поднять.

### Настройки

В начале PowerShell-части:

```powershell
$script:AppVersion    = '1.1.0'
$script:QuietMinutes  = 5
$script:CheckSeconds  = 30
$script:ShutdownDelay = 120
$script:CloseSteam    = $true
$script:ErrorLogPath  = $null   # переопределение пути журнала (для тестов)
```

Менять их — значит собирать свою версию exe (см. «Сборка exe»).

## Логика состояний Steam

Ключевые функции вынесены отдельно, чтобы их можно было тестировать без GUI и
без реального Steam (тесты извлекают функции из `src\steam-shutdown.cmd` через
AST-парсер PowerShell).

### Разбор манифеста

- `ConvertFrom-AppManifestText` достаёт из текста `appmanifest_*.acf` поля
  `StateFlags` (десятичное число) и `name`.
- Если текст пустой или нет `StateFlags` — это ошибка (`Ok = $false`), а не
  «игры нет»: такие манифесты в снимке попадают в `Errors`.
- `Test-InstalledFlags` — бит `0x4` (игра установлена).
- `Test-ActiveFlags` — активные биты `0x100, 0x400, 0x800, 0x1000,
  0x10000..0x800000` (загрузка, обновление, распаковка, установка, проверка
  целостности и т.п.). Бит `0x4` сам по себе активностью не считается.
  Бит `0x200` (пауза) у **неустановленной** игры тоже считается незавершённой
  установкой.
- `Test-DeferredFlags` — установленная игра с битом `0x2` (требуется обновление),
  без активных битов: такое обновление Steam не качает, выключению оно не мешает.
- `Get-FinalVerdict` — итог по игре: не готово, если активность, если игра не
  установлена, если стоит бит `0x2` (пауза `0x200` даёт отдельную причину
  «обновление на паузе», иначе «обновление не завершено») или если в папке
  загрузки остались файлы. Пустая папка `downloading\<id>` доказательством
  завершения не считается сама по себе — проверяется и манифест, и содержимое.

### Снимок и наблюдение

- `Get-SteamInfo` берёт путь Steam из реестра (`HKCU\Software\Valve\Steam`,
  `HKLM\SOFTWARE\WOW6432Node\Valve\Steam`, `HKLM\SOFTWARE\Valve\Steam`), читает
  `steamapps\libraryfolders.vdf` и возвращает список всех библиотек
  (`<путь>\steamapps`), убирая дубли без учёта регистра.
  Если `libraryfolders.vdf` не читается — ошибка (fail-closed), путь к Steam —
  тоже ошибка запуска.
- `Get-SteamSnapshot` обходит все библиотеки:
  - недоступная библиотека → `Errors`;
  - не удалось прочитать список файлов/манифест/папку загрузки → `Errors`;
  - повреждённый манифест → `Errors`;
  - активная игра → `BusyApps` и добавляется в `$Watched` (id → имя);
  - каталог `downloading\<id>` с файлами → `Partials` и тоже добавляется в
    `$Watched` (даже если манифест неактивен);
  - установленная игра с отложенным обновлением → `Deferred` (не мешает).
- `Test-WatchedReady` — финальная проверка всех игр из `$Watched`:
  - манифест не найден → не готово («манифест не найден»);
  - ошибка чтения манифеста или недоступная библиотека → `Errors`;
  - иначе вердикт `Get-FinalVerdict` с проверкой непустой папки
    `downloading\<id>`.
  Готово только если нет ни `NotReady`, ни `Errors`.
- `Get-DirSize` / `Get-CachedDirSize` — размер папки загрузки для отображения;
  результат кэшируется по пути на 120 секунд (`$SizeCache`), чтобы не обходить
  рекурсивно одни и те же файлы каждые 30 секунд. Размеры в стиле Steam
  (`1 ГБ = 1 000 000 000` байт).

### Ожидание

`Invoke-WaitStep` — один шаг цикла ожидания, возвращает `Action` и сообщения:

| Action | Когда | Что делает состояние |
| --- | --- | --- |
| `NoSteam` | процесс `steam` не найден | — (ожидание останавливается) |
| `Hold` | ошибки снимка, ошибки/неготовность финальной проверки | сброс `QuietCount` |
| `Busy` | есть `BusyApps` или `Partials` | `SawActivity = true`, сброс `QuietCount` |
| `IdleWait` | активности не было ни разу и нет `-AllowIdle` | сброс `QuietCount` |
| `Quiet` | активность была (или `-AllowIdle`), тишина ещё не выдержана | `QuietCount++` |
| `Ready` | тишина выдержана и финальная проверка пройдена | — |

`QuietLimit = ceil(QuietMinutes * 60 / CheckSeconds)` (по умолчанию 10 проверок
по 30 с). Без увиденной активности и без `-AllowIdle` программа не переходит к
отсчёту тишины вообще.

### Отсчёт и отмена

- `New-CountdownState`, `Get-CountdownRemaining`, `Test-CountdownExpired`,
  `Stop-Countdown`, `Get-CountdownText` — независимый от системы таймер.
  Отмена ставит `Cancelled = $true`, после чего `Test-CountdownExpired` всегда
  `$false`: даже если событие таймера придёт позже, выключение не запустится.
- `Get-ShutdownArguments -Seconds 0 [-Force]` → `shutdown /s /t 0` (без `/f`),
  с `-Force` добавляется `/f`. `shutdown /a` в основной схеме не используется:
  до нуля своего отсчёта системная команда не вызывается вовсе.
- `Invoke-ShutdownNow` запускает `shutdown.exe` и возвращает `Ok`/`Code`/`Error`.
  В тестах и при `-Test` не вызывается.
- `Close-SteamForShutdown` запускает `steam.exe -shutdown`, ждёт до 25 с
  фактического исчезновения процесса `steam` (с проверкой отмены на каждом
  шаге). Не закрылся — выключение не запускается.

### Журнал ошибок

`Write-ErrorLog` пишет строки `[дата время] [Error] v1.1.0: текст` в
`%LOCALAPPDATA%\steam-shutdown\errors.log` (или в `$script:ErrorLogPath`, если
он задан). Пишутся только ошибки: недоступные/повреждённые данные Steam, ошибки
финальной проверки, проблема с закрытием Steam или `shutdown.exe`, ошибка
поиска Steam. При размере больше 256 КБ остаются последние 100 строк. Любая
ошибка записи журнала подавляется — журнал не должен ронять программу.

## GUI (WinForms)

- Без внешних библиотек: `System.Windows.Forms` + `System.Drawing`, кастомные
  контролы `UiButton` и `UiProgress` описаны в C#-строке `$script:UiCode` и
  компилируются через `Add-Type`.
- Окно без системной рамки, скруглённые углы (`Region` из `GraphicsPath`),
  `TopMost`, перетаскивание за шапку, крестик и Escape закрывают программу.
  Масштаб интерфейса считается от DPI (`Get-S`), процесс помечается
  DPI-aware через `SetProcessDPIAware`.
- Тема выбирается по `HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize\AppsUseLightTheme`
  (светлая/тёмная); палитра — в `Get-UiTheme`.
- Экраны (каждый раз пересобираются, таймеры при смене экрана останавливаются):
  - **меню** `Show-GuiMenu` — статус, 4 кнопки, строка версии; сюда же
    возвращаются «Остановить», «Отменить выключение» и «В меню»;
  - **ожидание** `Show-GuiWaitingScreen` + `Invoke-GuiWaitTick` — заголовок
    (в тесте «Тест: …»), статус, полоса (для тишины — заполнение по
    `QuietCount/QuietLimit`), лог в `TextBox`, кнопка «Остановить»;
  - **отсчёт** `Start-GuiCountdown` + `Invoke-GuiCountdownTick` — крупное
    `MM:SS`, полоса, кнопка «Отменить выключение» / «Остановить тест»,
    подсказка. В тесте на нуле — сообщение «Тест завершён: ПК не выключаю» и
    возврат в меню. В обычном режиме на нуле окно прячется, вызывается
    `Invoke-ShutdownNow`; при успехе форма закрывается, при ошибке окно
    возвращается с сообщением;
  - **проверка** `Show-GuiCheck` — текстовый отчёт (`Get-CheckReportLines`),
    кнопки «В меню» / «Выйти».
- Пока идёт закрытие Steam, GUI крутит `DoEvents` через колбэк `-Tick`, чтобы
  окно не «замерзало» и кнопка/закрытие окна могли прервать ожидание
  (`$script:GuiGate.Cancelled`).
- Закрытие формы (`FormClosing`) останавливает таймеры и ставит
  `GuiGate.Cancelled = $true`; после этого никакой отсчёт не завершится
  выключением.

### Консольный режим

`Start-ConsoleMode` + `Invoke-ConsoleCountdown` + `Get-CheckReportLines`.
В интерактивной консоли отсчёт можно отменить любой клавишей; при
перенаправленном вводе отмена клавишей недоступна (сказано в выводе), а
`Ctrl+C` просто завершает процесс до вызова `shutdown`. В конце интерактивного
запуска программа ждёт любую клавишу, при перенаправленном вводе не ждёт.

## Сборка exe

Нужны Windows PowerShell 5.1 и модуль `ps2exe` версии **1.0.18** (PSGallery).
В профиль его ставить не обязательно — можно скачать во временную папку:

```powershell
Save-Module -Name ps2exe -Path "$env:TEMP\psmodules" -Force
```

Сборка (из корня репозитория; exe кладётся в `dist\`, который игнорируется git):

```powershell
$mod = (Get-ChildItem "$env:TEMP\psmodules\ps2exe" -Directory | Sort-Object Name |
        Select-Object -Last 1).FullName
Import-Module (Join-Path $mod 'ps2exe.psd1') -Force

$src = (Resolve-Path 'src\steam-shutdown.cmd').Path
$text = [IO.File]::ReadAllText($src, [Text.Encoding]::UTF8)
$marker = '#:PSMAIN'
$ps = $text.Substring($text.LastIndexOf($marker) + $marker.Length)
$ps1 = Join-Path $env:TEMP 'steam-shutdown-build.ps1'
[IO.File]::WriteAllText($ps1, $ps, (New-Object Text.UTF8Encoding($true)))

Invoke-ps2exe -inputFile $ps1 -outputFile (Join-Path (Get-Location) 'dist\steam-shutdown.exe') `
    -noConsole -STA -x64 -version '1.1.0.0' `
    -title 'Steam Shutdown' `
    -description 'Выключает компьютер после завершения загрузок Steam' `
    -company 'pigibabay-tech' -product 'Steam Shutdown' `
    -copyright 'Copyright (c) 2026 pigibabay-tech'

Remove-Item $ps1
```

Почему так:

- `-noConsole` — окно консоли не появляется;
- `-STA` — обязательный поток STA для WinForms;
- `-x64` — 64-битный exe (Windows 10/11); при необходимости можно собрать без
  `-x64` (x86), но в релизе используется x64-сборка;
- версия ресурса задаётся `-version`; `$script:AppVersion` в исходнике должна с
  ней совпадать.

## Проверка целостности

SHA-256 файла `steam-shutdown.exe` версии 1.1.0 (сборка ps2exe 1.0.18):

```
ed8e5bd800be9d324f562380e64c04ac658bf75359e09b78367644f9f090278e
```

Проверить:

```powershell
Get-FileHash dist\steam-shutdown.exe -Algorithm SHA256
```

Хэш зависит от компилятора .NET и версии ps2exe: при пересборке на другой
машине значение может отличаться. В README и release notes указывается SHA-256
именно того exe, который приложен к релизу.

## Тесты

Pester 3.4 (встроенный в Windows PowerShell 5.1; в PowerShell 7 его нет):

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Set-Location 'D:\путь\к\steam-shutdown'; Invoke-Pester -Script '.\tests\SteamShutdown.Tests.ps1'"
```

Как устроены:

- тест читает `src\steam-shutdown.cmd`, отрезает часть после `#:PSMAIN`,
  парсит её AST-парсером PowerShell и выполняет определения функций
  (`Invoke-Expression` каждого `FunctionDefinitionAst`);
- временные библиотеки Steam (`appmanifest_*.acf`, `downloading\<id>`) создаются
  в `%TEMP%\opencode\steam-shutdown-tests` и удаляются после каждого теста;
- журнал ошибок в тестах перенаправляется в `$script:ErrorLogPath` внутри
  временной папки, чтобы не трогать `%LOCALAPPDATA%`.

Что покрыто (33 теста):

- разбор манифеста (`StateFlags`, имя, пустой/битый текст);
- флаги и вердикты (`Get-FinalVerdict`: установлено, активная загрузка,
  не установлено, пауза, незавершённое обновление, остатки в `downloading`);
- аргументы `shutdown` (с `/f` и без);
- обратный отсчёт, истечение, отмена, формат `MM:SS` (включая дробные секунды);
- снимок и финальная проверка на временных библиотеках (активная загрузка,
  недокачанные файлы, повреждённый манифест, недоступная библиотека,
  завершённая установка, пропавший манифест, остатки в `downloading`);
- переходы `Invoke-WaitStep` (без активности, тишина → `Ready`, незавершённое
  обновление → `Hold`, ошибка чтения → `Hold`);
- журнал ошибок (запись, недоступный путь, запись ошибки из `Invoke-WaitStep`).

Реальное выключение ПК тестами никогда не запускается: `Invoke-ShutdownNow` в
них не вызывается, GUI-режимы проверяются с `-Test` / `-Once` или короткими
таймаутами во временной копии.

## Живые проверки

- `.cmd`: `src\steam-shutdown.cmd -Once` — консольный отчёт, код возврата 0,
  временный `.ps1` в `%TEMP%` удаляется.
- GUI (PowerShell-часть и собранный exe): экраны меню, проверки, ожидания и
  отсчёта проверены запуском `-Once`, `-Test`, обычного запуска и кликами по
  кнопкам (переключение экранов, возврат в меню после «Остановить»);
  содержимое окна снималось через `PrintWindow` (обычный скриншот экрана
  зависит от того, что в этот момент открыто у пользователя).
- Тестовый отсчёт в GUI проверялся на временной копии с короткими
  `QuietMinutes`/`CheckSeconds`, без вызова выключения.

## Известные ограничения

- Exe не подписан сертификатом — SmartScreen может предупреждать при первом
  запуске.
- Настройки (минуты тишины, интервал, задержка) меняются только в исходнике;
  своего экрана настроек в 1.1.0 нет.
- Журнал пишет только ошибки; подробного лога каждого цикла проверки нет.
- GUI рассчитан на Windows 10/11 с одной темой из параметров Windows; смена
  темы на лету не отслеживается (применяется при запуске).
