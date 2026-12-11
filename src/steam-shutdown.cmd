@echo off
title Steam: shutdown when download finished
setlocal
rem ============================================================
rem  steam-shutdown.cmd  -  single-file version.
rem  Everything below the "#:PSMAIN" line is PowerShell code.
rem  This header unpacks that part to a temp .ps1 and runs it.
rem ============================================================
set "TMPPS=%TEMP%\steam-shutdown-%RANDOM%.ps1"
powershell -NoProfile -Command "$p='%~f0'; $m='#:PSMAIN'; $t=[IO.File]::ReadAllText($p); $i=$t.LastIndexOf($m); if($i -lt 0){ exit 2 }; [IO.File]::WriteAllText($env:TMPPS, $t.Substring($i+$m.Length), (New-Object Text.UTF8Encoding($true)))"
if errorlevel 1 ( echo Could not unpack the PowerShell part. & pause & exit /b 1 )
powershell -NoProfile -ExecutionPolicy Bypass -File "%TMPPS%" %*
set "RC=%ERRORLEVEL%"
del "%TMPPS%" >nul 2>&1
exit /b %RC%
#:PSMAIN
<#
    Выключает компьютер, когда Steam закончит скачивание И установку игр.
    Проверяет все библиотеки Steam (например, C: и D:) — где бы ни качалась игра.

    Запуск:  двойной клик по steam-shutdown.cmd

    Полезные варианты (в консоли):
      steam-shutdown.cmd -Once            — один проход: показать, что видит скрипт, и выйти
      steam-shutdown.cmd -Test            — ждать до конца, но ПК не выключать
    Отмена уже запланированного выключения:  shutdown /a
#>
param(
    [switch]$Test,  # ждать до конца, но ПК не выключать
    [switch]$Once   # только один проход проверки, потом выйти
)

$ErrorActionPreference = 'Continue'

# ---------------------- защита от случайного выключения ----------------------
# Если выключение уже запланировано, то закрытие окна (крестик) или Ctrl+C
# отменяют его через "shutdown /a", вместо того чтобы молча оставить таймер.
try {
    if (-not ('SteamShutdownGuard' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;

public static class SteamShutdownGuard
{
    private delegate bool HandlerRoutine(uint ctrlType);
    private static HandlerRoutine _handler;
    private static volatile bool _pending;

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetConsoleCtrlHandler(HandlerRoutine handler, bool add);

    public static bool Pending
    {
        get { return _pending; }
        set { _pending = value; }
    }

    public static void Install()
    {
        _handler = new HandlerRoutine(OnControl);
        SetConsoleCtrlHandler(_handler, true);
    }

    private static bool OnControl(uint ctrlType)
    {
        // 0 = Ctrl+C, 1 = Ctrl+Break, 2 = закрытие окна, 5 = выход, 6 = выключение
        if (!_pending) return false;
        _pending = false;
        try
        {
            var psi = new ProcessStartInfo("shutdown.exe", "/a");
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.RedirectStandardOutput = true;
            psi.RedirectStandardError = true;
            using (var p = Process.Start(psi)) { p.WaitForExit(3000); }
        }
        catch { }
        Environment.Exit(0);
        return true;
    }
}
'@
    }
    [SteamShutdownGuard]::Install()
} catch { }


# ---------------------- настройки ----------------------
$quietMinutes  = 5      # минут "тишины", после которых считаем, что всё готово
$checkSeconds  = 30     # как часто проверять состояние
$shutdownDelay = 120    # за сколько секунд до выключения (успеете отменить)
$closeSteam    = $true  # аккуратно закрыть Steam перед выключением

# ---------------------- вспомогательное ----------------------
function Get-DirSize {
    param([string]$Path)
    $sum = (Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue |
            Measure-Object -Property Length -Sum).Sum
    if ($sum) { return [double]$sum } else { return 0 }
}

function Format-Size {
    param([double]$Bytes)
    # как в Steam: ГБ = 1 000 000 000 байт (а не 1 073 741 824)
    if ($Bytes -ge 1e9) { return ('{0:N1} ГБ' -f ($Bytes / 1e9)) }
    if ($Bytes -ge 1e6) { return ('{0:N0} МБ' -f ($Bytes / 1e6)) }
    return ('{0:N0} КБ' -f ($Bytes / 1e3))
}

# ---------------------- поиск Steam ----------------------
function Get-SteamInfo {
    $steamPath = $null
    $keys = @(
        'HKCU:\Software\Valve\Steam',
        'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam',
        'HKLM:\SOFTWARE\Valve\Steam'
    )
    foreach ($k in $keys) {
        try {
            $p = Get-ItemProperty -Path $k -ErrorAction Stop
            if ($p.PSObject.Properties.Name -contains 'SteamPath' -and $p.SteamPath)      { $steamPath = $p.SteamPath;   break }
            if ($p.PSObject.Properties.Name -contains 'InstallPath' -and $p.InstallPath)  { $steamPath = $p.InstallPath; break }
        } catch { }
    }
    if (-not $steamPath) { throw 'Не удалось найти Steam в реестре Windows.' }

    $steamPath = ($steamPath -replace '/', '\').TrimEnd('\')

    $libs = New-Object System.Collections.Generic.List[string]
    [void]$libs.Add((Join-Path $steamPath 'steamapps'))

    # все дополнительные библиотеки Steam (libraryfolders.vdf)
    $vdf = Join-Path $steamPath 'steamapps\libraryfolders.vdf'
    if (Test-Path -LiteralPath $vdf) {
        foreach ($line in Get-Content -LiteralPath $vdf -ErrorAction SilentlyContinue) {
            if ($line -match '"path"\s+"([^"]+)"') {
                $lp = $Matches[1] -replace '\\\\', '\' -replace '/', '\'
                [void]$libs.Add((Join-Path $lp 'steamapps'))
            }
        }
    }

    # убираем дубли без учёта регистра (c:\games\steam и C:\games\steam — одно и то же)
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $existing = @()
    foreach ($l in $libs) {
        if ((Test-Path -LiteralPath $l) -and $seen.Add($l)) { $existing += $l }
    }

    return [pscustomobject]@{
        Exe       = (Join-Path $steamPath 'steam.exe')
        Libraries = $existing
    }
}

Write-Host '=== Выключение ПК после загрузки Steam ===' -ForegroundColor Cyan

$info = Get-SteamInfo
Write-Host ("Steam:       {0}" -f $info.Exe)
Write-Host  'Библиотеки:'
foreach ($lib in $info.Libraries) { Write-Host ("  {0}" -f $lib) }
if ($Test) { Write-Host 'Режим -Test: ПК выключаться НЕ будет.' -ForegroundColor Yellow }
if ($Once) { Write-Host 'Режим -Once: один проход проверки.' -ForegroundColor Yellow }

Write-Host 'Подсказка: размер в скобках — это объём папки загрузки Steam, а не «осталось».' -ForegroundColor DarkGray
Write-Host ''

# Биты StateFlags, которые означают "Steam прямо сейчас что-то делает"
# (скачивает, распаковывает, ставит, проверяет целостность и т.д.).
# Бит 4 = "полностью установлено", его сюда НЕ включаем.
# Бит 512 (UpdatePaused) сам по себе тоже НЕ считается работой: Steam ставит его
# играм с отложенным обновлением (у них одновременно стоят биты 4 и 2,
# например StateFlags = 518). Такие игры ничего не качают и мешать не должны.
$activeMask = 0x00000100 + 0x00000400 + 0x00000800 + 0x00001000 + `
              0x00010000 + 0x00020000 + 0x00040000 + 0x00080000 + `
              0x00100000 + 0x00200000 + 0x00400000 + 0x00800000

# Показать игры с отложенными обновлениями — их скрипт намеренно игнорирует
$deferred = @()
foreach ($lib in $info.Libraries) {
    foreach ($m in @(Get-ChildItem -LiteralPath $lib -Filter 'appmanifest_*.acf' -File -ErrorAction SilentlyContinue)) {
        $text = Get-Content -LiteralPath $m.FullName -Raw -ErrorAction SilentlyContinue
        if (-not $text) { continue }
        if ($text -notmatch '"StateFlags"\s+"(\d+)"') { continue }
        $flags = [int64]$Matches[1]
        if (($flags -band 4) -and ($flags -band 2)) {
            $nm = $m.BaseName -replace '^appmanifest_', ''
            if ($text -match '"name"\s+"([^"]*)"') { $nm = $Matches[1] }
            $deferred += $nm
        }
    }
}
if ($deferred.Count -gt 0) {
    Write-Host ''
    Write-Host 'Отложенные обновления (не качаются, выключению не мешают):' -ForegroundColor DarkGray
    Write-Host ('  ' + (($deferred | Select-Object -Unique) -join ', ')) -ForegroundColor DarkGray
}

$quietLimit = [int][math]::Ceiling(($quietMinutes * 60) / $checkSeconds)
$quietCount = 0
$watched    = @{}   # appid -> имя игры, которую качали/ставили

while ($true) {
    $now = (Get-Date).ToString('HH:mm:ss')

    if (-not (Get-Process -Name steam -ErrorAction SilentlyContinue)) {
        Write-Host "[$now] Steam не запущен. Ничего не выключаю, выхожу." -ForegroundColor Yellow
        break
    }

    # --- 1. флаги состояния в манифестах appmanifest_*.acf ---
    $busyApps = @()
    foreach ($lib in $info.Libraries) {
        $manifests = @(Get-ChildItem -LiteralPath $lib -Filter 'appmanifest_*.acf' -File -ErrorAction SilentlyContinue)
        foreach ($m in $manifests) {
            $text = Get-Content -LiteralPath $m.FullName -Raw -ErrorAction SilentlyContinue
            if (-not $text) { continue }
            if ($text -notmatch '"StateFlags"\s+"(\d+)"') { continue }

            $flags = [int64]$Matches[1]

            # "идёт работа" = активные биты, либо пауза у ещё НЕ установленной игры
            $isBusy = ($flags -band $activeMask) -ne 0
            if (-not $isBusy -and ($flags -band 0x200) -and -not ($flags -band 4)) { $isBusy = $true }
            if (-not $isBusy) { continue }

            $appId = $m.BaseName -replace '^appmanifest_', ''
            $name  = ''
            if ($text -match '"name"\s+"([^"]*)"') { $name = $Matches[1] }

            $sizeText = ''
            foreach ($l2 in $info.Libraries) {
                $appDir = Join-Path (Join-Path $l2 'downloading') $appId
                if (Test-Path -LiteralPath $appDir) {
                    $sz = Get-DirSize $appDir
                    if ($sz -gt 0) { $sizeText = ' — в папке загрузки ' + (Format-Size $sz) }
                    break
                }
            }

            $busyApps += [pscustomobject]@{ Id = $appId; Name = $name; Size = $sizeText }
            if (-not $watched.ContainsKey($appId)) { $watched[$appId] = $name }
        }
    }

    # --- 2. недокачанные данные в steamapps\downloading (страховка) ---
    # Пустые папки от старых загрузок игнорируем: учитываем только игры,
    # которые реально качались при нас, и только если внутри что-то есть.
    $partial = $false
    foreach ($lib in $info.Libraries) {
        $dl = Join-Path $lib 'downloading'
        if (-not (Test-Path -LiteralPath $dl)) { continue }
        $dirs = @(Get-ChildItem -LiteralPath $dl -Directory -Force -ErrorAction SilentlyContinue |
                  Where-Object { $_.Name -match '^\d+$' })
        foreach ($d in $dirs) {
            if (-not $watched.ContainsKey($d.Name)) { continue }
            if (Get-ChildItem -LiteralPath $d.FullName -Force -ErrorAction SilentlyContinue | Select-Object -First 1) {
                $partial = $true
                break
            }
        }
        if ($partial) { break }
    }

    if ($partial -or $busyApps.Count -gt 0) {
        $quietCount = 0
        $desc = ($busyApps | ForEach-Object {
            $n = if ($_.Name) { $_.Name } else { 'app ' + $_.Id }
            '{0} [{1}]{2}' -f $n, $_.Id, $_.Size
        }) -join '; '
        if (-not $desc) { $desc = 'установка файлов' }
        Write-Host "[$now] Steam работает: $desc"
    }
    else {
        $quietCount++
        $leftMin = [math]::Max(0, $quietLimit - $quietCount) * $checkSeconds / 60
        Write-Host ("[{0}] Активных загрузок нет ({1}/{2}). До решения ~{3:N0} мин." -f $now, $quietCount, $quietLimit, $leftMin)

        if ($quietCount -ge $quietLimit) {
            # страховка: всё, что качалось при нас, должно быть реально установлено
            $notReady = @()
            foreach ($id in $watched.Keys) {
                $flags = $null
                $mf = Get-ChildItem -Path $info.Libraries -Filter "appmanifest_$id.acf" -File -ErrorAction SilentlyContinue |
                      Select-Object -First 1
                if (-not $mf) { continue }   # манифеста нет — игру убрали, не наше дело
                $t = Get-Content -LiteralPath $mf.FullName -Raw -ErrorAction SilentlyContinue
                if ($t -match '"StateFlags"\s+"(\d+)"') { $flags = [int64]$Matches[1] }

                # "установлено" = бит 4 есть; "ничего не висит" = бита 2 нет
                $installed = ($null -ne $flags) -and (($flags -band 4) -ne 0)
                $upToDate  = ($null -ne $flags) -and (($flags -band 2) -eq 0)

                # запасной вариант: бит 2 мог остаться, но данные из downloading уже разложены
                $dlEmpty = $true
                foreach ($lib in $info.Libraries) {
                    $d = Join-Path (Join-Path $lib 'downloading') $id
                    if ((Test-Path -LiteralPath $d) -and
                        (Get-ChildItem -LiteralPath $d -Force -ErrorAction SilentlyContinue | Select-Object -First 1)) {
                        $dlEmpty = $false
                    }
                }

                if (-not ($installed -and ($upToDate -or $dlEmpty))) { $notReady += $id }
            }

            if ($notReady.Count -gt 0) {
                Write-Host "[$now] Внимание: загрузка, похоже, прервалась (не установлено: $($notReady -join ', ')). Жду дальше, ПК не выключаю." -ForegroundColor Yellow
                $quietCount = 0
            }
            elseif ($Test) {
                Write-Host "[$now] Всё готово. Режим -Test: ПК не выключаю." -ForegroundColor Green
                break
            }
            else {
                Write-Host ''
                Write-Host "[$now] Всё скачано и установлено." -ForegroundColor Green

                if ($closeSteam -and (Test-Path -LiteralPath $info.Exe)) {
                    Write-Host 'Закрываю Steam...' -ForegroundColor DarkGray
                    try {
                        Start-Process -FilePath $info.Exe -ArgumentList '-shutdown' -WindowStyle Hidden
                        Start-Sleep -Seconds 25
                    } catch { }
                }

                & shutdown.exe /s /t $shutdownDelay /c "Steam: downloads finished. Cancel: shutdown /a"
                if ($LASTEXITCODE -ne 0) {
                    Write-Host ("Не удалось запланировать выключение (код {0}). ПК не выключится." -f $LASTEXITCODE) -ForegroundColor Red
                    break
                }

                # с этого момента таймер стоит в Windows: закрытие окна или Ctrl+C его отменят
                try { [SteamShutdownGuard]::Pending = $true } catch { }

                Write-Host ("ПК выключится через {0} сек. Передумали? Выполните:  shutdown /a" -f $shutdownDelay) -ForegroundColor Green
                Write-Host 'Или просто закройте это окно (крестик) — выключение отменится.' -ForegroundColor DarkGray
                break
            }
        }
    }

    if ($Once) {
        Write-Host 'Один проход (-Once) — проверка завершена, ПК не выключаю.' -ForegroundColor Yellow
        break
    }

    Start-Sleep -Seconds $checkSeconds
}

Write-Host ''
Write-Host 'Скрипт завершён.' -ForegroundColor Cyan

# не закрываем окно сразу — даём прочитать, что произошло
if (-not [Console]::IsInputRedirected) {
    Write-Host 'Нажмите любую клавишу, чтобы закрыть окно...' -ForegroundColor DarkGray
    try { [void][Console]::ReadKey($true) } catch { }
}
