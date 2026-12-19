@echo off
title Steam: shutdown when download finished
setlocal
rem ============================================================
rem  steam-shutdown.cmd  -  source file (console mode).
rem  Everything below the "#:PSMAIN" line is PowerShell code.
rem  This header unpacks that part to a temp .ps1 and runs it in
rem  console mode. The public windowed exe is built from the same
rem  PowerShell part with ps2exe (see DEVELOPMENT.md).
rem ============================================================
set "SS_SELF=%~f0"
rem Уникальная временная папка: одновременные запуски .cmd не конфликтуют
rem (mkdir атомарен; при совпадении имени берём следующую пару %RANDOM%).
:ss_mktemp
set "SS_TMPDIR=%TEMP%\steam-shutdown-%RANDOM%-%RANDOM%"
mkdir "%SS_TMPDIR%" >nul 2>&1
if errorlevel 1 goto ss_mktemp
set "SS_TMPPS=%SS_TMPDIR%\steam-shutdown.ps1"
rem Путь передаём через переменную окружения: так он не ломается от
rem кавычек/апострофов. -Console не передаём аргументом (иначе явный
rem -Console от пользователя дал бы дубль параметра) — ставим маркер.
powershell -NoProfile -Command "$p=$env:SS_SELF; $m='#:PSMAIN'; $t=[IO.File]::ReadAllText($p,[Text.Encoding]::UTF8); $i=$t.LastIndexOf($m); if($i -lt 0){ exit 2 }; [IO.File]::WriteAllText($env:SS_TMPPS, $t.Substring($i+$m.Length), (New-Object Text.UTF8Encoding($true)))"
if errorlevel 1 ( echo Could not unpack the PowerShell part. & rd /s /q "%SS_TMPDIR%" >nul 2>&1 & pause & exit /b 1 )
set "STEAM_SHUTDOWN_FORCE_CONSOLE=1"
powershell -NoProfile -ExecutionPolicy Bypass -File "%SS_TMPPS%" %*
set "RC=%ERRORLEVEL%"
del "%SS_TMPPS%" >nul 2>&1
rd /s /q "%SS_TMPDIR%" >nul 2>&1
exit /b %RC%
#:PSMAIN
<#
    Выключает компьютер, когда Steam закончит скачивание И установку игр.
    Проверяет все библиотеки Steam (например, C: и D:) — где бы ни качалась игра.

    Обычный запуск exe — окно программы с меню:
      - ждать загрузку и выключить ПК;
      - тест: ждать до конца, но ПК не выключать;
      - проверка сейчас (один проход);
      - выйти.

    Этот .cmd — консольный режим для отладки и скриптов.

    Параметры:
      -Test       ждать до конца, но ПК не выключать
      -Once       один проход: показать, что видит программа, и выйти
      -Force      принудительно закрыть программы при выключении (shutdown /f)
      -AllowIdle  разрешить выключение, даже если загрузок при программе не было
      -Console    консольный режим (для .cmd и запуска скрипта; у exe его нет)
#>
param(
    [switch]$Test,
    [switch]$Once,
    [switch]$Force,
    [switch]$AllowIdle,
    [switch]$Console
)

$ErrorActionPreference = 'Continue'
$script:AppVersion    = '1.1.0'
$script:QuietMinutes  = 5
$script:CheckSeconds  = 30
$script:ShutdownDelay = 120
$script:CloseSteam    = $true
$script:ErrorLogPath  = $null   # можно переопределить путь журнала ошибок (используется в тестах)
# Точки подмены для тестов (в обычной работе — $null/$false):
$script:StartProcessHook  = $null   # { param($FilePath,$ArgumentList,$WindowStyle) -> объект с ExitCode }
$script:SteamProcessHook  = $null   # { } -> $true/$false (запущен ли процесс steam)
$script:SteamInfoHook     = $null   # { } -> объект Info (Path/Exe/Libraries)
$script:SkipExitKeyWait   = $false  # true — не ждать клавишу в консольном режиме
$script:OptTest       = [bool]$Test
$script:OptOnce       = [bool]$Once
$script:OptForce      = [bool]$Force
$script:OptAllowIdle  = [bool]$AllowIdle
# .cmd выставляет маркер окружения вместо аргумента -Console (чтобы явный
# -Console от пользователя не давал дубль параметра)
$script:OptConsole    = ([bool]$Console) -or ($env:STEAM_SHUTDOWN_FORCE_CONSOLE -eq '1')
# ---------------------- ядро: разбор состояний ----------------------
function ConvertFrom-AppManifestText {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) {
        return [pscustomobject]@{ Ok = $false; Error = 'пустой манифест'; Name = ''; Flags = $null }
    }
    if ($Text -notmatch '"StateFlags"\s+"(\d+)"') {
        return [pscustomobject]@{ Ok = $false; Error = 'нет поля StateFlags'; Name = ''; Flags = $null }
    }
    $flags = [int64]0
    try { $flags = [int64]$Matches[1] }
    catch {
        return [pscustomobject]@{ Ok = $false; Error = 'некорректное значение StateFlags'; Name = ''; Flags = $null }
    }
    $name = ''
    if ($Text -match '"name"\s+"([^"]*)"') { $name = $Matches[1] }
    return [pscustomobject]@{ Ok = $true; Error = $null; Name = $name; Flags = $flags }
}

function Test-InstalledFlags {
    param([int64]$Flags)
    return (($Flags -band 4) -ne 0)
}

function Test-ActiveFlags {
    param([int64]$Flags)
    # Активные биты: скачивание, распаковка, установка, проверка целостности,
    # перенастройка, добавление файлов и т.п. Сюда входят 0x2000 (Reconfiguring),
    # 0x4000 (Validating), 0x8000 (AddingFiles). Бит 4 ("полностью установлено")
    # сюда не входит.
    $activeMask = 0x00000100 + 0x00000400 + 0x00000800 + 0x00001000 + `
                  0x00002000 + 0x00004000 + 0x00008000 + `
                  0x00010000 + 0x00020000 + 0x00040000 + 0x00080000 + `
                  0x00100000 + 0x00200000 + 0x00400000 + 0x00800000
    if (($Flags -band $activeMask) -ne 0) { return $true }
    # Пауза у ещё не установленной игры — это незавершённая установка.
    if (($Flags -band 0x200) -ne 0 -and -not (Test-InstalledFlags $Flags)) { return $true }
    return $false
}

function Test-DeferredFlags {
    param([int64]$Flags)
    # Игра установлена, но у неё висит отложенное обновление (bit 2).
    return ((Test-InstalledFlags $Flags) -and (($Flags -band 2) -ne 0))
}

function Get-FinalVerdict {
    param([int64]$Flags, [bool]$HasDownloadingData)
    if (Test-ActiveFlags $Flags) {
        return [pscustomobject]@{ Ready = $false; Reason = 'идёт загрузка или установка' }
    }
    if (-not (Test-InstalledFlags $Flags)) {
        return [pscustomobject]@{ Ready = $false; Reason = 'игра не установлена (загрузка прервана)' }
    }
    # Файлы отсутствуют или повреждены — установка не завершена, не готово.
    if (($Flags -band (0x20 + 0x80)) -ne 0) {
        return [pscustomobject]@{ Ready = $false; Reason = 'файлы игры отсутствуют или повреждены' }
    }
    # Пауза проверяется независимо от бита 2: установленная игра с паузой
    # (например, StateFlags 516 = 0x204) — всё равно не готова.
    if (($Flags -band 0x200) -ne 0) {
        return [pscustomobject]@{ Ready = $false; Reason = 'обновление на паузе' }
    }
    if (($Flags -band 2) -ne 0) {
        return [pscustomobject]@{ Ready = $false; Reason = 'обновление не завершено' }
    }
    if ($HasDownloadingData) {
        return [pscustomobject]@{ Ready = $false; Reason = 'остались файлы в папке загрузки' }
    }
    return [pscustomobject]@{ Ready = $true; Reason = 'установлено и актуально' }
}

function Get-ShutdownArguments {
    param([int]$Seconds = 0, [switch]$Force)
    $list = @('/s', '/t', [string]$Seconds)
    if ($Force) { $list += '/f' }
    return $list
}

# ---------------------- ядро: обратный отсчёт ----------------------
function New-CountdownState {
    param([int]$Seconds, [DateTime]$NowUtc = [DateTime]::UtcNow)
    return [pscustomobject]@{
        TotalSeconds = $Seconds
        DeadlineUtc  = $NowUtc.AddSeconds($Seconds)
        Cancelled    = $false
    }
}

function Get-CountdownRemaining {
    param([pscustomobject]$Countdown, [DateTime]$NowUtc = [DateTime]::UtcNow)
    if ($Countdown.Cancelled) { return 0 }
    $left = ($Countdown.DeadlineUtc - $NowUtc).TotalSeconds
    if ($left -le 0) { return 0 }
    return $left
}

function Test-CountdownExpired {
    param([pscustomobject]$Countdown, [DateTime]$NowUtc = [DateTime]::UtcNow)
    if ($Countdown.Cancelled) { return $false }
    return (($Countdown.DeadlineUtc - $NowUtc).TotalSeconds -le 0)
}

function Stop-Countdown {
    param([pscustomobject]$Countdown)
    $Countdown.Cancelled = $true
}

# Финальная проверка перед системной командой выключения: отменённый отсчёт,
# отменённый гейт ожидания, закрытое окно или отсутствие состояния — стоп.
function Test-ShutdownBlocked {
    param(
        [pscustomobject]$Countdown,
        [pscustomobject]$Gate,
        [bool]$FormDisposed = $false
    )
    if ($FormDisposed) { return $true }
    if (-not $Countdown) { return $true }
    if ($Countdown.Cancelled) { return $true }
    if ($Gate -and $Gate.Cancelled) { return $true }
    return $false
}

function Get-CountdownText {
    param([double]$Seconds)
    $sec = [int][math]::Ceiling([math]::Max(0.0, $Seconds))
    $m = [int][math]::Floor($sec / 60)
    $s = $sec % 60
    return ('{0:00}:{1:00}' -f $m, $s)
}
# ---------------------- вспомогательное ----------------------
function Get-DirSize {
    param([string]$Path)
    try {
        $sum = (Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue |
                Measure-Object -Property Length -Sum).Sum
        if ($sum) { return [double]$sum }
    } catch { }
    return 0
}

function Get-CachedDirSize {
    param(
        [string]$Path,
        [hashtable]$Cache,
        [int]$MaxAgeSeconds = 120,
        [DateTime]$Now = (Get-Date)
    )
    if ($Cache.ContainsKey($Path)) {
        $entry = $Cache[$Path]
        if ((($Now - $entry.Time).TotalSeconds -lt $MaxAgeSeconds)) { return [double]$entry.Size }
    }
    $size = Get-DirSize -Path $Path
    $Cache[$Path] = [pscustomobject]@{ Size = $size; Time = $Now }
    return [double]$size
}

function Format-Size {
    param([double]$Bytes)
    # как в Steam: ГБ = 1 000 000 000 байт (а не 1 073 741 824)
    if ($Bytes -ge 1e9) { return ('{0:N1} ГБ' -f ($Bytes / 1e9)) }
    if ($Bytes -ge 1e6) { return ('{0:N0} МБ' -f ($Bytes / 1e6)) }
    return ('{0:N0} КБ' -f ($Bytes / 1e3))
}

# ---------------------- журнал ошибок ----------------------
# Пишем только ошибки: иначе пришлось бы вести подробный лог на каждый цикл.
# Файл лежит в %LOCALAPPDATA%\steam-shutdown\errors.log и ограничен по размеру.
function Get-ErrorLogPath {
    if ($script:ErrorLogPath) { return $script:ErrorLogPath }
    try {
        $dir = Join-Path $env:LOCALAPPDATA 'steam-shutdown'
        if (-not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop | Out-Null
        }
        return (Join-Path $dir 'errors.log')
    } catch {
        return $null
    }
}

function Write-ErrorLog {
    param([string]$Text, [string]$Level = 'Error')
    if ([string]::IsNullOrWhiteSpace($Text)) { return }
    try {
        $path = Get-ErrorLogPath
        if (-not $path) { return }
        $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        $line = ('[{0}] [{1}] v{2}: {3}' -f $stamp, $Level, $script:AppVersion, $Text)
        Add-Content -LiteralPath $path -Value $line -Encoding UTF8 -ErrorAction Stop
        $item = Get-Item -LiteralPath $path -ErrorAction SilentlyContinue
        if ($item -and $item.Length -gt 262144) {
            $tail = @(Get-Content -LiteralPath $path -Encoding UTF8 -ErrorAction SilentlyContinue | Select-Object -Last 100)
            [IO.File]::WriteAllLines($path, [string[]]$tail, (New-Object Text.UTF8Encoding($false)))
        }
    } catch { }
}

# ---------------------- поиск Steam ----------------------
# Собирает объект Info по уже найденному пути Steam (вынесено для тестов).
function Resolve-SteamLibraries {
    param([string]$SteamPath)
    $steamPath = ($SteamPath -replace '/', '\').TrimEnd('\')
    $libs = New-Object System.Collections.Generic.List[string]
    [void]$libs.Add((Join-Path $steamPath 'steamapps'))

    # все дополнительные библиотеки Steam (libraryfolders.vdf)
    $vdf = Join-Path $steamPath 'steamapps\libraryfolders.vdf'
    if (Test-Path -LiteralPath $vdf) {
        try { $vdfLines = @(Get-Content -LiteralPath $vdf -Encoding UTF8 -ErrorAction Stop) }
        catch { throw ('Не удалось прочитать libraryfolders.vdf: ' + $_.Exception.Message) }
        foreach ($line in $vdfLines) {
            if ($line -match '"path"\s+"([^"]+)"') {
                $lp = $Matches[1] -replace '\\\\', '\' -replace '/', '\'
                [void]$libs.Add((Join-Path $lp 'steamapps'))
            }
        }
    }

    # убираем дубли без учёта регистра; недоступные библиотеки не теряем —
    # сканирование увидит их и остановит выключение (fail-closed)
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $all = @()
    foreach ($l in $libs) {
        if ($seen.Add($l)) { $all += $l }
    }
    return [pscustomobject]@{
        Path      = $steamPath
        Exe       = (Join-Path $steamPath 'steam.exe')
        Libraries = $all
    }
}

function Get-SteamInfo {
    if ($script:SteamInfoHook) { return (& $script:SteamInfoHook) }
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
    return (Resolve-SteamLibraries -SteamPath $steamPath)
}

# ---------------------- снимок состояния ----------------------
function Test-SteamProcessRunning {
    if ($script:SteamProcessHook) { return [bool](& $script:SteamProcessHook) }
    try { return [bool](Get-Process -Name steam -ErrorAction SilentlyContinue) } catch { return $false }
}

function Get-SteamSnapshot {
    param(
        [pscustomobject]$Info,
        [hashtable]$Watched,
        [hashtable]$SizeCache,
        [int]$SizeCacheSeconds = 120,
        [switch]$SkipProcessCheck,
        [switch]$SkipSizes
    )
    $errors   = New-Object System.Collections.ArrayList
    $busyApps = New-Object System.Collections.ArrayList
    $deferred = New-Object System.Collections.ArrayList
    $partials = New-Object System.Collections.ArrayList
    $now = Get-Date

    $running = $true
    if (-not $SkipProcessCheck) {
        $running = Test-SteamProcessRunning
    }

    foreach ($lib in @($Info.Libraries)) {
        if (-not (Test-Path -LiteralPath $lib)) {
            [void]$errors.Add(('Библиотека недоступна: {0}' -f $lib))
            continue
        }
        $manifests = @()
        try { $manifests = @(Get-ChildItem -LiteralPath $lib -Filter 'appmanifest_*.acf' -File -ErrorAction Stop) }
        catch {
            [void]$errors.Add(('Не удалось прочитать список игр в {0}: {1}' -f $lib, $_.Exception.Message))
            continue
        }

        foreach ($m in $manifests) {
            $text = $null
            try { $text = Get-Content -LiteralPath $m.FullName -Raw -Encoding UTF8 -ErrorAction Stop }
            catch {
                [void]$errors.Add(('Не удалось прочитать {0}: {1}' -f $m.Name, $_.Exception.Message))
                continue
            }
            try { $parsed = ConvertFrom-AppManifestText -Text $text }
            catch {
                [void]$errors.Add(('Не удалось разобрать {0}: {1}' -f $m.Name, $_.Exception.Message))
                continue
            }
            if (-not $parsed.Ok) {
                [void]$errors.Add(('Повреждён {0}: {1}' -f $m.Name, $parsed.Error))
                continue
            }
            $flags = [int64]$parsed.Flags
            $appId = $m.BaseName -replace '^appmanifest_', ''
            $name  = $parsed.Name

            if (Test-ActiveFlags $flags) {
                if (-not $Watched.ContainsKey($appId)) { $Watched[$appId] = $name }
                elseif (-not $Watched[$appId] -and $name) { $Watched[$appId] = $name }
                $sizeText = ''
                if (-not $SkipSizes) {
                    foreach ($l2 in @($Info.Libraries)) {
                        $appDir = Join-Path (Join-Path $l2 'downloading') $appId
                        if (Test-Path -LiteralPath $appDir) {
                            $sz = Get-CachedDirSize -Path $appDir -Cache $SizeCache -MaxAgeSeconds $SizeCacheSeconds -Now $now
                            if ($sz -gt 0) { $sizeText = ' — в папке загрузки ' + (Format-Size $sz) }
                            break
                        }
                    }
                }
                [void]$busyApps.Add([pscustomobject]@{ Id = $appId; Name = $name; Size = $sizeText })
            }
            elseif (Test-DeferredFlags $flags) {
                $nm = if ($name) { $name } else { $appId }
                [void]$deferred.Add($nm)
            }
        }

        $dl = Join-Path $lib 'downloading'
        if (Test-Path -LiteralPath $dl) {
            $dirs = @()
            try {
                $dirs = @(Get-ChildItem -LiteralPath $dl -Directory -Force -ErrorAction Stop |
                          Where-Object { $_.Name -match '^\d+$' })
            } catch {
                [void]$errors.Add(('Не удалось прочитать папку загрузки {0}: {1}' -f $dl, $_.Exception.Message))
                continue
            }
            foreach ($d in $dirs) {
                $hasData = $false
                try {
                    $hasData = [bool](Get-ChildItem -LiteralPath $d.FullName -Force -ErrorAction Stop | Select-Object -First 1)
                } catch {
                    [void]$errors.Add(('Не удалось прочитать папку загрузки {0}: {1}' -f $d.FullName, $_.Exception.Message))
                    continue
                }
                if (-not $hasData) { continue }
                $appId = $d.Name
                if (-not $Watched.ContainsKey($appId)) { $Watched[$appId] = '' }
                $sizeText = ''
                if (-not $SkipSizes) {
                    $sz = Get-CachedDirSize -Path $d.FullName -Cache $SizeCache -MaxAgeSeconds $SizeCacheSeconds -Now $now
                    if ($sz -gt 0) { $sizeText = ' — в папке загрузки ' + (Format-Size $sz) }
                }
                $name = [string]$Watched[$appId]
                [void]$partials.Add([pscustomobject]@{ Id = $appId; Name = $name; Size = $sizeText })
            }
        }
    }

    return [pscustomobject]@{
        Time     = $now
        Running  = $running
        Errors   = @($errors)
        BusyApps = @($busyApps)
        Deferred = @($deferred | Select-Object -Unique)
        Partials = @($partials)
    }
}
# ---------------------- финальная проверка ----------------------
function Test-WatchedReady {
    param([pscustomobject]$Info, [hashtable]$Watched)
    $notReady = New-Object System.Collections.ArrayList
    $errors   = New-Object System.Collections.ArrayList

    # Проверяем доступность всех библиотек сразу, а не только до первого
    # найденного манифеста; ошибка чтения любой библиотеки — не готово.
    $availableLibs = @()
    foreach ($lib in @($Info.Libraries)) {
        if (-not (Test-Path -LiteralPath $lib)) {
            [void]$errors.Add(('Библиотека недоступна: {0}' -f $lib))
        } else {
            $availableLibs += $lib
        }
    }

    foreach ($id in @($Watched.Keys)) {
        $found = $false
        $flags = $null
        $name  = [string]$Watched[$id]
        $readError = $null

        foreach ($lib in $availableLibs) {
            $mf = Join-Path $lib ("appmanifest_{0}.acf" -f $id)
            if (-not (Test-Path -LiteralPath $mf)) { continue }
            $found = $true
            try {
                $text = Get-Content -LiteralPath $mf -Raw -Encoding UTF8 -ErrorAction Stop
                $parsed = ConvertFrom-AppManifestText -Text $text
                if (-not $parsed.Ok) { $readError = $parsed.Error; break }
                $flags = [int64]$parsed.Flags
                if ($parsed.Name) { $name = $parsed.Name }
            } catch { $readError = $_.Exception.Message }
            break
        }

        if (-not $found) {
            [void]$notReady.Add([pscustomobject]@{
                Id = $id; Name = $name; Reason = 'манифест не найден (загрузка прервана или игра удалена)'
            })
            continue
        }
        if ($readError -or $null -eq $flags) {
            $errText = if ($readError) { $readError } else { 'нет StateFlags' }
            [void]$errors.Add(('Не удалось прочитать appmanifest_{0}.acf: {1}' -f $id, $errText))
            continue
        }

        $hasDl = $false
        foreach ($lib in $availableLibs) {
            $d = Join-Path (Join-Path $lib 'downloading') $id
            if (Test-Path -LiteralPath $d) {
                try {
                    if (Get-ChildItem -LiteralPath $d -Force -ErrorAction Stop | Select-Object -First 1) {
                        $hasDl = $true
                        break
                    }
                } catch {
                    [void]$errors.Add(('Не удалось прочитать папку загрузки {0}: {1}' -f $d, $_.Exception.Message))
                }
            }
        }

        $verdict = Get-FinalVerdict -Flags $flags -HasDownloadingData $hasDl
        if (-not $verdict.Ready) {
            [void]$notReady.Add([pscustomobject]@{ Id = $id; Name = $name; Reason = $verdict.Reason })
        }
    }

    return [pscustomobject]@{
        Ready    = (($notReady.Count -eq 0) -and ($errors.Count -eq 0))
        NotReady = @($notReady)
        Errors   = @($errors)
    }
}

function Format-BusyDescription {
    param([pscustomobject]$Snapshot)
    $parts = @()
    foreach ($b in @($Snapshot.BusyApps)) {
        $n = if ($b.Name) { $b.Name } else { 'app ' + $b.Id }
        $parts += ('{0} [{1}]{2}' -f $n, $b.Id, $b.Size)
    }
    foreach ($p in @($Snapshot.Partials)) {
        $already = $false
        foreach ($b in @($Snapshot.BusyApps)) {
            if ($b.Id -eq $p.Id) { $already = $true; break }
        }
        if (-not $already) {
            $n = if ($p.Name) { $p.Name } else { 'app ' + $p.Id }
            $parts += ('{0} [{1}]{2}' -f $n, $p.Id, $p.Size)
        }
    }
    if ($parts.Count -eq 0) { return 'установка файлов' }
    return ($parts -join '; ')
}

function Invoke-WaitStep {
    param(
        [pscustomobject]$State,
        [pscustomobject]$Info,
        [hashtable]$Watched,
        [hashtable]$SizeCache,
        [int]$SizeCacheSeconds = 120,
        [switch]$SkipProcessCheck
    )
    $now = Get-Date
    $stamp = $now.ToString('HH:mm:ss')
    $msgs = New-Object System.Collections.ArrayList
    $snap = Get-SteamSnapshot -Info $Info -Watched $Watched -SizeCache $SizeCache -SizeCacheSeconds $SizeCacheSeconds -SkipProcessCheck:$SkipProcessCheck

    if (-not $snap.Running) {
        [void]$msgs.Add([pscustomobject]@{ Text = ('[{0}] Steam не запущен. Ничего не выключаю.' -f $stamp); Level = 'Warn' })
        return [pscustomobject]@{ Action = 'NoSteam'; Messages = @($msgs); Snapshot = $snap; Final = $null }
    }

    if (@($snap.Errors).Count -gt 0) {
        $State.QuietCount = 0
        foreach ($e in @($snap.Errors)) {
            [void]$msgs.Add([pscustomobject]@{ Text = ('[{0}] Состояние Steam определить не удалось: {1}. ПК не выключаю.' -f $stamp, $e); Level = 'Error' })
            Write-ErrorLog -Text ('Состояние Steam определить не удалось: ' + $e)
        }
        return [pscustomobject]@{ Action = 'Hold'; Messages = @($msgs); Snapshot = $snap; Final = $null }
    }

    $busy = (@($snap.BusyApps).Count -gt 0) -or (@($snap.Partials).Count -gt 0)
    if ($busy) {
        $State.SawActivity = $true
        $State.QuietCount = 0
        $desc = Format-BusyDescription -Snapshot $snap
        [void]$msgs.Add([pscustomobject]@{ Text = ('[{0}] Steam работает: {1}' -f $stamp, $desc); Level = 'Info' })
        return [pscustomobject]@{ Action = 'Busy'; Messages = @($msgs); Snapshot = $snap; Final = $null }
    }

    if (-not $State.SawActivity -and -not $State.AllowIdle) {
        $State.QuietCount = 0
        [void]$msgs.Add([pscustomobject]@{ Text = ('[{0}] Активных загрузок нет. Загрузок и установок при программе ещё не было — жду начала.' -f $stamp); Level = 'Muted' })
        return [pscustomobject]@{ Action = 'IdleWait'; Messages = @($msgs); Snapshot = $snap; Final = $null }
    }

    $State.QuietCount++
    if ($State.QuietCount -lt $State.QuietLimit) {
        $leftMin = [math]::Max(0, $State.QuietLimit - $State.QuietCount) * $State.CheckSeconds / 60
        [void]$msgs.Add([pscustomobject]@{ Text = ('[{0}] Активных загрузок нет ({1}/{2}). До решения ~{3:N0} мин.' -f $stamp, $State.QuietCount, $State.QuietLimit, $leftMin); Level = 'Info' })
        return [pscustomobject]@{ Action = 'Quiet'; Messages = @($msgs); Snapshot = $snap; Final = $null }
    }

    $final = Test-WatchedReady -Info $Info -Watched $Watched
    if (@($final.Errors).Count -gt 0) {
        $State.QuietCount = 0
        foreach ($e in @($final.Errors)) {
            [void]$msgs.Add([pscustomobject]@{ Text = ('[{0}] Ошибка проверки: {1}. ПК не выключаю.' -f $stamp, $e); Level = 'Error' })
            Write-ErrorLog -Text ('Ошибка финальной проверки: ' + $e)
        }
        return [pscustomobject]@{ Action = 'Hold'; Messages = @($msgs); Snapshot = $snap; Final = $final }
    }
    if (-not $final.Ready) {
        $State.QuietCount = 0
        $parts = @()
        foreach ($nr in @($final.NotReady)) {
            $n = if ($nr.Name) { $nr.Name } else { 'app ' + $nr.Id }
            $parts += ('{0} [{1}]: {2}' -f $n, $nr.Id, $nr.Reason)
        }
        [void]$msgs.Add([pscustomobject]@{ Text = ('[{0}] Внимание: загрузка не завершена ({1}). Жду дальше, ПК не выключаю.' -f $stamp, ($parts -join '; ')); Level = 'Warn' })
        return [pscustomobject]@{ Action = 'Hold'; Messages = @($msgs); Snapshot = $snap; Final = $final }
    }

    [void]$msgs.Add([pscustomobject]@{ Text = ('[{0}] Всё скачано и установлено.' -f $stamp); Level = 'Good' })
    return [pscustomobject]@{ Action = 'Ready'; Messages = @($msgs); Snapshot = $snap; Final = $final }
}
# ---------------------- текстовый отчёт ----------------------
function Get-CheckReportLines {
    param([pscustomobject]$Info, [pscustomobject]$Snapshot, [bool]$AllowIdle)
    $lines = New-Object System.Collections.ArrayList
    [void]$lines.Add(('Steam: {0}' -f $Info.Exe))
    [void]$lines.Add(('Steam запущен: {0}' -f $(if ($Snapshot.Running) { 'да' } else { 'нет' })))
    $libs = @($Info.Libraries)
    [void]$lines.Add(('Библиотеки: {0}' -f $libs.Count))
    foreach ($lib in $libs) {
        $note = ''
        if (-not (Test-Path -LiteralPath $lib)) { $note = '  (недоступна)' }
        [void]$lines.Add(('  {0}{1}' -f $lib, $note))
    }

    if (@($Snapshot.Errors).Count -gt 0) {
        [void]$lines.Add('')
        [void]$lines.Add('Ошибки чтения:')
        foreach ($e in @($Snapshot.Errors)) { [void]$lines.Add('  - ' + $e) }
    }

    [void]$lines.Add('')
    if (@($Snapshot.BusyApps).Count -gt 0) {
        [void]$lines.Add(('Сейчас скачивается или устанавливается: {0}' -f @($Snapshot.BusyApps).Count))
        foreach ($b in @($Snapshot.BusyApps)) {
            $n = if ($b.Name) { $b.Name } else { 'app ' + $b.Id }
            [void]$lines.Add(('  - {0} [{1}]{2}' -f $n, $b.Id, $b.Size))
        }
    } else {
        [void]$lines.Add('Активных загрузок и установки нет.')
    }

    $extraPartials = @()
    foreach ($p in @($Snapshot.Partials)) {
        $dup = $false
        foreach ($b in @($Snapshot.BusyApps)) { if ($b.Id -eq $p.Id) { $dup = $true; break } }
        if (-not $dup) { $extraPartials += $p }
    }
    if ($extraPartials.Count -gt 0) {
        [void]$lines.Add('')
        [void]$lines.Add('В папке загрузки есть недокачанные файлы:')
        foreach ($p in $extraPartials) {
            $n = if ($p.Name) { $p.Name } else { 'app ' + $p.Id }
            [void]$lines.Add(('  - {0} [{1}]{2}' -f $n, $p.Id, $p.Size))
        }
    }

    if (@($Snapshot.Deferred).Count -gt 0) {
        [void]$lines.Add('')
        [void]$lines.Add('Отложенные обновления (Steam их не качает; активные в этот раз игры проверяются отдельно):')
        [void]$lines.Add('  ' + (@($Snapshot.Deferred) -join ', '))
    }

    [void]$lines.Add('')
    if (@($Snapshot.Errors).Count -gt 0) {
        [void]$lines.Add('Итог: состояние определить не удалось — программа не будет выключать ПК, пока ошибка не исчезнет.')
    } elseif (-not $Snapshot.Running) {
        [void]$lines.Add('Итог: Steam не запущен — программа не будет выключать ПК.')
    } elseif ((@($Snapshot.BusyApps).Count -gt 0) -or (@($Snapshot.Partials).Count -gt 0)) {
        [void]$lines.Add('Итог: сейчас идёт загрузка или установка — программа будет ждать.')
    } elseif ($AllowIdle) {
        [void]$lines.Add('Итог: активности нет; с -AllowIdle ПК выключится после периода тишины.')
    } else {
        [void]$lines.Add('Итог: активности нет. Без -AllowIdle программа не выключит ПК, пока не увидит загрузку или установку.')
    }
    return @($lines)
}

function Get-QuickMenuStatus {
    try { $info = Get-SteamInfo }
    catch { return [pscustomobject]@{ Text = ('Steam: ошибка данных — ' + $_.Exception.Message); Level = 'Error' } }
    if (-not (Test-SteamProcessRunning)) {
        return [pscustomobject]@{ Text = 'Steam не запущен'; Level = 'Warn' }
    }
    $snap = Get-SteamSnapshot -Info $info -Watched @{} -SizeCache @{} -SkipProcessCheck -SkipSizes
    if (@($snap.Errors).Count -gt 0) {
        return [pscustomobject]@{ Text = 'Состояние Steam определить не удалось'; Level = 'Error' }
    }
    $busy = @($snap.BusyApps).Count
    if ($busy -eq 0) { $busy = @($snap.Partials).Count }
    if ($busy -gt 0) {
        return [pscustomobject]@{ Text = ('Steam: идут загрузки ({0})' -f $busy); Level = 'Info' }
    }
    return [pscustomobject]@{ Text = 'Steam: активных загрузок нет'; Level = 'Muted' }
}

# ---------------------- консольный режим ----------------------
function Write-ConsoleMessages {
    param($Messages)
    foreach ($m in @($Messages)) {
        $color = $null
        switch ($m.Level) {
            'Good'  { $color = 'Green' }
            'Warn'  { $color = 'Yellow' }
            'Error' { $color = 'Red' }
            'Muted' { $color = 'DarkGray' }
        }
        if ($color) { Write-Host $m.Text -ForegroundColor $color }
        else { Write-Host $m.Text }
    }
}

function Close-SteamForShutdown {
    param(
        [pscustomobject]$Info,
        [int]$TimeoutSeconds = 25,
        [scriptblock]$Tick,
        [pscustomobject]$Gate
    )
    if (-not $script:CloseSteam) {
        return [pscustomobject]@{ Ok = $true; Cancelled = $false; Message = 'Steam не закрываю (настройка CloseSteam = false).' }
    }
    if (-not (Test-Path -LiteralPath $Info.Exe)) {
        Write-ErrorLog -Text 'steam.exe не найден — выключение не запускаю.'
        return [pscustomobject]@{ Ok = $false; Cancelled = $false; Message = 'steam.exe не найден — выключение не запускаю.' }
    }
    try {
        if ($script:StartProcessHook) {
            [void](& $script:StartProcessHook -FilePath $Info.Exe -ArgumentList @('-shutdown') -WindowStyle 'Hidden')
        } else {
            Start-Process -FilePath $Info.Exe -ArgumentList '-shutdown' -WindowStyle Hidden -ErrorAction Stop
        }
    } catch {
        Write-ErrorLog -Text ('Не удалось закрыть Steam: ' + $_.Exception.Message)
        return [pscustomobject]@{ Ok = $false; Cancelled = $false; Message = ('Не удалось закрыть Steam: ' + $_.Exception.Message) }
    }
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    while ([DateTime]::UtcNow -lt $deadline) {
        if ($Tick) { & $Tick }
        if ($Gate -and $Gate.Cancelled) {
            return [pscustomobject]@{ Ok = $false; Cancelled = $true; Message = 'Ожидание остановлено.' }
        }
        if (-not (Test-SteamProcessRunning)) {
            return [pscustomobject]@{ Ok = $true; Cancelled = $false; Message = 'Steam закрыт.' }
        }
        Start-Sleep -Milliseconds 250
    }
    if (-not (Test-SteamProcessRunning)) {
        return [pscustomobject]@{ Ok = $true; Cancelled = $false; Message = 'Steam закрыт.' }
    }
    Write-ErrorLog -Text ('Steam не закрылся за {0} с — выключение не запускаю.' -f $TimeoutSeconds)
    return [pscustomobject]@{ Ok = $false; Cancelled = $false; Message = ('Steam не закрылся за {0} с — выключение не запускаю.' -f $TimeoutSeconds) }
}

function Invoke-ShutdownNow {
    param([switch]$Force)
    $shutdownArgs = Get-ShutdownArguments -Seconds 0 -Force:$Force
    try {
        if ($script:StartProcessHook) {
            $p = & $script:StartProcessHook -FilePath 'shutdown.exe' -ArgumentList $shutdownArgs -WindowStyle 'Hidden'
        } else {
            $p = Start-Process -FilePath 'shutdown.exe' -ArgumentList $shutdownArgs -WindowStyle Hidden -Wait -PassThru -ErrorAction Stop
        }
        if ($p.ExitCode -eq 0) {
            return [pscustomobject]@{ Ok = $true; Code = 0; Error = $null }
        }
        return [pscustomobject]@{ Ok = $false; Code = $p.ExitCode; Error = 'shutdown.exe вернул ошибку' }
    } catch {
        return [pscustomobject]@{ Ok = $false; Code = -1; Error = $_.Exception.Message }
    }
}

function Invoke-ConsoleCountdown {
    param([int]$Seconds, [switch]$Force)
    $cd = New-CountdownState -Seconds $Seconds
    Write-Host ''
    Write-Host ('ПК выключится через {0} с.' -f $Seconds) -ForegroundColor Green
    $canCancel = -not [Console]::IsInputRedirected
    if ($canCancel) {
        Write-Host 'Нажмите любую клавишу, чтобы отменить выключение.' -ForegroundColor DarkGray
    } else {
        Write-Host 'Ввод перенаправлен — отмена клавишей недоступна (Ctrl+C остановит программу).' -ForegroundColor DarkGray
    }
    $lastShown = ''
    while (-not (Test-CountdownExpired -Countdown $cd)) {
        if ($canCancel) {
            try {
                while ([Console]::KeyAvailable) {
                    [void][Console]::ReadKey($true)
                    Stop-Countdown -Countdown $cd
                    Write-Host ''
                    Write-Host 'Выключение отменено.' -ForegroundColor Yellow
                    return 'Cancelled'
                }
            } catch { $canCancel = $false }
        }
        $left = Get-CountdownRemaining -Countdown $cd
        $txt = Get-CountdownText -Seconds $left
        if ($txt -ne $lastShown) {
            Write-Host ("`rОсталось: {0}  " -f $txt) -NoNewline
            $lastShown = $txt
        }
        Start-Sleep -Milliseconds 200
    }
    # Клавиша могла прийти в последние ~200 мс — проверяем ещё раз до shutdown.
    if ($canCancel) {
        try {
            while ([Console]::KeyAvailable) {
                [void][Console]::ReadKey($true)
                Stop-Countdown -Countdown $cd
            }
        } catch { }
    }
    if ($cd.Cancelled) {
        Write-Host ''
        Write-Host 'Выключение отменено.' -ForegroundColor Yellow
        return 'Cancelled'
    }
    Write-Host ''
    $res = Invoke-ShutdownNow -Force:$Force
    if ($res.Ok) {
        Write-Host 'Команда выключения отправлена.' -ForegroundColor Green
        return 'Done'
    }
    Write-Host ('Не удалось выключить (код {0}): {1}' -f $res.Code, $res.Error) -ForegroundColor Red
    Write-ErrorLog -Text ('Не удалось выключить (код {0}): {1}' -f $res.Code, $res.Error)
    return 'Failed'
}

function Wait-ConsoleExitKey {
    if ($script:SkipExitKeyWait) { return }
    if (-not [Console]::IsInputRedirected) {
        Write-Host ''
        Write-Host 'Нажмите любую клавишу, чтобы закрыть окно...' -ForegroundColor DarkGray
        try { [void][Console]::ReadKey($true) } catch { }
    }
}

function Start-ConsoleMode {
    param([bool]$TestMode, [bool]$OnceMode)
    Write-Host '=== Выключение ПК после загрузки Steam ===' -ForegroundColor Cyan
    Write-Host ('Версия: {0}' -f $script:AppVersion) -ForegroundColor DarkGray
    try { $info = Get-SteamInfo }
    catch {
        Write-ErrorLog -Text ('Не удалось найти Steam: ' + $_.Exception.Message)
        Write-Host ('Ошибка: ' + $_.Exception.Message) -ForegroundColor Red
        Wait-ConsoleExitKey
        return 1
    }
    Write-Host ('Steam:       {0}' -f $info.Exe)
    Write-Host 'Библиотеки:'
    foreach ($lib in @($info.Libraries)) {
        $mark = ''
        if (-not (Test-Path -LiteralPath $lib)) { $mark = '  (недоступна)' }
        Write-Host ('  {0}{1}' -f $lib, $mark)
    }
    if ($TestMode) { Write-Host 'Режим -Test: ПК выключаться НЕ будет.' -ForegroundColor Yellow }
    if ($OnceMode) { Write-Host 'Режим -Once: один проход проверки.' -ForegroundColor Yellow }
    if ($script:OptForce) { Write-Host 'Режим -Force: принудительное закрытие программ при выключении.' -ForegroundColor Yellow }
    if ($script:OptAllowIdle) { Write-Host 'Режим -AllowIdle: выключение разрешено, даже если загрузок не было.' -ForegroundColor Yellow }
    Write-Host ''

    $watched = @{}
    $sizeCache = @{}

    if ($OnceMode) {
        $snap = Get-SteamSnapshot -Info $info -Watched $watched -SizeCache $sizeCache
        foreach ($e in @($snap.Errors)) { Write-ErrorLog -Text ('Ошибка проверки: ' + $e) }
        foreach ($line in (Get-CheckReportLines -Info $info -Snapshot $snap -AllowIdle $script:OptAllowIdle)) {
            Write-Host $line
        }
        Write-Host ''
        Write-Host 'Один проход (-Once) — проверка завершена, ПК не выключаю.' -ForegroundColor Yellow
        Wait-ConsoleExitKey
        return 0
    }

    $limit = [int][math]::Ceiling(($script:QuietMinutes * 60) / $script:CheckSeconds)
    $state = [pscustomobject]@{
        SawActivity = $false
        QuietCount  = 0
        QuietLimit  = [math]::Max(1, $limit)
        CheckSeconds = [math]::Max(1, [int]$script:CheckSeconds)
        AllowIdle   = $script:OptAllowIdle
    }
    $exitCode = 0
    while ($true) {
        $step = Invoke-WaitStep -State $state -Info $info -Watched $watched -SizeCache $sizeCache
        Write-ConsoleMessages -Messages $step.Messages
        if ($step.Action -eq 'NoSteam') { break }
        if ($step.Action -eq 'Ready') {
            if ($TestMode) {
                Write-Host ('[{0}] Всё готово. Режим -Test: ПК не выключаю.' -f (Get-Date).ToString('HH:mm:ss')) -ForegroundColor Green
                break
            }
            $closeRes = Close-SteamForShutdown -Info $info -TimeoutSeconds 25
            $closeColor = if ($closeRes.Ok) { 'DarkGray' } else { 'Red' }
            Write-Host $closeRes.Message -ForegroundColor $closeColor
            if (-not $closeRes.Ok) { $exitCode = 1; break }
            $cdResult = Invoke-ConsoleCountdown -Seconds ([int]$script:ShutdownDelay) -Force:$script:OptForce
            if ($cdResult -eq 'Failed') { $exitCode = 1 }
            break
        }
        Start-Sleep -Seconds ([math]::Max(1, [int]$script:CheckSeconds))
    }
    Wait-ConsoleExitKey
    return $exitCode
}
# ---------------------- окно программы (WinForms) ----------------------
$script:UiCode = @'
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace SteamShutdownUi
{
    public static class Native
    {
        [DllImport("user32.dll")]
        public static extern bool SetProcessDPIAware();
    }

    internal static class UiDraw
    {
        public static GraphicsPath RoundRect(Rectangle bounds, int radius)
        {
            int d = radius * 2;
            if (d <= 0) { GraphicsPath p0 = new GraphicsPath(); p0.AddRectangle(bounds); return p0; }
            if (d > bounds.Width) d = bounds.Width;
            if (d > bounds.Height) d = bounds.Height;
            GraphicsPath path = new GraphicsPath();
            path.AddArc(bounds.X, bounds.Y, d, d, 180, 90);
            path.AddArc(bounds.Right - d, bounds.Y, d, d, 270, 90);
            path.AddArc(bounds.Right - d, bounds.Bottom - d, d, d, 0, 90);
            path.AddArc(bounds.X, bounds.Bottom - d, d, d, 90, 90);
            path.CloseFigure();
            return path;
        }
    }

    public class UiButton : Control
    {
        private bool _hover;
        private bool _pressed;
        public string Title { get; set; }
        public string Subtitle { get; set; }
        public bool Primary { get; set; }
        public int Radius { get; set; }
        public Color FillColor { get; set; }
        public Color FillHoverColor { get; set; }
        public Color FillPressedColor { get; set; }
        public Color BorderColor { get; set; }
        public Color TitleColor { get; set; }
        public Color SubtitleColor { get; set; }
        public Color FocusColor { get; set; }

        public UiButton()
        {
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint |
                     ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw |
                     ControlStyles.Selectable, true);
            TabStop = true;
            Cursor = Cursors.Hand;
            Radius = 8;
            Title = "";
            Subtitle = "";
            FillColor = Color.White;
            FillHoverColor = Color.WhiteSmoke;
            FillPressedColor = Color.Gainsboro;
            BorderColor = Color.Gray;
            TitleColor = Color.Black;
            SubtitleColor = Color.DimGray;
            FocusColor = Color.DodgerBlue;
        }

        public void SetPalette(Color fill, Color hover, Color pressed, Color border, Color title, Color subtitle, Color focus)
        {
            FillColor = fill; FillHoverColor = hover; FillPressedColor = pressed;
            BorderColor = border; TitleColor = title; SubtitleColor = subtitle; FocusColor = focus;
            Invalidate();
        }

        protected override void OnMouseEnter(EventArgs e) { _hover = true; Invalidate(); base.OnMouseEnter(e); }
        protected override void OnMouseLeave(EventArgs e) { _hover = false; _pressed = false; Invalidate(); base.OnMouseLeave(e); }
        protected override void OnMouseDown(MouseEventArgs e)
        {
            if (e.Button == MouseButtons.Left) { _pressed = true; Focus(); Invalidate(); }
            base.OnMouseDown(e);
        }
        protected override void OnMouseUp(MouseEventArgs e) { _pressed = false; Invalidate(); base.OnMouseUp(e); }
        protected override void OnKeyDown(KeyEventArgs e)
        {
            if (e.KeyCode == Keys.Enter || e.KeyCode == Keys.Space)
            {
                OnClick(EventArgs.Empty);
                e.Handled = true;
                e.SuppressKeyPress = true;
            }
            base.OnKeyDown(e);
        }
        protected override void OnGotFocus(EventArgs e) { Invalidate(); base.OnGotFocus(e); }
        protected override void OnLostFocus(EventArgs e) { Invalidate(); base.OnLostFocus(e); }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            Color bg = Parent != null ? Parent.BackColor : SystemColors.Control;
            g.Clear(bg);
            Rectangle r = new Rectangle(0, 0, Width - 1, Height - 1);
            using (GraphicsPath path = UiDraw.RoundRect(r, Radius))
            {
                Color fill = FillColor;
                if (_pressed) fill = FillPressedColor;
                else if (_hover) fill = FillHoverColor;
                using (SolidBrush b = new SolidBrush(fill)) g.FillPath(b, path);
                using (Pen pen = new Pen(BorderColor, 1f)) g.DrawPath(pen, path);
            }
            if (Focused)
            {
                Rectangle fr = new Rectangle(2, 2, Width - 5, Height - 5);
                using (GraphicsPath fp = UiDraw.RoundRect(fr, Math.Max(0, Radius - 2)))
                using (Pen fpen = new Pen(FocusColor, 1.5f)) g.DrawPath(fpen, fp);
            }
            bool hasSub = !string.IsNullOrEmpty(Subtitle);
            if (hasSub)
            {
                Rectangle tr = new Rectangle(12, 8, Width - 24, (Height - 16) / 2 + 2);
                Rectangle sr = new Rectangle(12, Height / 2 + 1, Width - 24, (Height - 16) / 2 - 1);
                using (Font tf = new Font("Segoe UI", 10.5f, FontStyle.Bold))
                using (Font sf2 = new Font("Segoe UI", 8.5f, FontStyle.Regular))
                using (SolidBrush tb = new SolidBrush(TitleColor))
                using (SolidBrush sb = new SolidBrush(SubtitleColor))
                {
                    StringFormat fmt1 = new StringFormat();
                    fmt1.Alignment = StringAlignment.Near;
                    fmt1.LineAlignment = StringAlignment.Center;
                    fmt1.Trimming = StringTrimming.EllipsisCharacter;
                    fmt1.FormatFlags = StringFormatFlags.NoWrap;
                    StringFormat fmt2 = (StringFormat)fmt1.Clone();
                    g.DrawString(Title, tf, tb, tr, fmt1);
                    g.DrawString(Subtitle, sf2, sb, sr, fmt2);
                    fmt1.Dispose();
                    fmt2.Dispose();
                }
            }
            else
            {
                StringFormat sf = new StringFormat();
                sf.Alignment = StringAlignment.Center;
                sf.LineAlignment = StringAlignment.Center;
                sf.Trimming = StringTrimming.EllipsisCharacter;
                sf.FormatFlags = StringFormatFlags.NoWrap;
                using (Font tf = new Font("Segoe UI", (Height < 46 ? 9.5f : 11f), FontStyle.Bold))
                using (SolidBrush tb = new SolidBrush(TitleColor))
                {
                    g.DrawString(Title, tf, tb, new RectangleF(6, 0, Width - 12, Height), sf);
                }
                sf.Dispose();
            }
        }
    }

    public class UiProgress : Control
    {
        private double _value;
        public double Value
        {
            get { return _value; }
            set { _value = value; if (_value < 0) _value = 0; if (_value > 1) _value = 1; Invalidate(); }
        }
        public Color TrackColor { get; set; }
        public Color FillColor { get; set; }

        public UiProgress()
        {
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint |
                     ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
            TrackColor = Color.Gainsboro;
            FillColor = Color.DodgerBlue;
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            Color bg = Parent != null ? Parent.BackColor : SystemColors.Control;
            g.Clear(bg);
            int h = 6;
            if (Height < h) h = Height;
            Rectangle track = new Rectangle(0, (Height - h) / 2, Width, h);
            using (GraphicsPath tp = UiDraw.RoundRect(track, h))
            using (SolidBrush tb = new SolidBrush(TrackColor))
            {
                g.FillPath(tb, tp);
            }
            int w = (int)Math.Round(Width * _value);
            if (w > 0)
            {
                if (w < h) w = h;
                if (w > Width) w = Width;
                Rectangle fill = new Rectangle(0, (Height - h) / 2, w, h);
                using (GraphicsPath fp = UiDraw.RoundRect(fill, h))
                using (SolidBrush fb = new SolidBrush(FillColor))
                {
                    g.FillPath(fb, fp);
                }
            }
        }
    }
}
'@

function Initialize-GuiTypes {
    if ('SteamShutdownUi.UiButton' -as [type]) { return }
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    Add-Type -TypeDefinition $script:UiCode -ReferencedAssemblies 'System.Windows.Forms', 'System.Drawing'
}

function Get-UiTheme {
    $light = $true
    try {
        $p = Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -ErrorAction Stop
        if ($p.PSObject.Properties.Name -contains 'AppsUseLightTheme') {
            $light = ([int]$p.AppsUseLightTheme -ne 0)
        }
    } catch { }
    if ($light) {
        return [pscustomobject]@{
            IsLight = $true
            Bg = [System.Drawing.ColorTranslator]::FromHtml('#F7F8FA')
            Surface = [System.Drawing.ColorTranslator]::FromHtml('#FFFFFF')
            SurfaceHover = [System.Drawing.ColorTranslator]::FromHtml('#EEF2F7')
            SurfacePressed = [System.Drawing.ColorTranslator]::FromHtml('#E2E8F0')
            Border = [System.Drawing.ColorTranslator]::FromHtml('#E5E7EB')
            Text = [System.Drawing.ColorTranslator]::FromHtml('#1F2328')
            Muted = [System.Drawing.ColorTranslator]::FromHtml('#6B7280')
            Accent = [System.Drawing.ColorTranslator]::FromHtml('#3B82F6')
            AccentHover = [System.Drawing.ColorTranslator]::FromHtml('#2563EB')
            AccentPressed = [System.Drawing.ColorTranslator]::FromHtml('#1D4ED8')
            AccentText = [System.Drawing.ColorTranslator]::FromHtml('#FFFFFF')
            SubtitleOnAccent = [System.Drawing.ColorTranslator]::FromHtml('#EAF1FF')
            Track = [System.Drawing.ColorTranslator]::FromHtml('#E5E7EB')
            Good = [System.Drawing.ColorTranslator]::FromHtml('#16A34A')
            Warn = [System.Drawing.ColorTranslator]::FromHtml('#B45309')
            Error = [System.Drawing.ColorTranslator]::FromHtml('#DC2626')
        }
    }
    return [pscustomobject]@{
        IsLight = $false
        Bg = [System.Drawing.ColorTranslator]::FromHtml('#1E1F22')
        Surface = [System.Drawing.ColorTranslator]::FromHtml('#26282C')
        SurfaceHover = [System.Drawing.ColorTranslator]::FromHtml('#2E3136')
        SurfacePressed = [System.Drawing.ColorTranslator]::FromHtml('#363A40')
        Border = [System.Drawing.ColorTranslator]::FromHtml('#35383E')
        Text = [System.Drawing.ColorTranslator]::FromHtml('#F3F4F6')
        Muted = [System.Drawing.ColorTranslator]::FromHtml('#9CA3AF')
        Accent = [System.Drawing.ColorTranslator]::FromHtml('#4F8CFF')
        AccentHover = [System.Drawing.ColorTranslator]::FromHtml('#6AA0FF')
        AccentPressed = [System.Drawing.ColorTranslator]::FromHtml('#3B7AE0')
        AccentText = [System.Drawing.ColorTranslator]::FromHtml('#FFFFFF')
        SubtitleOnAccent = [System.Drawing.ColorTranslator]::FromHtml('#E6EEFF')
        Track = [System.Drawing.ColorTranslator]::FromHtml('#35383E')
        Good = [System.Drawing.ColorTranslator]::FromHtml('#4ADE80')
        Warn = [System.Drawing.ColorTranslator]::FromHtml('#FBBF24')
        Error = [System.Drawing.ColorTranslator]::FromHtml('#F87171')
    }
}
function Get-S {
    param([double]$Value)
    return [int][math]::Round($Value * $script:UiScale)
}

function New-UiLabel {
    param(
        [string]$Text,
        [single]$Size,
        [System.Drawing.FontStyle]$Style = [System.Drawing.FontStyle]::Regular,
        [System.Drawing.Color]$Color,
        [int]$X,
        [int]$Y,
        [int]$W,
        [int]$H,
        [string]$Align = 'MiddleLeft'
    )
    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = $Text
    $lbl.AutoSize = $false
    $lbl.Location = New-Object System.Drawing.Point($X, $Y)
    $lbl.Size = New-Object System.Drawing.Size($W, $H)
    $lbl.Font = New-Object System.Drawing.Font('Segoe UI', $Size, $Style)
    $lbl.ForeColor = $Color
    $lbl.BackColor = $script:Theme.Bg
    $lbl.UseMnemonic = $false
    switch ($Align) {
        'TopLeft'      { $lbl.TextAlign = [System.Drawing.ContentAlignment]::TopLeft }
        'MiddleCenter' { $lbl.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter }
        'BottomLeft'   { $lbl.TextAlign = [System.Drawing.ContentAlignment]::BottomLeft }
        'MiddleRight'  { $lbl.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight }
        default        { $lbl.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft }
    }
    return $lbl
}

function New-UiButton {
    param(
        [string]$Title,
        [string]$Subtitle = '',
        [bool]$Primary = $false,
        [int]$X,
        [int]$Y,
        [int]$W,
        [int]$H
    )
    $b = New-Object SteamShutdownUi.UiButton
    $b.Title = $Title
    $b.Subtitle = $Subtitle
    $b.Primary = $Primary
    $b.Radius = Get-S 10
    $t = $script:Theme
    if ($Primary) {
        $b.SetPalette($t.Accent, $t.AccentHover, $t.AccentPressed, $t.Accent, $t.AccentText, $t.SubtitleOnAccent, $t.Accent)
    } else {
        $b.SetPalette($t.Surface, $t.SurfaceHover, $t.SurfacePressed, $t.Border, $t.Text, $t.Muted, $t.Accent)
    }
    $b.Location = New-Object System.Drawing.Point($X, $Y)
    $b.Size = New-Object System.Drawing.Size($W, $H)
    return $b
}

function Set-RoundRegion {
    param([System.Windows.Forms.Control]$Control, [int]$Radius)
    if ($Control.Width -le 0 -or $Control.Height -le 0) { return }
    $d = $Radius * 2
    if ($d -gt $Control.Width) { $d = $Control.Width }
    if ($d -gt $Control.Height) { $d = $Control.Height }
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $path.AddArc(0, 0, $d, $d, 180, 90)
    $path.AddArc(($Control.Width - $d), 0, $d, $d, 270, 90)
    $path.AddArc(($Control.Width - $d), ($Control.Height - $d), $d, $d, 0, 90)
    $path.AddArc(0, ($Control.Height - $d), $d, $d, 90, 90)
    $path.CloseFigure()
    $old = $Control.Region
    $Control.Region = New-Object System.Drawing.Region($path)
    if ($old) { $old.Dispose() }
    $path.Dispose()
}

function Center-GuiForm {
    $form = $script:Form
    $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $x = [int]($wa.X + ($wa.Width - $form.Width) / 2)
    $y = [int]($wa.Y + ($wa.Height - $form.Height) / 2)
    $form.Location = New-Object System.Drawing.Point($x, $y)
}

function Enable-FormDrag {
    param([System.Windows.Forms.Control]$Control)
    $Control.Add_MouseDown({
        param($sender, $e)
        if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
            $p = [System.Windows.Forms.Cursor]::Position
            $script:DragOffset = New-Object System.Drawing.Point(($p.X - $script:Form.Left), ($p.Y - $script:Form.Top))
        }
    })
    $Control.Add_MouseMove({
        param($sender, $e)
        if ($script:DragOffset -and $e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
            $p = [System.Windows.Forms.Cursor]::Position
            $script:Form.Location = New-Object System.Drawing.Point(($p.X - $script:DragOffset.X), ($p.Y - $script:DragOffset.Y))
        }
    })
    $Control.Add_MouseUp({ param($sender, $e) $script:DragOffset = $null })
}

function Stop-GuiTimers {
    if ($script:WaitTimer) {
        try { $script:WaitTimer.Stop(); $script:WaitTimer.Dispose() } catch { }
        $script:WaitTimer = $null
    }
    if ($script:CountdownTimer) {
        try { $script:CountdownTimer.Stop(); $script:CountdownTimer.Dispose() } catch { }
        $script:CountdownTimer = $null
    }
}

function Clear-GuiScreen {
    Stop-GuiTimers
    $form = $script:Form
    $controls = @($form.Controls)
    $form.Controls.Clear()
    foreach ($c in $controls) { try { $c.Dispose() } catch { } }
    # ссылки на освобождённые контролы не держим (страховка от ObjectDisposedException)
    $script:WaitLog = $null
    $script:WaitStatusLabel = $null
    $script:WaitProgress = $null
    $script:CountdownLabel = $null
    $script:CountdownBar = $null
}

function Append-GuiLogText {
    param([string]$Text)
    if (-not $script:WaitLog -or $script:WaitLog.IsDisposed) { return }
    if ($Text) {
        $script:WaitLog.AppendText($Text + "`r`n")
    } else {
        $script:WaitLog.AppendText("`r`n")
    }
    $script:WaitLog.SelectionStart = $script:WaitLog.TextLength
    $script:WaitLog.ScrollToCaret()
}

function Append-GuiLog {
    param($Messages)
    foreach ($m in @($Messages)) { Append-GuiLogText -Text $m.Text }
}

function Add-GuiHeader {
    $form = $script:Form
    $title = New-UiLabel -Text 'STEAM SHUTDOWN' -Size 10 -Style Bold -Color $script:Theme.Muted `
        -X (Get-S 24) -Y (Get-S 18) -W (Get-S 260) -H (Get-S 22)
    $form.Controls.Add($title)
    Enable-FormDrag -Control $title
    $close = New-UiButton -Title ([char]0x2715) -X ($form.ClientSize.Width - (Get-S 54)) -Y (Get-S 14) `
        -W (Get-S 34) -H (Get-S 30)
    $close.Add_Click({ $script:Form.Close() })
    $form.Controls.Add($close)
    return (Get-S 58)
}

function Initialize-Gui {
    Initialize-GuiTypes
    try { [void][SteamShutdownUi.Native]::SetProcessDPIAware() } catch { }
    $script:Theme = Get-UiTheme
    $form = New-Object System.Windows.Forms.Form
    $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
    $form.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
    $form.TopMost = $true
    $form.ShowInTaskbar = $true
    $form.Text = 'Steam Shutdown'
    $form.BackColor = $script:Theme.Bg
    $form.KeyPreview = $true
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $null = $form.Handle
    $g = [System.Drawing.Graphics]::FromHwnd($form.Handle)
    $script:UiScale = [double]$g.DpiX / 96.0
    $g.Dispose()
    $script:Form = $form
    $script:WaitTimer = $null
    $script:CountdownTimer = $null
    $script:WaitInfo = $null
    $script:WaitState = $null
    $script:WaitWatched = $null
    $script:WaitSizeCache = $null
    $script:WaitLog = $null
    $script:WaitStatusLabel = $null
    $script:WaitProgress = $null
    $script:Countdown = $null
    $script:CountdownLabel = $null
    $script:CountdownBar = $null
    $script:CountdownTest = $false
    $script:WaitTest = $false
    $script:GuiGate = [pscustomobject]@{ Cancelled = $false }
    $script:DragOffset = $null

    $form.Add_Resize({
        try { Set-RoundRegion -Control $script:Form -Radius (Get-S 14) } catch { }
    })
    $form.Add_Paint({
        param($sender, $e)
        $e.Graphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $pen = New-Object System.Drawing.Pen($script:Theme.Border, 1)
        $rect = New-Object System.Drawing.Rectangle(0, 0, ($script:Form.Width - 1), ($script:Form.Height - 1))
        $e.Graphics.DrawRectangle($pen, $rect)
        $pen.Dispose()
    })
    $form.Add_FormClosing({
        param($sender, $e)
        Stop-GuiTimers
        $script:GuiGate.Cancelled = $true
    })
    $form.Add_KeyDown({
        param($sender, $e)
        if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Escape) { $script:Form.Close() }
    })
    Enable-FormDrag -Control $form
}
function Get-StatusColor {
    param([string]$Level)
    $t = $script:Theme
    switch ($Level) {
        'Info'  { return $t.Text }
        'Good'  { return $t.Good }
        'Warn'  { return $t.Warn }
        'Error' { return $t.Error }
        'Muted' { return $t.Muted }
        default { return $t.Text }
    }
}

function Show-GuiMenu {
    param([string]$Message = '', [string]$MessageLevel = 'Muted')
    Clear-GuiScreen
    $form = $script:Form
    $t = $script:Theme
    $W = Get-S 440
    $pad = Get-S 22
    $cw = $W - 2 * $pad

    $y = Get-S 76
    $hasMessage = -not [string]::IsNullOrEmpty($Message)
    if ($hasMessage) { $y += Get-S 28 }
    $statusY = $y
    $cardsY = $statusY + (Get-S 30)
    $h1 = Get-S 64
    $h2 = Get-S 60
    $h3 = Get-S 60
    $hExit = Get-S 40
    $gap = Get-S 8
    $exitY = $cardsY + $h1 + $gap + $h2 + $gap + $h3 + (Get-S 10)
    $footerY = $exitY + $hExit + (Get-S 10)
    $H = $footerY + (Get-S 18) + (Get-S 16)

    $form.ClientSize = New-Object System.Drawing.Size($W, $H)
    Set-RoundRegion -Control $form -Radius (Get-S 14)
    Center-GuiForm
    Add-GuiHeader | Out-Null

    if ($hasMessage) {
        $ml = New-UiLabel -Text $Message -Size 9.5 -Style Bold -Color (Get-StatusColor $MessageLevel) `
            -X $pad -Y (Get-S 74) -W $cw -H (Get-S 22)
        $form.Controls.Add($ml)
    }

    $status = Get-QuickMenuStatus
    $statusLabel = New-UiLabel -Text $status.Text -Size 10 -Color (Get-StatusColor $status.Level) `
        -X $pad -Y $statusY -W $cw -H (Get-S 22)
    $form.Controls.Add($statusLabel)

    $c1 = New-UiButton -Title 'Ждать загрузку и выключить ПК' `
        -Subtitle 'Дождаться конца загрузки и установки, затем выключить' -Primary $true `
        -X $pad -Y $cardsY -W $cw -H $h1
    $c1.Add_Click({ Start-GuiWaiting -TestMode $false })
    $form.Controls.Add($c1)

    $c2 = New-UiButton -Title 'Тест: ждать до конца' `
        -Subtitle 'Как основной режим, но ПК не выключается' `
        -X $pad -Y ($cardsY + $h1 + $gap) -W $cw -H $h2
    $c2.Add_Click({ Start-GuiWaiting -TestMode $true })
    $form.Controls.Add($c2)

    $c3 = New-UiButton -Title 'Проверка сейчас' `
        -Subtitle 'Один проход: показать, что видит программа' `
        -X $pad -Y ($cardsY + $h1 + $gap + $h2 + $gap) -W $cw -H $h3
    $c3.Add_Click({ Show-GuiCheck })
    $form.Controls.Add($c3)

    $c4 = New-UiButton -Title 'Выйти' -X $pad -Y $exitY -W $cw -H $hExit
    $c4.Add_Click({ $script:Form.Close() })
    $form.Controls.Add($c4)

    $footer = New-UiLabel -Text ('v' + $script:AppVersion) -Size 8.5 -Color $t.Muted `
        -X $pad -Y $footerY -W $cw -H (Get-S 18)
    $form.Controls.Add($footer)
    $form.ActiveControl = $c1
}

function Invoke-GuiCloseSteam {
    if (-not $script:CloseSteam) {
        Append-GuiLogText -Text 'Steam не закрываю (настройка CloseSteam = false).'
        return $true
    }
    if (-not (Test-Path -LiteralPath $script:WaitInfo.Exe)) {
        Write-ErrorLog -Text 'steam.exe не найден — выключение не запускаю.'
        Show-GuiMenu -Message 'steam.exe не найден — выключение не запускаю.' -MessageLevel 'Error'
        return $false
    }
    Append-GuiLogText -Text 'Закрываю Steam…'
    $res = Close-SteamForShutdown -Info $script:WaitInfo -TimeoutSeconds 25 -Gate $script:GuiGate -Tick {
        [System.Windows.Forms.Application]::DoEvents()
    }
    if ($res.Cancelled) { return $false }
    if (-not $res.Ok) {
        Write-ErrorLog -Text $res.Message
        Show-GuiMenu -Message $res.Message -MessageLevel 'Error'
        return $false
    }
    Append-GuiLogText -Text $res.Message
    return $true
}

function Stop-GuiWaiting {
    Stop-GuiTimers
    $script:GuiGate.Cancelled = $true
    Show-GuiMenu -Message 'Ожидание остановлено.' -MessageLevel 'Muted'
}

function Update-GuiWaitStatus {
    param([pscustomobject]$Step)
    if (-not $script:WaitStatusLabel -or $script:WaitStatusLabel.IsDisposed) { return }
    if (-not $script:WaitProgress -or $script:WaitProgress.IsDisposed) { return }
    $t = $script:Theme
    $text = ''
    $level = 'Info'
    $frac = 0
    switch ($Step.Action) {
        'Busy' {
            $desc = Format-BusyDescription -Snapshot $Step.Snapshot
            $text = 'Steam работает: ' + $desc
            $level = 'Info'
            $frac = 0
        }
        'IdleWait' {
            $text = 'Загрузок и установок при программе пока не было — ждём начала.'
            $level = 'Muted'
            $frac = 0
        }
        'Quiet' {
            $limit = [math]::Max(1, [int]$script:WaitState.QuietLimit)
            $q = [int]$script:WaitState.QuietCount
            $leftMin = [math]::Max(0, $limit - $q) * [math]::Max(1, [int]$script:WaitState.CheckSeconds) / 60
            $text = ('Активных загрузок нет: {0} из {1}. До решения ~{2:N0} мин.' -f $q, $limit, $leftMin)
            $level = 'Info'
            $frac = $q / $limit
        }
        'Hold' {
            $last = @($Step.Messages) | Select-Object -Last 1
            $text = $last.Text -replace '^\[[0-9:]+\]\s*', ''
            $level = $last.Level
            $frac = 0
        }
        'Ready' {
            $text = 'Всё скачано и установлено.'
            $level = 'Good'
            $frac = 1
        }
        'NoSteam' {
            $text = 'Steam не запущен.'
            $level = 'Warn'
            $frac = 0
        }
    }
    if ($script:WaitTest) { $text = 'Тест · ' + $text }
    $script:WaitStatusLabel.Text = $text
    $script:WaitStatusLabel.ForeColor = Get-StatusColor $level
    $script:WaitProgress.Value = [double]$frac
}

function Invoke-GuiWaitTick {
    if ($script:GuiGate.Cancelled) { return }
    $step = Invoke-WaitStep -State $script:WaitState -Info $script:WaitInfo -Watched $script:WaitWatched -SizeCache $script:WaitSizeCache
    Append-GuiLog -Messages $step.Messages
    Update-GuiWaitStatus -Step $step
    switch ($step.Action) {
        'NoSteam' {
            Stop-GuiTimers
            Show-GuiMenu -Message 'Steam не запущен — ожидание остановлено, ПК не выключаю.' -MessageLevel 'Warn'
            return
        }
        'Ready' {
            Stop-GuiTimers
            if ($script:WaitTest) {
                Start-GuiCountdown -TestMode $true
            } else {
                $ok = Invoke-GuiCloseSteam
                if (-not $ok) { return }
                Start-GuiCountdown -TestMode $false
            }
            return
        }
    }
    $script:GuiNextCheck = [DateTime]::UtcNow.AddSeconds([math]::Max(1, [int]$script:CheckSeconds))
}

function Invoke-GuiWaitTimerTick {
    if ($script:GuiGate.Cancelled) { return }
    if ([DateTime]::UtcNow -lt $script:GuiNextCheck) { return }
    Invoke-GuiWaitTick
}

function Show-GuiWaitingScreen {
    Clear-GuiScreen
    $form = $script:Form
    $t = $script:Theme
    $W = Get-S 440
    $H = Get-S 430
    $form.ClientSize = New-Object System.Drawing.Size($W, $H)
    Set-RoundRegion -Control $form -Radius (Get-S 14)
    Center-GuiForm
    $pad = Get-S 22
    $cw = $W - 2 * $pad
    Add-GuiHeader | Out-Null

    $heading = if ($script:WaitTest) { 'Тест: ждём окончания загрузки Steam…' } else { 'Ждём окончания загрузки Steam…' }
    $hl = New-UiLabel -Text $heading -Size 13 -Style Bold -Color $t.Text `
        -X $pad -Y (Get-S 70) -W $cw -H (Get-S 32)
    $form.Controls.Add($hl)

    $script:WaitStatusLabel = New-UiLabel -Text 'Проверяю состояние Steam…' -Size 10 -Color $t.Muted `
        -X $pad -Y (Get-S 104) -W $cw -H (Get-S 44) -Align 'TopLeft'
    $form.Controls.Add($script:WaitStatusLabel)

    $bar = New-Object SteamShutdownUi.UiProgress
    $bar.Location = New-Object System.Drawing.Point($pad, (Get-S 154))
    $bar.Size = New-Object System.Drawing.Size($cw, (Get-S 10))
    $bar.TrackColor = $t.Track
    $bar.FillColor = $t.Accent
    $bar.Value = 0
    $form.Controls.Add($bar)
    $script:WaitProgress = $bar

    $logH = Get-S 164
    $logPanel = New-Object System.Windows.Forms.Panel
    $logPanel.Location = New-Object System.Drawing.Point($pad, (Get-S 178))
    $logPanel.Size = New-Object System.Drawing.Size($cw, $logH)
    $logPanel.BackColor = $t.Surface
    $form.Controls.Add($logPanel)
    Set-RoundRegion -Control $logPanel -Radius (Get-S 10)

    $log = New-Object System.Windows.Forms.TextBox
    $log.Multiline = $true
    $log.ReadOnly = $true
    $log.BorderStyle = [System.Windows.Forms.BorderStyle]::None
    $log.BackColor = $t.Surface
    $log.ForeColor = $t.Text
    $log.Font = New-Object System.Drawing.Font('Segoe UI', 9)
    $log.Location = New-Object System.Drawing.Point((Get-S 12), (Get-S 10))
    $log.Size = New-Object System.Drawing.Size(($cw - (Get-S 24) - (Get-S 14)), ($logH - (Get-S 20)))
    $log.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
    $log.TabStop = $false
    $logPanel.Controls.Add($log)
    $script:WaitLog = $log

    $btn = New-UiButton -Title 'Остановить' -X $pad -Y (Get-S 364) -W $cw -H (Get-S 44)
    $btn.Add_Click({ Stop-GuiWaiting })
    $form.Controls.Add($btn)

    $script:WaitTimer = New-Object System.Windows.Forms.Timer
    $script:WaitTimer.Interval = 100
    $script:WaitTimer.Add_Tick({ Invoke-GuiWaitTimerTick })
    $script:WaitTimer.Start()
}

function Start-GuiWaiting {
    param([bool]$TestMode = $false)
    $script:WaitTest = $TestMode
    $script:GuiGate = [pscustomobject]@{ Cancelled = $false }
    $script:WaitWatched = @{}
    $script:WaitSizeCache = @{}
    try { $script:WaitInfo = Get-SteamInfo }
    catch {
        Write-ErrorLog -Text ('Не удалось найти Steam: ' + $_.Exception.Message)
        Show-GuiMenu -Message ('Ошибка: ' + $_.Exception.Message) -MessageLevel 'Error'
        return
    }
    $limit = [int][math]::Ceiling(($script:QuietMinutes * 60) / $script:CheckSeconds)
    $script:WaitState = [pscustomobject]@{
        SawActivity  = $false
        QuietCount   = 0
        QuietLimit   = [math]::Max(1, $limit)
        CheckSeconds = [math]::Max(1, [int]$script:CheckSeconds)
        AllowIdle    = $script:OptAllowIdle
    }
    Show-GuiWaitingScreen
    Invoke-GuiWaitTick
}
function Complete-GuiCountdown {
    if ($script:CountdownTest) {
        Show-GuiMenu -Message 'Тест завершён: ПК не выключаю.' -MessageLevel 'Good'
        return
    }
    $blocked = {
        $disposed = ($null -eq $script:Form) -or $script:Form.IsDisposed
        return (Test-ShutdownBlocked -Countdown $script:Countdown -Gate $script:GuiGate -FormDisposed $disposed)
    }
    if (& $blocked) { return }
    if ($script:CountdownLabel -and -not $script:CountdownLabel.IsDisposed) { $script:CountdownLabel.Text = 'Выключаю…' }
    if ($script:CountdownBar -and -not $script:CountdownBar.IsDisposed) { $script:CountdownBar.Value = 0 }
    [System.Windows.Forms.Application]::DoEvents()
    # Даём надписи отрисоваться, но на каждом шаге проверяем отмену и закрытие
    # окна: клик «Отменить выключение» или крестик здесь отменяют вызов.
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($watch.ElapsedMilliseconds -lt 350) {
        if (& $blocked) { return }
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 25
    }
    # Разбираем накопившиеся сообщения ещё раз и проверяем перед самой командой.
    [System.Windows.Forms.Application]::DoEvents()
    if (& $blocked) { return }
    if ($null -eq $script:Form -or $script:Form.IsDisposed) { return }
    $script:Form.Visible = $false
    $res = Invoke-ShutdownNow -Force:$script:OptForce
    if ($res.Ok) {
        if ($script:Form -and -not $script:Form.IsDisposed) { $script:Form.Close() }
        return
    }
    if ($null -eq $script:Form -or $script:Form.IsDisposed) { return }
    $script:Form.Visible = $true
    Write-ErrorLog -Text ('Не удалось выключить (код {0}): {1}' -f $res.Code, $res.Error)
    Show-GuiMenu -Message ('Не удалось выключить (код {0}): {1}. ПК не выключен.' -f $res.Code, $res.Error) -MessageLevel 'Error'
}

function Invoke-GuiCountdownTick {
    if (-not $script:Countdown) { return }
    if ($script:Countdown.Cancelled) { return }
    $left = Get-CountdownRemaining -Countdown $script:Countdown
    if ($script:CountdownLabel -and -not $script:CountdownLabel.IsDisposed) {
        $script:CountdownLabel.Text = Get-CountdownText -Seconds $left
    }
    if ($script:CountdownBar -and -not $script:CountdownBar.IsDisposed) {
        $frac = 0
        if ($script:Countdown.TotalSeconds -gt 0) { $frac = $left / $script:Countdown.TotalSeconds }
        $script:CountdownBar.Value = [double]$frac
    }
    if (Test-CountdownExpired -Countdown $script:Countdown) {
        Stop-GuiTimers
        Complete-GuiCountdown
    }
}

function Stop-GuiCountdown {
    Stop-GuiTimers
    if ($script:Countdown) { Stop-Countdown -Countdown $script:Countdown }
    if ($script:CountdownTest) {
        Show-GuiMenu -Message 'Тест остановлен.' -MessageLevel 'Muted'
    } else {
        Show-GuiMenu -Message 'Выключение отменено.' -MessageLevel 'Muted'
    }
}

function Start-GuiCountdown {
    param([bool]$TestMode = $false)
    $script:CountdownTest = $TestMode
    $script:Countdown = New-CountdownState -Seconds ([int]$script:ShutdownDelay)
    Clear-GuiScreen
    $form = $script:Form
    $t = $script:Theme
    $W = Get-S 440
    $H = Get-S 340
    $form.ClientSize = New-Object System.Drawing.Size($W, $H)
    Set-RoundRegion -Control $form -Radius (Get-S 14)
    Center-GuiForm
    $pad = Get-S 22
    $cw = $W - 2 * $pad
    Add-GuiHeader | Out-Null

    $titleText = if ($TestMode) { 'ТЕСТ: обратный отсчёт до выключения' } else { 'Компьютер выключится через' }
    $title = New-UiLabel -Text $titleText -Size 11 -Style Bold -Color $t.Muted `
        -X $pad -Y (Get-S 72) -W $cw -H (Get-S 24) -Align 'MiddleCenter'
    $form.Controls.Add($title)

    $script:CountdownLabel = New-UiLabel -Text (Get-CountdownText -Seconds $script:ShutdownDelay) `
        -Size 44 -Style Bold -Color $t.Text -X $pad -Y (Get-S 98) -W $cw -H (Get-S 74) -Align 'MiddleCenter'
    $form.Controls.Add($script:CountdownLabel)

    $bar = New-Object SteamShutdownUi.UiProgress
    $bar.Location = New-Object System.Drawing.Point($pad, (Get-S 184))
    $bar.Size = New-Object System.Drawing.Size($cw, (Get-S 12))
    $bar.TrackColor = $t.Track
    $bar.FillColor = $t.Accent
    $bar.Value = 1.0
    $form.Controls.Add($bar)
    $script:CountdownBar = $bar

    $btnTitle = if ($TestMode) { 'Остановить тест' } else { 'Отменить выключение' }
    $btn = New-UiButton -Title $btnTitle -Primary (-not $TestMode) -X $pad -Y (Get-S 214) -W $cw -H (Get-S 48)
    $btn.Add_Click({ Stop-GuiCountdown })
    $form.Controls.Add($btn)

    $hintText = if ($TestMode) {
        'Это тест: ПК не выключится. Закрытие окна тоже отменяет тест.'
    } else {
        'Закрытие окна тоже отменяет выключение.'
    }
    $hint = New-UiLabel -Text $hintText -Size 9 -Color $t.Muted `
        -X $pad -Y (Get-S 272) -W $cw -H (Get-S 38) -Align 'TopLeft'
    $form.Controls.Add($hint)

    $script:CountdownTimer = New-Object System.Windows.Forms.Timer
    $script:CountdownTimer.Interval = 100
    $script:CountdownTimer.Add_Tick({ Invoke-GuiCountdownTick })
    $script:CountdownTimer.Start()
    $form.ActiveControl = $btn
    Invoke-GuiCountdownTick
}

function Show-GuiCheck {
    Clear-GuiScreen
    $form = $script:Form
    $t = $script:Theme
    $W = Get-S 440
    $H = Get-S 440
    $form.ClientSize = New-Object System.Drawing.Size($W, $H)
    Set-RoundRegion -Control $form -Radius (Get-S 14)
    Center-GuiForm
    $pad = Get-S 22
    $cw = $W - 2 * $pad
    Add-GuiHeader | Out-Null

    $title = New-UiLabel -Text 'Проверка сейчас' -Size 14 -Style Bold -Color $t.Text `
        -X $pad -Y (Get-S 68) -W $cw -H (Get-S 28)
    $form.Controls.Add($title)

    $lines = @()
    try {
        $info = Get-SteamInfo
        $snap = Get-SteamSnapshot -Info $info -Watched @{} -SizeCache @{}
        foreach ($e in @($snap.Errors)) { Write-ErrorLog -Text ('Ошибка проверки: ' + $e) }
        $lines = @(Get-CheckReportLines -Info $info -Snapshot $snap -AllowIdle $script:OptAllowIdle)
    } catch {
        Write-ErrorLog -Text ('Ошибка проверки: ' + $_.Exception.Message)
        $lines = @('Ошибка: ' + $_.Exception.Message)
    }

    $boxH = Get-S 268
    $panel = New-Object System.Windows.Forms.Panel
    $panel.Location = New-Object System.Drawing.Point($pad, (Get-S 102))
    $panel.Size = New-Object System.Drawing.Size($cw, $boxH)
    $panel.BackColor = $t.Surface
    $form.Controls.Add($panel)
    Set-RoundRegion -Control $panel -Radius (Get-S 10)

    $box = New-Object System.Windows.Forms.TextBox
    $box.Multiline = $true
    $box.ReadOnly = $true
    $box.BorderStyle = [System.Windows.Forms.BorderStyle]::None
    $box.BackColor = $t.Surface
    $box.ForeColor = $t.Text
    $box.Font = New-Object System.Drawing.Font('Segoe UI', 9)
    $box.Location = New-Object System.Drawing.Point((Get-S 12), (Get-S 10))
    $box.Size = New-Object System.Drawing.Size(($cw - (Get-S 24) - (Get-S 14)), ($boxH - (Get-S 20)))
    $box.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
    $box.Text = ($lines -join "`r`n")
    $box.SelectionStart = 0
    $panel.Controls.Add($box)

    $btnY = Get-S 380
    $btnW = [int](($cw - (Get-S 10)) / 2)
    $btnBack = New-UiButton -Title 'В меню' -Primary $true -X $pad -Y $btnY -W $btnW -H (Get-S 44)
    $btnBack.Add_Click({ Show-GuiMenu })
    $form.Controls.Add($btnBack)

    $btnExit = New-UiButton -Title 'Выйти' -X ($pad + $btnW + (Get-S 10)) -Y $btnY -W ($cw - $btnW - (Get-S 10)) -H (Get-S 44)
    $btnExit.Add_Click({ $script:Form.Close() })
    $form.Controls.Add($btnExit)
    $form.ActiveControl = $btnBack
}

function Start-GuiApp {
    Initialize-GuiTypes
    [System.Windows.Forms.Application]::EnableVisualStyles()
    [System.Windows.Forms.Application]::SetCompatibleTextRenderingDefault($false)
    Initialize-Gui
    $script:GuiStartMode = 'Menu'
    if ($script:OptOnce) { $script:GuiStartMode = 'Check' }
    elseif ($script:OptTest) { $script:GuiStartMode = 'Test' }
    $script:Form.Add_Shown({
        switch ($script:GuiStartMode) {
            'Check' { Show-GuiCheck }
            'Test'  { Start-GuiWaiting -TestMode $true }
            default { Show-GuiMenu }
        }
    })
    [void][System.Windows.Forms.Application]::Run($script:Form)
}

# ---------------------- точка входа ----------------------
$script:ExitCode = 0
# У exe, собранного ps2exe с -noConsole, нет консоли (Write-Host в него не
# выводит). Консольный режим — это .cmd / powershell.exe; если exe запустили
# с -Console, открываем окно программы (с учётом -Test/-Once), а не молчим.
if ($Host.Name -eq 'PSRunspace-Host' -and $script:OptConsole -and [Environment]::UserInteractive) {
    $script:OptConsole = $false
}
if ($script:OptConsole -or -not [Environment]::UserInteractive) {
    $script:ExitCode = Start-ConsoleMode -TestMode $script:OptTest -OnceMode $script:OptOnce
} else {
    Start-GuiApp
}
exit $script:ExitCode
