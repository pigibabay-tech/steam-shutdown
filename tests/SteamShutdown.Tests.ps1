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
# значения по умолчанию из исходника (тесты извлекают только функции, не верхний код)
$script:AppVersion       = '1.1.0'
$script:QuietMinutes     = 5
$script:CheckSeconds     = 30
$script:ShutdownDelay    = 120
$script:CloseSteam       = $true
$script:OptTest          = $false
$script:OptOnce          = $false
$script:OptForce         = $false
$script:OptAllowIdle     = $false
$script:OptConsole       = $false
$script:StartProcessHook = $null
$script:SteamProcessHook = $null
$script:SteamInfoHook    = $null
$script:SkipExitKeyWait  = $false
$script:TestCalls        = $null
$script:TestTimer        = $null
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
    It 'нечисловое/отрицательное/hex/дробное значение StateFlags — ошибка' {
        foreach ($v in @('abc', '-5', '0x104', '1.5')) {
            $r = ConvertFrom-AppManifestText -Text ('"name" "X" "StateFlags" "' + $v + '"')
            $r.Ok | Should Be $false
        }
    }
    It 'переполнение StateFlags — ошибка, а не исключение' {
        $r = ConvertFrom-AppManifestText -Text '"name" "Huge" "StateFlags" "99999999999999999999"'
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
    It 'все активные биты маски считаются активностью (включая 0x2000/0x4000/0x8000/0x800000)' {
        foreach ($bit in @(0x100, 0x400, 0x800, 0x1000, 0x2000, 0x4000, 0x8000, 0x10000, 0x20000, 0x40000, 0x80000, 0x100000, 0x200000, 0x400000, 0x800000)) {
            Test-ActiveFlags -Flags ([int64](4 + $bit)) | Should Be $true
        }
    }
    It 'проверка целостности (0x4004 = 16388) — активность' {
        Test-ActiveFlags 16388 | Should Be $true
        $v = Get-FinalVerdict -Flags 16388 -HasDownloadingData $false
        $v.Ready | Should Be $false
        $v.Reason | Should Match 'загрузка'
    }
    It 'отсутствующие/повреждённые файлы игры (0x20/0x80) — не готово' {
        $v1 = Get-FinalVerdict -Flags 36 -HasDownloadingData $false
        $v1.Ready | Should Be $false
        $v1.Reason | Should Match 'файлы'
        $v2 = Get-FinalVerdict -Flags 132 -HasDownloadingData $false
        $v2.Ready | Should Be $false
        $v2.Reason | Should Match 'файлы'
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
    It 'на границе TTL (ровно MaxAgeSeconds) пересчитывает папку' {
        $dir = Join-Path $script:TestRoot ('size-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        try {
            [IO.File]::WriteAllText((Join-Path $dir 'a.bin'), ('x' * 100))
            $cache = @{}
            $now = [DateTime]::Now
            (Get-CachedDirSize -Path $dir -Cache $cache -MaxAgeSeconds 120 -Now $now) | Should Be 100
            [IO.File]::WriteAllText((Join-Path $dir 'b.bin'), ('y' * 50))
            (Get-CachedDirSize -Path $dir -Cache $cache -MaxAgeSeconds 120 -Now $now.AddSeconds(120)) | Should Be 150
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
    It 'переполнение StateFlags в снимке — ошибка, не активность' {
        $lib = New-FakeLibrary -Name 'overflow' -Manifests @{ '21' = '"name" "Huge" "StateFlags" "99999999999999999999"' }
        try {
            $info = [pscustomobject]@{ Exe = 'C:\fake\steam.exe'; Libraries = @($lib) }
            $snap = Get-SteamSnapshot -Info $info -Watched @{} -SizeCache @{} -SkipProcessCheck -SkipSizes
            ($snap.Errors.Count -ge 1) | Should Be $true
            ($snap.Errors -join ' ') | Should Match 'StateFlags'
            $snap.BusyApps.Count | Should Be 0
        } finally { Remove-FakeLibrary $lib }
    }
    It 'пустая папка downloading не считается активностью' {
        $lib = New-FakeLibrary -Name 'dl-empty' -Manifests @{ '22' = '"name" "Idle" "StateFlags" "4"' }
        New-Item -ItemType Directory -Path (Join-Path $lib 'downloading\77') -Force | Out-Null
        try {
            $info = [pscustomobject]@{ Exe = 'C:\fake\steam.exe'; Libraries = @($lib) }
            $watched = @{}
            $snap = Get-SteamSnapshot -Info $info -Watched $watched -SizeCache @{} -SkipProcessCheck -SkipSizes
            $snap.Partials.Count | Should Be 0
            $snap.BusyApps.Count | Should Be 0
            $watched.ContainsKey('77') | Should Be $false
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
    It 'проверка целостности (16388) у наблюдавшейся игры — не готово' {
        $lib = New-FakeLibrary -Name 'validating' -Manifests @{ '61' = '"name" "Check" "StateFlags" "16388"' }
        try {
            $info = [pscustomobject]@{ Exe = 'C:\fake\steam.exe'; Libraries = @($lib) }
            $res = Test-WatchedReady -Info $info -Watched @{ '61' = 'Check' }
            $res.Ready | Should Be $false
            $res.NotReady.Count | Should Be 1
        } finally { Remove-FakeLibrary $lib }
    }
    It 'недоступная библиотека (даже после найденного манифеста) — ошибка и не готово' {
        $lib = New-FakeLibrary -Name 'valid' -Manifests @{ '80' = '"name" "Done" "StateFlags" "4"' }
        $missing = Join-Path $script:TestRoot ('missing-' + [guid]::NewGuid().ToString('N'))
        try {
            $info = [pscustomobject]@{ Exe = 'C:\fake\steam.exe'; Libraries = @($lib, $missing) }
            $res = Test-WatchedReady -Info $info -Watched @{ '80' = 'Done' }
            $res.Ready | Should Be $false
            ($res.Errors -join ' ') | Should Match 'недоступна'
        } finally { Remove-FakeLibrary $lib }
    }
    It 'есть notReady без ошибок — не готово' {
        $lib = New-FakeLibrary -Name 'notready' -Manifests @{ '81' = '"name" "Pending" "StateFlags" "6"' }
        try {
            $info = [pscustomobject]@{ Exe = 'C:\fake\steam.exe'; Libraries = @($lib) }
            $res = Test-WatchedReady -Info $info -Watched @{ '81' = 'Pending' }
            $res.Ready | Should Be $false
            $res.Errors.Count | Should Be 0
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
    It 'ротация: большой журнал обрезается до последних строк' {
        $log = Join-Path $script:TestRoot ('rotate-' + [guid]::NewGuid().ToString('N') + '.txt')
        $old = $script:ErrorLogPath
        $script:ErrorLogPath = $log
        try {
            $lines = New-Object System.Collections.Generic.List[string]
            for ($i = 0; $i -lt 600; $i++) { $lines.Add(('старая строка {0} ' -f $i) + ('x' * 500)) }
            [IO.File]::WriteAllLines($log, [string[]]$lines, (New-Object Text.UTF8Encoding($false)))
            Write-ErrorLog -Text 'ПОСЛЕДНЯЯ МЕТКА'
            $all = @(Get-Content -LiteralPath $log -Encoding UTF8)
            ($all.Count -le 100) | Should Be $true
            ($all -join "`n") | Should Match 'ПОСЛЕДНЯЯ МЕТКА'
            ($all -join "`n") | Should Not Match 'старая строка 0 '
        } finally {
            $script:ErrorLogPath = $old
            Remove-Item -LiteralPath $log -Force -ErrorAction SilentlyContinue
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
    It 'Busy выставляет SawActivity и сбрасывает QuietCount' {
        $lib = New-FakeLibrary -Name 'busy-step' -Manifests @{ '90' = '"name" "Busy" "StateFlags" "260"' }
        try {
            $info = [pscustomobject]@{ Exe = 'C:\fake\steam.exe'; Libraries = @($lib) }
            $state = [pscustomobject]@{ SawActivity = $false; QuietCount = 5; QuietLimit = 10; CheckSeconds = 30; AllowIdle = $false }
            $step = Invoke-WaitStep -State $state -Info $info -Watched @{} -SizeCache @{} -SkipProcessCheck
            $step.Action | Should Be 'Busy'
            $state.SawActivity | Should Be $true
            $state.QuietCount | Should Be 0
        } finally { Remove-FakeLibrary $lib }
    }
    It 'новая активность после тишины сбрасывает QuietCount' {
        $lib = New-FakeLibrary -Name 'busy-reset' -Manifests @{ '96' = '"name" "Busy" "StateFlags" "260"' }
        try {
            $info = [pscustomobject]@{ Exe = 'C:\fake\steam.exe'; Libraries = @($lib) }
            $state = [pscustomobject]@{ SawActivity = $true; QuietCount = 7; QuietLimit = 10; CheckSeconds = 30; AllowIdle = $false }
            $step = Invoke-WaitStep -State $state -Info $info -Watched @{} -SizeCache @{} -SkipProcessCheck
            $step.Action | Should Be 'Busy'
            $state.QuietCount | Should Be 0
        } finally { Remove-FakeLibrary $lib }
    }
    It 'недокачанные файлы (Partials) — активность и Watched пополняется' {
        $lib = New-FakeLibrary -Name 'partial-step' -PartialIds @('91')
        try {
            $info = [pscustomobject]@{ Exe = 'C:\fake\steam.exe'; Libraries = @($lib) }
            $state = [pscustomobject]@{ SawActivity = $false; QuietCount = 0; QuietLimit = 10; CheckSeconds = 30; AllowIdle = $false }
            $watched = @{}
            $step = Invoke-WaitStep -State $state -Info $info -Watched $watched -SizeCache @{} -SkipProcessCheck
            $step.Action | Should Be 'Busy'
            $state.SawActivity | Should Be $true
            $watched.ContainsKey('91') | Should Be $true
        } finally { Remove-FakeLibrary $lib }
    }
    It 'пустая папка downloading не считается активностью в ожидании' {
        $lib = New-FakeLibrary -Name 'dl-empty-step' -Manifests @{ '92' = '"name" "Idle" "StateFlags" "4"' }
        New-Item -ItemType Directory -Path (Join-Path $lib 'downloading\93') -Force | Out-Null
        try {
            $info = [pscustomobject]@{ Exe = 'C:\fake\steam.exe'; Libraries = @($lib) }
            $state = [pscustomobject]@{ SawActivity = $false; QuietCount = 0; QuietLimit = 10; CheckSeconds = 30; AllowIdle = $false }
            $step = Invoke-WaitStep -State $state -Info $info -Watched @{} -SizeCache @{} -SkipProcessCheck
            $step.Action | Should Be 'IdleWait'
            $state.SawActivity | Should Be $false
        } finally { Remove-FakeLibrary $lib }
    }
    It 'ошибка финальной проверки — Hold, отсчёт сбрасывается' {
        $lib = New-FakeLibrary -Name 'final-err' -Manifests @{ '94' = '"name" "Done" "StateFlags" "4"' }
        $badDir = Join-Path $lib 'appmanifest_94.acf'
        Remove-Item -LiteralPath $badDir -Force
        New-Item -ItemType Directory -Path $badDir -Force | Out-Null
        try {
            $info = [pscustomobject]@{ Exe = 'C:\fake\steam.exe'; Libraries = @($lib) }
            $state = [pscustomobject]@{ SawActivity = $true; QuietCount = 1; QuietLimit = 2; CheckSeconds = 30; AllowIdle = $false }
            $step = Invoke-WaitStep -State $state -Info $info -Watched @{ '94' = 'Done' } -SizeCache @{} -SkipProcessCheck
            $step.Action | Should Be 'Hold'
            $state.QuietCount | Should Be 0
            $step.Final.Errors.Count | Should Be 1
            # именно ветка ошибок финальной проверки, а не «загрузка не завершена»
            @($step.Messages | Where-Object { $_.Text -match 'Ошибка проверки' }).Count | Should Be 1
            @($step.Messages | Where-Object { $_.Level -eq 'Error' }).Count | Should Be 1
        } finally { Remove-FakeLibrary $lib }
    }
    It 'без процесса Steam — NoSteam (через SteamProcessHook)' {
        $script:SteamProcessHook = { return $false }
        try {
            $info = [pscustomobject]@{ Exe = 'C:\fake\steam.exe'; Libraries = @() }
            $state = [pscustomobject]@{ SawActivity = $true; QuietCount = 0; QuietLimit = 2; CheckSeconds = 30; AllowIdle = $false }
            $step = Invoke-WaitStep -State $state -Info $info -Watched @{} -SizeCache @{}
            $step.Action | Should Be 'NoSteam'
        } finally { $script:SteamProcessHook = $null }
    }
    It 'процесс Steam проверяется в снимке (хук true/false)' {
        $info = [pscustomobject]@{ Exe = 'C:\fake\steam.exe'; Libraries = @() }
        $script:SteamProcessHook = { return $false }
        try {
            $snap = Get-SteamSnapshot -Info $info -Watched @{} -SizeCache @{} -SkipSizes
            $snap.Running | Should Be $false
        } finally { $script:SteamProcessHook = $null }
        $script:SteamProcessHook = { return $true }
        try {
            $snap = Get-SteamSnapshot -Info $info -Watched @{} -SizeCache @{} -SkipSizes
            $snap.Running | Should Be $true
        } finally { $script:SteamProcessHook = $null }
    }
    It 'переполнение StateFlags в ожидании с -AllowIdle — Hold' {
        $lib = New-FakeLibrary -Name 'overflow-step' -Manifests @{ '95' = '"name" "Huge" "StateFlags" "99999999999999999999"' }
        try {
            $info = [pscustomobject]@{ Exe = 'C:\fake\steam.exe'; Libraries = @($lib) }
            $state = [pscustomobject]@{ SawActivity = $false; QuietCount = 0; QuietLimit = 1; CheckSeconds = 30; AllowIdle = $true }
            $step = Invoke-WaitStep -State $state -Info $info -Watched @{} -SizeCache @{} -SkipProcessCheck
            $step.Action | Should Be 'Hold'
            $state.QuietCount | Should Be 0
        } finally { Remove-FakeLibrary $lib }
    }
}

Describe 'Resolve-SteamLibraries и libraryfolders.vdf' {
    It 'читает библиотеки, экранирование \\ и дубли без учёта регистра' {
        $root = Join-Path $script:TestRoot ('steam-' + [guid]::NewGuid().ToString('N'))
        $sa = Join-Path $root 'steamapps'
        New-Item -ItemType Directory -Path $sa -Force | Out-Null
        try {
            $rootEsc = $root -replace '\\', '\\'
            $vdfLines = @(
                '"libraryfolders"',
                '{',
                '    "0" { "path" "' + $rootEsc + '" }',
                '    "1" { "path" "C:\\ExampleLib\\Steam" }',
                '    "2" { "path" "C:/Steam Library" }',
                '    "3" { "path" "c:\\examplelib\\steam" }',
                '}'
            )
            [IO.File]::WriteAllLines((Join-Path $sa 'libraryfolders.vdf'), [string[]]$vdfLines, (New-Object Text.UTF8Encoding($false)))
            $info = Resolve-SteamLibraries -SteamPath $root
            $info.Path | Should Be $root
            $info.Exe | Should Be (Join-Path $root 'steam.exe')
            $libs = @($info.Libraries)
            # база совпала с путём из vdf, а C:\ExampleLib\Steam и c:\examplelib\steam — дубль по регистру
            $libs.Count | Should Be 3
            ($libs -contains (Join-Path $root 'steamapps')) | Should Be $true
            ($libs -contains 'C:\ExampleLib\Steam\steamapps') | Should Be $true
            ($libs -contains 'C:\Steam Library\steamapps') | Should Be $true
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It 'ошибка чтения libraryfolders.vdf — исключение (fail-closed)' {
        $root = Join-Path $script:TestRoot ('steam-' + [guid]::NewGuid().ToString('N'))
        $vdfDir = Join-Path $root 'steamapps\libraryfolders.vdf'
        New-Item -ItemType Directory -Path $vdfDir -Force | Out-Null
        try {
            { Resolve-SteamLibraries -SteamPath $root } | Should Throw
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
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
    It 'параллельные запуски -Once не конфликтуют и не оставляют временных файлов' {
        $cmdFull = (Resolve-Path (Join-Path $testDir '..\src\steam-shutdown.cmd')).Path
        $before = @(Get-ChildItem -LiteralPath $env:TEMP -Filter 'steam-shutdown-*' -ErrorAction SilentlyContinue).Count
        $procs = @()
        for ($i = 0; $i -lt 4; $i++) {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = 'cmd.exe'
            $psi.Arguments = '/c ""' + $cmdFull + '" -Once < NUL > NUL 2>&1"'
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $procs += [System.Diagnostics.Process]::Start($psi)
        }
        $codes = @()
        foreach ($p in $procs) {
            if (-not $p.WaitForExit(60000)) { try { $p.Kill() } catch { } }
            $codes += $p.ExitCode
        }
        $after = @(Get-ChildItem -LiteralPath $env:TEMP -Filter 'steam-shutdown-*' -ErrorAction SilentlyContinue).Count
        foreach ($c in $codes) { $c | Should Be 0 }
        $after | Should Be $before
    }
}

Describe 'Invoke-ShutdownNow через StartProcessHook' {
    It 'успешный код 0 — Ok, аргументы /s /t 0 без /f' {
        $script:TestCalls = New-Object System.Collections.ArrayList
        $script:StartProcessHook = {
            param($FilePath, $ArgumentList, $WindowStyle)
            [void]$script:TestCalls.Add([pscustomobject]@{ FilePath = $FilePath; Args = @($ArgumentList) })
            return [pscustomobject]@{ ExitCode = 0 }
        }
        try {
            $res = Invoke-ShutdownNow
            $res.Ok | Should Be $true
            $res.Code | Should Be 0
            $script:TestCalls.Count | Should Be 1
            $script:TestCalls[0].FilePath | Should Be 'shutdown.exe'
            ($script:TestCalls[0].Args -join ' ') | Should Be '/s /t 0'
        } finally { $script:StartProcessHook = $null; $script:TestCalls = $null }
    }
    It 'ненулевой код выхода — ошибка' {
        $script:StartProcessHook = { param($FilePath, $ArgumentList, $WindowStyle) return [pscustomobject]@{ ExitCode = 5 } }
        try {
            $res = Invoke-ShutdownNow
            $res.Ok | Should Be $false
            $res.Code | Should Be 5
        } finally { $script:StartProcessHook = $null }
    }
    It 'исключение запуска — ошибка с кодом -1' {
        $script:StartProcessHook = { param($FilePath, $ArgumentList, $WindowStyle) throw 'сбой запуска' }
        try {
            $res = Invoke-ShutdownNow
            $res.Ok | Should Be $false
            $res.Code | Should Be -1
            $res.Error | Should Match 'сбой'
        } finally { $script:StartProcessHook = $null }
    }
    It 'с -Force передаёт /f' {
        $script:TestCalls = New-Object System.Collections.ArrayList
        $script:StartProcessHook = {
            param($FilePath, $ArgumentList, $WindowStyle)
            [void]$script:TestCalls.Add(@($ArgumentList))
            return [pscustomobject]@{ ExitCode = 0 }
        }
        try {
            [void](Invoke-ShutdownNow -Force)
            ($script:TestCalls[0] -join ' ') | Should Be '/s /t 0 /f'
        } finally { $script:StartProcessHook = $null; $script:TestCalls = $null }
    }
}

Describe 'Close-SteamForShutdown через хуки' {
    It 'закрывает Steam и ждёт исчезновения процесса' {
        $script:TestCalls = New-Object System.Collections.ArrayList
        $script:StartProcessHook = {
            param($FilePath, $ArgumentList, $WindowStyle)
            [void]$script:TestCalls.Add([pscustomobject]@{ FilePath = $FilePath; Args = @($ArgumentList) })
            return [pscustomobject]@{ ExitCode = 0 }
        }
        $script:SteamProcessHook = { return $false }
        try {
            $info = [pscustomobject]@{ Exe = $env:ComSpec; Libraries = @() }
            $res = Close-SteamForShutdown -Info $info -TimeoutSeconds 2
            $res.Ok | Should Be $true
            $script:TestCalls.Count | Should Be 1
            $script:TestCalls[0].FilePath | Should Be $env:ComSpec
            ($script:TestCalls[0].Args -join ' ') | Should Be '-shutdown'
        } finally {
            $script:StartProcessHook = $null; $script:SteamProcessHook = $null; $script:TestCalls = $null
        }
    }
    It 'Steam не закрылся за таймаут — ошибка, а не успех' {
        $script:StartProcessHook = { param($FilePath, $ArgumentList, $WindowStyle) return [pscustomobject]@{ ExitCode = 0 } }
        $script:SteamProcessHook = { return $true }
        try {
            $info = [pscustomobject]@{ Exe = $env:ComSpec; Libraries = @() }
            $res = Close-SteamForShutdown -Info $info -TimeoutSeconds 1
            $res.Ok | Should Be $false
            $res.Message | Should Match 'не закрылся'
        } finally { $script:StartProcessHook = $null; $script:SteamProcessHook = $null }
    }
    It 'отмена во время ожидания — Cancelled' {
        $script:StartProcessHook = { param($FilePath, $ArgumentList, $WindowStyle) return [pscustomobject]@{ ExitCode = 0 } }
        $script:SteamProcessHook = { return $true }
        try {
            $info = [pscustomobject]@{ Exe = $env:ComSpec; Libraries = @() }
            $gate = [pscustomobject]@{ Cancelled = $true }
            $res = Close-SteamForShutdown -Info $info -TimeoutSeconds 5 -Gate $gate
            $res.Ok | Should Be $false
            $res.Cancelled | Should Be $true
        } finally { $script:StartProcessHook = $null; $script:SteamProcessHook = $null }
    }
    It 'steam.exe не найден — ошибка без запуска' {
        $script:StartProcessHook = { param($FilePath, $ArgumentList, $WindowStyle) throw 'не должен вызываться' }
        try {
            $info = [pscustomobject]@{ Exe = (Join-Path $script:TestRoot 'no-such-steam.exe'); Libraries = @() }
            $res = Close-SteamForShutdown -Info $info -TimeoutSeconds 1
            $res.Ok | Should Be $false
            $res.Message | Should Match 'не найден'
        } finally { $script:StartProcessHook = $null }
    }
    It 'ошибка запуска steam.exe — ошибка' {
        $script:StartProcessHook = { param($FilePath, $ArgumentList, $WindowStyle) throw 'доступ запрещён' }
        try {
            $info = [pscustomobject]@{ Exe = $env:ComSpec; Libraries = @() }
            $res = Close-SteamForShutdown -Info $info -TimeoutSeconds 1
            $res.Ok | Should Be $false
            $res.Message | Should Match 'Не удалось закрыть Steam'
        } finally { $script:StartProcessHook = $null }
    }
    It 'CloseSteam = false — не закрывает и не запускает процесс' {
        $old = $script:CloseSteam
        $script:CloseSteam = $false
        $script:StartProcessHook = { param($FilePath, $ArgumentList, $WindowStyle) throw 'не должен вызываться' }
        try {
            $info = [pscustomobject]@{ Exe = $env:ComSpec; Libraries = @() }
            $res = Close-SteamForShutdown -Info $info -TimeoutSeconds 1
            $res.Ok | Should Be $true
            $res.Message | Should Match 'CloseSteam'
        } finally { $script:StartProcessHook = $null; $script:CloseSteam = $old }
    }
}

Describe 'Start-ConsoleMode' {
    It 'в режиме -Test не закрывает Steam и не запускает выключение' {
        $old = @{
            CloseSteam = $script:CloseSteam; QuietMinutes = $script:QuietMinutes; CheckSeconds = $script:CheckSeconds
            OptAllowIdle = $script:OptAllowIdle; SkipExitKeyWait = $script:SkipExitKeyWait
            SteamInfoHook = $script:SteamInfoHook; StartProcessHook = $script:StartProcessHook; SteamProcessHook = $script:SteamProcessHook
        }
        $script:TestCalls = New-Object System.Collections.ArrayList
        $script:CloseSteam = $true
        $script:QuietMinutes = 0.01
        $script:CheckSeconds = 1
        $script:OptAllowIdle = $true
        $script:SkipExitKeyWait = $true
        $script:SteamInfoHook = { return [pscustomobject]@{ Path = 'C:\fake'; Exe = 'C:\fake\no-such-steam.exe'; Libraries = @() } }
        $script:StartProcessHook = {
            param($FilePath, $ArgumentList, $WindowStyle)
            [void]$script:TestCalls.Add($FilePath)
            return [pscustomobject]@{ ExitCode = 0 }
        }
        # Steam «запущен» только на первой итерации: если Ready не достигается
        # (например, сломана обработка AllowIdle), цикл выйдет по NoSteam, а не зависнет.
        $script:SteamProbeCount = 0
        $script:SteamProcessHook = {
            $script:SteamProbeCount++
            if ($script:SteamProbeCount -le 1) { return $true }
            return $false
        }
        try {
            $rc = Start-ConsoleMode -TestMode $true -OnceMode $false 6>$null
            $rc | Should Be 0
            $script:TestCalls.Count | Should Be 0
        } finally {
            $script:CloseSteam = $old.CloseSteam
            $script:QuietMinutes = $old.QuietMinutes
            $script:CheckSeconds = $old.CheckSeconds
            $script:OptAllowIdle = $old.OptAllowIdle
            $script:SkipExitKeyWait = $old.SkipExitKeyWait
            $script:SteamInfoHook = $old.SteamInfoHook
            $script:StartProcessHook = $old.StartProcessHook
            $script:SteamProcessHook = $old.SteamProcessHook
            $script:SteamProbeCount = 0
            $script:TestCalls = $null
        }
    }
}

Describe 'Complete-GuiCountdown: отмена в финальной фазе' {
    It 'отмена во время паузы «Выключаю…» не вызывает shutdown' {
        Add-Type -AssemblyName System.Windows.Forms
        $old = @{
            Countdown = $script:Countdown; CountdownTest = $script:CountdownTest; CountdownLabel = $script:CountdownLabel
            CountdownBar = $script:CountdownBar; GuiGate = $script:GuiGate; Form = $script:Form
            OptForce = $script:OptForce; StartProcessHook = $script:StartProcessHook
        }
        $script:TestCalls = New-Object System.Collections.ArrayList
        $script:Countdown = New-CountdownState -Seconds 10
        $script:CountdownTest = $false
        $script:CountdownLabel = $null
        $script:CountdownBar = $null
        $script:GuiGate = [pscustomobject]@{ Cancelled = $false }
        $form = [pscustomobject]@{ IsDisposed = $false; Visible = $true }
        $form | Add-Member -MemberType ScriptMethod -Name Close -Value { $this.Visible = $false }
        $script:Form = $form
        $script:OptForce = $false
        $script:StartProcessHook = {
            param($FilePath, $ArgumentList, $WindowStyle)
            [void]$script:TestCalls.Add($FilePath)
            return [pscustomobject]@{ ExitCode = 0 }
        }
        $timer = New-Object System.Windows.Forms.Timer
        $timer.Interval = 50
        $script:TestTimer = $timer
        $timer.Add_Tick({ $script:Countdown.Cancelled = $true; $script:TestTimer.Stop() })
        try {
            $timer.Start()
            Complete-GuiCountdown
            $script:TestCalls.Count | Should Be 0
        } finally {
            try { $timer.Stop(); $timer.Dispose() } catch { }
            $script:TestTimer = $null
            $script:Countdown = $old.Countdown
            $script:CountdownTest = $old.CountdownTest
            $script:CountdownLabel = $old.CountdownLabel
            $script:CountdownBar = $old.CountdownBar
            $script:GuiGate = $old.GuiGate
            $script:Form = $old.Form
            $script:OptForce = $old.OptForce
            $script:StartProcessHook = $old.StartProcessHook
            $script:TestCalls = $null
        }
    }
    It 'обычное истечение вызывает shutdown ровно один раз' {
        Add-Type -AssemblyName System.Windows.Forms
        $old = @{
            Countdown = $script:Countdown; CountdownTest = $script:CountdownTest; CountdownLabel = $script:CountdownLabel
            CountdownBar = $script:CountdownBar; GuiGate = $script:GuiGate; Form = $script:Form
            OptForce = $script:OptForce; StartProcessHook = $script:StartProcessHook
        }
        $script:TestCalls = New-Object System.Collections.ArrayList
        $script:Countdown = New-CountdownState -Seconds 10
        $script:CountdownTest = $false
        $script:CountdownLabel = $null
        $script:CountdownBar = $null
        $script:GuiGate = [pscustomobject]@{ Cancelled = $false }
        $form = [pscustomobject]@{ IsDisposed = $false; Visible = $true }
        $form | Add-Member -MemberType ScriptMethod -Name Close -Value { $this.Visible = $false }
        $script:Form = $form
        $script:OptForce = $false
        $script:StartProcessHook = {
            param($FilePath, $ArgumentList, $WindowStyle)
            [void]$script:TestCalls.Add($FilePath)
            return [pscustomobject]@{ ExitCode = 0 }
        }
        try {
            Complete-GuiCountdown
            $script:TestCalls.Count | Should Be 1
            $script:TestCalls[0] | Should Be 'shutdown.exe'
            $script:Form.Visible | Should Be $false
        } finally {
            $script:Countdown = $old.Countdown
            $script:CountdownTest = $old.CountdownTest
            $script:CountdownLabel = $old.CountdownLabel
            $script:CountdownBar = $old.CountdownBar
            $script:GuiGate = $old.GuiGate
            $script:Form = $old.Form
            $script:OptForce = $old.OptForce
            $script:StartProcessHook = $old.StartProcessHook
            $script:TestCalls = $null
        }
    }
}

Describe 'Get-QuickMenuStatus' {
    It 'ошибка чтения данных Steam — честное сообщение, не «не найден в реестре»' {
        $old = $script:SteamInfoHook
        $script:SteamInfoHook = { throw 'Не удалось прочитать libraryfolders.vdf: тест' }
        try {
            $s = Get-QuickMenuStatus
            $s.Level | Should Be 'Error'
            $s.Text | Should Match 'ошибка данных'
            $s.Text | Should Not Match 'не найден'
        } finally { $script:SteamInfoHook = $old }
    }
    It 'Steam не запущен — статус «не запущен»' {
        $oldInfo = $script:SteamInfoHook
        $oldProc = $script:SteamProcessHook
        $script:SteamInfoHook = { return [pscustomobject]@{ Path = 'C:\fake'; Exe = 'C:\fake\steam.exe'; Libraries = @() } }
        $script:SteamProcessHook = { return $false }
        try {
            $s = Get-QuickMenuStatus
            $s.Text | Should Be 'Steam не запущен'
            $s.Level | Should Be 'Warn'
        } finally { $script:SteamInfoHook = $oldInfo; $script:SteamProcessHook = $oldProc }
    }
}

# убираем временные файлы тестов (только своя папка в %TEMP%\opencode)
if (Test-Path -LiteralPath $script:TestRoot) {
    Remove-Item -LiteralPath $script:TestRoot -Recurse -Force -ErrorAction SilentlyContinue
}
