# Сборка exe

`steam-shutdown.exe` собирается из `src/steam-shutdown.cmd` модулем
[ps2exe](https://www.powershellgallery.com/packages/ps2exe) — он упаковывает
PowerShell-часть скрипта в консольное приложение Windows.

## Почему так

`src/steam-shutdown.cmd` — один самодостаточный файл из двух частей:

```
@echo off ...        batch-заголовок: вырезает PowerShell-часть во временный .ps1 и запускает
#:PSMAIN             маркер конца заголовка
<# ... #> param(...) PowerShell-часть: вся логика
```

Поэтому для сборки exe нужно взять текст после маркера `#:PSMAIN` и отдать его ps2exe.

## Шаги

Установить модуль (один раз):

```powershell
Install-Module ps2exe -Scope CurrentUser
Import-Module ps2exe
```

Вырезать PowerShell-часть и собрать exe:

```powershell
$cmd  = 'src\steam-shutdown.cmd'
$temp = Join-Path $env:TEMP 'steam-shutdown-build.ps1'
$text = [IO.File]::ReadAllText($cmd)
[IO.File]::WriteAllText($temp, $text.Substring($text.LastIndexOf('#:PSMAIN') + 8), (New-Object Text.UTF8Encoding($true)))

Invoke-PS2EXE -InputFile $temp -OutputFile 'dist\steam-shutdown.exe' `
    -Title 'Steam Shutdown' -Product 'Steam Shutdown' -Version '1.0.0.0'

Remove-Item $temp
```

После сборки проверить, что программа запускается и видит Steam:

```powershell
.\dist\steam-shutdown.exe -Once
```

## Про версию

`-Version` в `Invoke-PS2EXE` — это версия файла в свойствах exe, её стоит поднимать
вместе с тегом релиза (`1.0.0.0` → `1.0.1.0`).

## Где лежит собранное

`dist/` исключён в `.gitignore`, поэтому exe не попадает в историю git.
Готовая сборка прикрепляется к GitHub Release, а не коммитится.
