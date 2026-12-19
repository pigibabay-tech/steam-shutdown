# Pester-тесты ядра steam-shutdown.
# Запуск (Windows PowerShell 5.1, встроенный Pester):
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Invoke-Pester -Script .\tests\SteamShutdown.Tests.ps1"

$testDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$cmdPath = Join-Path $testDir '..\src\steam-shutdown.cmd'
$source = [IO.File]::ReadAllText($cmdPath, [Text.Encoding]::UTF8)
$marker = '#:PSMAIN'
$ps = $source.Substring($source.LastIndexOf($marker) + $marker.Length)
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseInput($ps, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count -gt 0) {
    throw ('Ошибки синтаксиса в steam-shutdown.cmd: ' + (($parseErrors | ForEach-Object { $_.Message }) -join '; '))
}
$functions = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)
foreach ($fn in $functions) {
    Invoke-Expression $fn.Extent.Text
}

$script:TestRoot = Join-Path $env:TEMP 'opencode\steam-shutdown-tests'
if (-not (Test-Path -LiteralPath $script:TestRoot)) {
    New-Item -ItemType Directory -Path $script:TestRoot -Force | Out-Null
}
# журнал ошибок во время тестов пишем во временную папку, а не в LOCALAPPDATA
$script:ErrorLogPath = Join-Path $script:TestRoot 'errors.log'

function New-FakeLibrary {
    param([string]$Name, [hashtable]$Manifests = @{}, [string[]]$PartialIds = @())
    $lib = Join-Path $script:TestRoot ($Name + '-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $lib -Force | Out-Null
    foreach ($id in $Manifests.Keys) {
        $content = $Manifests[$id]
        [IO.File]::WriteAllText((Join-Path $lib ("appmanifest_{0}.acf" -f $id)), $content)
    }
    if ($PartialIds.Count -gt 0) {
        $dl = Join-Path $lib 'downloading'
        foreach ($id in $PartialIds) {
            $d = Join-Path $dl $id
            New-Item -ItemType Directory -Path $d -Force | Out-Null
            [IO.File]::WriteAllText((Join-Path $d 'chunk.bin'), 'data')
        }
    }
    return $lib
}

function Remove-FakeLibrary {
    param([string]$Path)
    if ($Path -and (Test-Path -LiteralPath $Path)) {
        Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Describe 'ConvertFrom-AppManifestText' {
    It 'разбирает StateFlags и name' {
        $r = ConvertFrom-AppManifestText -Text '"name" "Test Game" "StateFlags" "4"'
        $r.Ok | Should Be $true
        $r.Flags | Should Be 4
        $r.Name | Should Be 'Test Game'
    }
    It 'пустой текст — ошибка' {
        $r = ConvertFrom-AppManifestText -Text '   '
        $r.Ok | Should Be $false
        $r.Error | Should Match 'пустой'
    }
    It 'нет StateFlags — ошибка' {
        $r = ConvertFrom-AppManifestText -Text '"name" "Test Game"'
        $r.Ok | Should Be $false
        $r.Error | Should Match 'StateFlags'
    }
}

Describe 'Флаги состояния' {
    It 'установленная игра без обновлений не активна' {
        Test-ActiveFlags 4 | Should Be $false
        Test-DeferredFlags 4 | Should Be $false
    }
    It 'активный бит означает работу' {
        Test-ActiveFlags 0x104 | Should Be $true
    }
    It 'пауза у неустановленной игры — незавершённая установка' {
        Test-ActiveFlags 0x202 | Should Be $true
    }
    It 'отложенное обновление (512+4+2) не активно, но отложено' {
        Test-ActiveFlags 518 | Should Be $false
        Test-DeferredFlags 518 | Should Be $true
    }
    It 'пауза у установленной игры без бита 2 (516) — не активна и не отложена' {
        Test-ActiveFlags 516 | Should Be $false
        Test-DeferredFlags 516 | Should Be $false
    }
    It 'бит 0x400 входит в активные (1026 считается работой — безопасное ожидание)' {
        Test-ActiveFlags 1026 | Should Be $true
    }
}

Describe 'Get-FinalVerdict' {
    It 'установлено и актуально — готово' {
        $v = Get-FinalVerdict -Flags 4 -HasDownloadingData $false
        $v.Ready | Should Be $true
    }
    It 'активная загрузка — не готово' {
        $v = Get-FinalVerdict -Flags 0x104 -HasDownloadingData $false
        $v.Ready | Should Be $false
        $v.Reason | Should Match 'загрузка'
    }
    It 'не установлено — не готово' {
        $v = Get-FinalVerdict -Flags 2 -HasDownloadingData $false
        $v.Ready | Should Be $false
        $v.Reason | Should Match 'не установлена'
    }
    It 'обновление на паузе — не готово' {
        $v = Get-FinalVerdict -Flags 518 -HasDownloadingData $false
        $v.Ready | Should Be $false
        $v.Reason | Should Match 'паузе'
    }
    It 'пауза без бита 2 (516) — не готово' {
        $v = Get-FinalVerdict -Flags 516 -HasDownloadingData $false
        $v.Ready | Should Be $false
        $v.Reason | Should Match 'паузе'
    }
    It '1026 (активный бит 0x400 + 0x2) — не готово' {
        $v = Get-FinalVerdict -Flags 1026 -HasDownloadingData $false
        $v.Ready | Should Be $false
        $v.Reason | Should Match 'загрузка'
    }
    It 'обновление не завершено — не готово' {
        $v = Get-FinalVerdict -Flags 6 -HasDownloadingData $false
        $v.Ready | Should Be $false
        $v.Reason | Should Match 'не завершено'
    }
    It 'остались файлы в downloading — не готово (dlEmpty не доказательство)' {
        $v = Get-FinalVerdict -Flags 4 -HasDownloadingData $true
        $v.Ready | Should Be $false
        $v.Reason | Should Match 'папке загрузки'
    }
}

Describe 'Get-ShutdownArguments' {
    It 'обычный вызов — без /f и с /t 0' {
        (Get-ShutdownArguments -Seconds 0) -join ' ' | Should Be '/s /t 0'
    }
    It 'с -Force — добавляет /f' {
        (Get-ShutdownArguments -Seconds 0 -Force) -join ' ' | Should Be '/s /t 0 /f'
    }
}

Describe 'Обратный отсчёт и отмена' {
    $now = [DateTime]::UtcNow
    It 'остаток времени уменьшается' {
        $cd = New-CountdownState -Seconds 10 -NowUtc $now
        [double](Get-CountdownRemaining -Countdown $cd -NowUtc $now) | Should Be 10
        [double](Get-CountdownRemaining -Countdown $cd -NowUtc $now.AddSeconds(4)) | Should Be 6
    }
    It 'по истечении времени — истёк' {
        $cd = New-CountdownState -Seconds 10 -NowUtc $now
        Test-CountdownExpired -Countdown $cd -NowUtc $now.AddSeconds(9) | Should Be $false
        Test-CountdownExpired -Countdown $cd -NowUtc $now.AddSeconds(10) | Should Be $true
    }
    It 'отмена останавливает отсчёт и не даёт истечь' {
        $cd = New-CountdownState -Seconds 10 -NowUtc $now
        Stop-Countdown -Countdown $cd
        [double](Get-CountdownRemaining -Countdown $cd -NowUtc $now) | Should Be 0
        Test-CountdownExpired -Countdown $cd -NowUtc $now.AddSeconds(100) | Should Be $false
    }
    It 'формат MM:SS' {
        Get-CountdownText -Seconds 120 | Should Be '02:00'
        Get-CountdownText -Seconds 0 | Should Be '00:00'
        Get-CountdownText -Seconds 59 | Should Be '00:59'
        Get-CountdownText -Seconds 0.2 | Should Be '00:01'
    }
}

Describe 'Защита от выключения после отмены' {
    It 'активный отсчёт и открытое окно не блокируют' {
        $cd = New-CountdownState -Seconds 10
        $gate = [pscustomobject]@{ Cancelled = $false }
        Test-ShutdownBlocked -Countdown $cd -Gate $gate -FormDisposed $false | Should Be $false
    }
    It 'отменённый отсчёт блокирует выключение' {
        $cd = New-CountdownState -Seconds 10
        Stop-Countdown -Countdown $cd
        Test-ShutdownBlocked -Countdown $cd -Gate ([pscustomobject]@{ Cancelled = $false }) -FormDisposed $false | Should Be $true
    }
    It 'отменённый гейт (закрытие окна) блокирует выключение' {
        $cd = New-CountdownState -Seconds 10
        Test-ShutdownBlocked -Countdown $cd -Gate ([pscustomobject]@{ Cancelled = $true }) -FormDisposed $false | Should Be $true
    }
    It 'закрытое окно или отсутствие состояния блокирует выключение' {
        $cd = New-CountdownState -Seconds 10
        Test-ShutdownBlocked -Countdown $cd -Gate $null -FormDisposed $true | Should Be $true
        Test-ShutdownBlocked -Countdown $null -Gate $null -FormDisposed $false | Should Be $true
    }
}

Describe 'Кэш размера папки загрузки' {
    It 'повторно не считает папку до истечения срока и пересчитывает после' {
        $dir = Join-Path $script:TestRoot ('size-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        try {
            [IO.File]::WriteAllText((Join-Path $dir 'a.bin'), ('x' * 100))
            $cache = @{}
            $now = [DateTime]::Now
            $s1 = Get-CachedDirSize -Path $dir -Cache $cache -MaxAgeSeconds 120 -Now $now
            $s1 | Should Be 100
            [IO.File]::WriteAllText((Join-Path $dir 'b.bin'), ('y' * 50))
            $s2 = Get-CachedDirSize -Path $dir -Cache $cache -MaxAgeSeconds 120 -Now $now.AddSeconds(60)
            $s2 | Should Be 100
            $s3 = Get-CachedDirSize -Path $dir -Cache $cache -MaxAgeSeconds 120 -Now $now.AddSeconds(121)
            $s3 | Should Be 150
        } finally {
            Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

Describe 'Get-SteamSnapshot и Test-WatchedReady' {
    It 'находит активную загрузку и запоминает игру' {
        # 260 = 0x104: установлена (4) + идёт загрузка (0x100)
        $lib = New-FakeLibrary -Name 'busy' -Manifests @{ '10' = '"name" "Game A" "StateFlags" "260"' }
        try {
            $info = [pscustomobject]@{ Exe = 'C:\fake\steam.exe'; Libraries = @($lib) }
            $watched = @{}
            $snap = Get-SteamSnapshot -Info $info -Watched $watched -SizeCache @{} -SkipProcessCheck -SkipSizes
            $snap.Errors.Count | Should Be 0
            $snap.BusyApps.Count | Should Be 1
            $watched.ContainsKey('10') | Should Be $true
        } finally { Remove-FakeLibrary $lib }
    }
    It 'недокачанные файлы в downloading тоже считаются активностью' {
        $lib = New-FakeLibrary -Name 'partial' -PartialIds @('20')
        try {
            $info = [pscustomobject]@{ Exe = 'C:\fake\steam.exe'; Libraries = @($lib) }
            $watched = @{}
            $snap = Get-SteamSnapshot -Info $info -Watched $watched -SizeCache @{} -SkipProcessCheck -SkipSizes
            $snap.Errors.Count | Should Be 0
            $snap.Partials.Count | Should Be 1
            $watched.ContainsKey('20') | Should Be $true
        } finally { Remove-FakeLibrary $lib }
    }
    It 'читает кириллицу в названии манифеста (UTF-8 без BOM)' {
        $lib = New-FakeLibrary -Name 'cyr' -Manifests @{ '11' = '"name" "Тестовая игра" "StateFlags" "260"' }
        try {
            $info = [pscustomobject]@{ Exe = 'C:\fake\steam.exe'; Libraries = @($lib) }
            $snap = Get-SteamSnapshot -Info $info -Watched @{} -SizeCache @{} -SkipProcessCheck -SkipSizes
            $snap.Errors.Count | Should Be 0
            $snap.BusyApps.Count | Should Be 1
            $snap.BusyApps[0].Name | Should Be 'Тестовая игра'
        } finally { Remove-FakeLibrary $lib }
    }
    It 'повреждённый манифест — ошибка чтения (fail-closed)' {
        $lib = New-FakeLibrary -Name 'bad' -Manifests @{ '30' = '"name" "Broken"' }
        try {
            $info = [pscustomobject]@{ Exe = 'C:\fake\steam.exe'; Libraries = @($lib) }
            $snap = Get-SteamSnapshot -Info $info -Watched @{} -SizeCache @{} -SkipProcessCheck -SkipSizes
            ($snap.Errors.Count -ge 1) | Should Be $true
        } finally { Remove-FakeLibrary $lib }
    }
    It 'недоступная библиотека — ошибка (fail-closed)' {
        $missing = Join-Path $script:TestRoot ('missing-' + [guid]::NewGuid().ToString('N'))
        $info = [pscustomobject]@{ Exe = 'C:\fake\steam.exe'; Libraries = @($missing) }
        $snap = Get-SteamSnapshot -Info $info -Watched @{} -SizeCache @{} -SkipProcessCheck -SkipSizes
        ($snap.Errors.Count -ge 1) | Should Be $true
        ($snap.Errors -join ' ') | Should Match 'недоступна'
    }
    It 'завершённая установка — готово' {
        $lib = New-FakeLibrary -Name 'ready' -Manifests @{ '40' = '"name" "Done" "StateFlags" "4"' }
        try {
            $info = [pscustomobject]@{ Exe = 'C:\fake\steam.exe'; Libraries = @($lib) }
            $res = Test-WatchedReady -Info $info -Watched @{ '40' = 'Done' }
            $res.Ready | Should Be $true
        } finally { Remove-FakeLibrary $lib }
    }
    It 'пропавший манифест у наблюдавшейся игры — не готово' {
        $lib = New-FakeLibrary -Name 'gone'
        try {
            $info = [pscustomobject]@{ Exe = 'C:\fake\steam.exe'; Libraries = @($lib) }
            $res = Test-WatchedReady -Info $info -Watched @{ '50' = 'Gone' }
            $res.Ready | Should Be $false
            $res.NotReady.Count | Should Be 1
            $res.NotReady[0].Reason | Should Match 'не найден'
        } finally { Remove-FakeLibrary $lib }
    }
    It 'остатки в downloading для наблюдавшейся игры — не готово' {
        $lib = New-FakeLibrary -Name 'dlleft' -Manifests @{ '60' = '"name" "Left" "StateFlags" "4"' } -PartialIds @('60')
        try {
            $info = [pscustomobject]@{ Exe = 'C:\fake\steam.exe'; Libraries = @($lib) }
            $res = Test-WatchedReady -Info $info -Watched @{ '60' = 'Left' }
            $res.Ready | Should Be $false
            $res.NotReady[0].Reason | Should Match 'папке загрузки'
        } finally { Remove-FakeLibrary $lib }
    }
}

Describe 'Журнал ошибок' {
    It 'пишет строку с уровнем и текстом' {
        $log = Join-Path $script:TestRoot ('log-' + [guid]::NewGuid().ToString('N') + '.txt')
        $old = $script:ErrorLogPath
        $script:ErrorLogPath = $log
        try {
            Write-ErrorLog -Text 'Тестовая ошибка'
            Test-Path -LiteralPath $log | Should Be $true
            $text = Get-Content -LiteralPath $log -Raw -Encoding UTF8
            $text | Should Match '\[Error\]'
            $text | Should Match 'Тестовая ошибка'
        } finally {
            $script:ErrorLogPath = $old
        }
    }
    It 'не падает, если файл журнала недоступен' {
        $old = $script:ErrorLogPath
        $script:ErrorLogPath = 'C:\bad<>path\errors.log'
        try {
            { Write-ErrorLog -Text 'Некуда писать' } | Should Not Throw
        } finally {
            $script:ErrorLogPath = $old
        }
    }
    It 'ошибка чтения в Invoke-WaitStep попадает в журнал' {
        $log = Join-Path $script:TestRoot ('waitlog-' + [guid]::NewGuid().ToString('N') + '.txt')
        $old = $script:ErrorLogPath
        $script:ErrorLogPath = $log
        $lib = New-FakeLibrary -Name 'brokenlog' -Manifests @{ '74' = '"name" "Broken"' }
        try {
            $info = [pscustomobject]@{ Exe = 'C:\fake\steam.exe'; Libraries = @($lib) }
            $state = [pscustomobject]@{ SawActivity = $true; QuietCount = 0; QuietLimit = 2; CheckSeconds = 30; AllowIdle = $false }
            [void](Invoke-WaitStep -State $state -Info $info -Watched @{} -SizeCache @{} -SkipProcessCheck)
            $text = Get-Content -LiteralPath $log -Raw -Encoding UTF8
            $text | Should Match 'Состояние Steam определить не удалось'
        } finally {
            $script:ErrorLogPath = $old
            Remove-FakeLibrary $lib
        }
    }
}

Describe 'Invoke-WaitStep: переходы ожидания' {
    It 'без активности не начинает отсчёт тишины' {
        $lib = New-FakeLibrary -Name 'idle' -Manifests @{ '70' = '"name" "Idle" "StateFlags" "4"' }
        try {
            $info = [pscustomobject]@{ Exe = 'C:\fake\steam.exe'; Libraries = @($lib) }
            $state = [pscustomobject]@{ SawActivity = $false; QuietCount = 0; QuietLimit = 2; CheckSeconds = 30; AllowIdle = $false }
            $step = Invoke-WaitStep -State $state -Info $info -Watched @{} -SizeCache @{} -SkipProcessCheck
            $step.Action | Should Be 'IdleWait'
            $state.QuietCount | Should Be 0
        } finally { Remove-FakeLibrary $lib }
    }
    It 'после увиденной активности тишина приводит к Ready' {
        $lib = New-FakeLibrary -Name 'ready2' -Manifests @{ '71' = '"name" "Ready" "StateFlags" "4"' }
        try {
            $info = [pscustomobject]@{ Exe = 'C:\fake\steam.exe'; Libraries = @($lib) }
            $state = [pscustomobject]@{ SawActivity = $true; QuietCount = 1; QuietLimit = 2; CheckSeconds = 30; AllowIdle = $false }
            $watched = @{ '71' = 'Ready' }
            $step = Invoke-WaitStep -State $state -Info $info -Watched $watched -SizeCache @{} -SkipProcessCheck
            $step.Action | Should Be 'Ready'
        } finally { Remove-FakeLibrary $lib }
    }
    It 'незавершённое обновление — Hold, отсчёт сбрасывается' {
        $lib = New-FakeLibrary -Name 'pending' -Manifests @{ '72' = '"name" "Pending" "StateFlags" "6"' }
        try {
            $info = [pscustomobject]@{ Exe = 'C:\fake\steam.exe'; Libraries = @($lib) }
            $state = [pscustomobject]@{ SawActivity = $true; QuietCount = 1; QuietLimit = 2; CheckSeconds = 30; AllowIdle = $false }
            $watched = @{ '72' = 'Pending' }
            $step = Invoke-WaitStep -State $state -Info $info -Watched $watched -SizeCache @{} -SkipProcessCheck
            $step.Action | Should Be 'Hold'
            $state.QuietCount | Should Be 0
        } finally { Remove-FakeLibrary $lib }
    }
    It 'ошибка чтения манифеста — Hold, не выключаем' {
        $lib = New-FakeLibrary -Name 'broken2' -Manifests @{ '73' = '"name" "Broken"' }
        try {
            $info = [pscustomobject]@{ Exe = 'C:\fake\steam.exe'; Libraries = @($lib) }
            $state = [pscustomobject]@{ SawActivity = $true; QuietCount = 0; QuietLimit = 2; CheckSeconds = 30; AllowIdle = $false }
            $step = Invoke-WaitStep -State $state -Info $info -Watched @{} -SizeCache @{} -SkipProcessCheck
            $step.Action | Should Be 'Hold'
            $state.QuietCount | Should Be 0
        } finally { Remove-FakeLibrary $lib }
    }
    It 'с -AllowIdle отсчёт тишины идёт без увиденной активности' {
        $lib = New-FakeLibrary -Name 'allowidle' -Manifests @{ '75' = '"name" "Idle" "StateFlags" "4"' }
        try {
            $info = [pscustomobject]@{ Exe = 'C:\fake\steam.exe'; Libraries = @($lib) }
            $state = [pscustomobject]@{ SawActivity = $false; QuietCount = 0; QuietLimit = 2; CheckSeconds = 30; AllowIdle = $true }
            $step = Invoke-WaitStep -State $state -Info $info -Watched @{} -SizeCache @{} -SkipProcessCheck
            $step.Action | Should Be 'Quiet'
            $state.QuietCount | Should Be 1
        } finally { Remove-FakeLibrary $lib }
    }
}

Describe 'Консольный запуск .cmd' {
    It 'понимает явный ключ -Console и не падает с дублем параметра' {
        $cmdFull = (Resolve-Path (Join-Path $testDir '..\src\steam-shutdown.cmd')).Path
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = 'cmd.exe'
        $psi.Arguments = '/c ""' + $cmdFull + '" -Console -Once < NUL"'
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $p = [System.Diagnostics.Process]::Start($psi)
        $out = $p.StandardOutput.ReadToEnd()
        $err = $p.StandardError.ReadToEnd()
        $finished = $p.WaitForExit(60000)
        if (-not $finished) { try { $p.Kill() } catch { } }
        $finished | Should Be $true
        $all = $out + "`n" + $err
        $all | Should Not Match 'ParameterAlreadyBound'
        if ($p.ExitCode -ne 0) { $all | Should Not Match '"Console"' }
    }
}

# убираем временные файлы тестов (только своя папка в %TEMP%\opencode)
if (Test-Path -LiteralPath $script:TestRoot) {
    Remove-Item -LiteralPath $script:TestRoot -Recurse -Force -ErrorAction SilentlyContinue
}
