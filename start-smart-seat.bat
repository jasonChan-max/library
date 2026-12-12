@echo off
setlocal
set "SMARTSEAT_LAUNCH_FILE=%~f0"
set "SMARTSEAT_LAUNCH_MODE=%~1"
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -Command "$t=[IO.File]::ReadAllText($env:SMARTSEAT_LAUNCH_FILE,[Text.Encoding]::UTF8);$m=':__SMARTSEAT_PS__';$i=$t.LastIndexOf($m);& ([scriptblock]::Create($t.Substring($i+$m.Length)))"
set "SMARTSEAT_LAUNCH_EXIT=%errorlevel%"
if not "%SMARTSEAT_LAUNCH_EXIT%"=="0" pause
exit /b %SMARTSEAT_LAUNCH_EXIT%
:__SMARTSEAT_PS__
$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $env:SMARTSEAT_LAUNCH_FILE
$children = @()

function Read-GoogleUrl ([string]$value) {
    $value = $value.Trim()
    if ($value -notmatch '^https://script\.google\.com/(?:a/macros/[^/]+/|macros/)s/([\w-]+)/exec/?$') {
        throw '請輸入完整的 Google Apps Script /exec 網址。'
    }
    return "https://script.google.com/macros/s/$($Matches[1])/exec"
}

function Test-Hub ([int]$port) {
    foreach ($hostName in @('127.0.0.1', 'localhost')) {
        try {
            $data = Invoke-RestMethod -UseBasicParsing -TimeoutSec 2 -Uri "http://${hostName}:$port/api/public/seats"
            if ($null -ne $data.seats -and $null -ne $data.serverNow) { return $true }
        } catch { }
    }
    return $false
}

function Start-Logged ([string]$exe, [string[]]$arguments, [string]$name) {
    Start-Process -FilePath $exe -ArgumentList $arguments -WorkingDirectory $root -NoNewWindow -PassThru `
        -RedirectStandardOutput (Join-Path $logs "$name.log") `
        -RedirectStandardError (Join-Path $logs "$name-error.log")
}

function Open-Page ([string]$url) {
    try { Start-Process $url }
    catch { Write-Warning "請在瀏覽器開啟 $url" }
}

function Restore-Secret ([string]$encrypted) {
    if ([string]::IsNullOrWhiteSpace($encrypted)) { return '' }
    $secure = ConvertTo-SecureString $encrypted
    return [System.Net.NetworkCredential]::new('', $secure).Password
}

function Get-LastLines ([string]$file) {
    if (Test-Path -LiteralPath $file) {
        Get-Content -LiteralPath $file -Tail 5 -ErrorAction SilentlyContinue
    }
}

function Show-LanIps {
    $ips = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object {
            $_.IPAddress -ne '127.0.0.1' -and
            $_.IPAddress -notlike '169.254.*' -and
            $_.AddressState -eq 'Preferred'
        } |
        Sort-Object { if ($_.InterfaceAlias -match 'WLAN|Wi-Fi') { 0 } elseif ($_.InterfaceAlias -match 'Lets|TAP|VPN|Virtual') { 2 } else { 1 } }
    if ($ips) {
        Write-Host '目前 Windows 區域網路 IPv4（ESP32 韌體 HUB_HOST 請核對 WLAN 位址）：' -ForegroundColor Cyan
        foreach ($ip in $ips) {
            Write-Host ("  - {0,-18} : {1}" -f $ip.InterfaceAlias, $ip.IPAddress)
        }
    }
}

$hasher = [System.Security.Cryptography.SHA256]::Create()
try {
    $id = [BitConverter]::ToString($hasher.ComputeHash([Text.Encoding]::UTF8.GetBytes($root.ToLowerInvariant()))).Replace('-', '').Substring(0, 16)
} finally {
    $hasher.Dispose()
}
$mutex = [System.Threading.Mutex]::new($false, "Local\SmartSeatLauncher-$id")
$locked = $false
$exitCode = 0
try {
    try { $locked = $mutex.WaitOne(0) }
    catch [System.Threading.AbandonedMutexException] { $locked = $true }

    if (-not $locked) { throw '這個專案的一鍵啟動視窗已經開啟。' }

    Set-Location -LiteralPath $root
    foreach ($file in @('server\index.js', 'seat-upload.cjs')) {
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
            throw "找不到 $file。請把 BAT 放在同時看得到 server 和 seat-upload.cjs 的專案資料夾。"
        }
    }

    $node = Get-Command node.exe -CommandType Application -ErrorAction SilentlyContinue
    if (-not $node) { throw '找不到 Node.js。請在跑 Hub 的 Windows 電腦開啟這個 BAT。' }

    $storage = Join-Path $env:LOCALAPPDATA "SmartSeatLauncher\$id"
    $settingsPath = Join-Path $storage 'settings.json'
    New-Item -ItemType Directory -Force -Path $storage | Out-Null

    if ((Test-Path -LiteralPath $settingsPath) -and $env:SMARTSEAT_LAUNCH_MODE -ne '--setup') {
        $settings = Get-Content -LiteralPath $settingsPath -Raw | ConvertFrom-Json
    } else {
        Write-Host '首次設定（或 --setup 重新設定）。下次雙擊會沿用這些設定。' -ForegroundColor Cyan
        $google = Read-Host 'Google /exec 網址（請貼上你原有的部署網址，格式 https://script.google.com/macros/s/部署ID/exec）'
        if ([string]::IsNullOrWhiteSpace($google)) { throw '請輸入自己部署的 Google /exec 網址。' }
        $google = Read-GoogleUrl $google

        $key = Read-Host '貼上 Apps Script 指令碼屬性 SEAT_KEY 的值' -AsSecureString
        if ($key.Length -lt 32) { throw 'SEAT_KEY 至少需要 32 個字元。請使用 Google 專案裏原本的值。' }

        Write-Host 'Cloudflare Tunnel 啟動方式'
        Write-Host '  1  使用已安裝的 Cloudflare Windows 服務'
        Write-Host '  2  使用已設定的命名 Tunnel（本機 cloudflared 設定）'
        Write-Host '  3  使用已建立的 Tunnel token'
        Write-Host '  4  使用臨時訪客隧道（trycloudflare.com，只對外開放唯讀 8081）'
        Write-Host '  Enter  只啟動 Hub 和 Google（若 Tunnel 由別的程式管理，也選這個）'
        $choice = Read-Host '請選 1、2、3、4 或直接按 Enter'
        $tunnel = ''
        $tunnelToken = ''
        $publicUrl = ''
        switch ($choice.Trim()) {
            '1' { $mode = 'service' }
            '2' {
                $mode = 'named'
                $tunnel = (Read-Host '貼上現有 Tunnel 名稱或 UUID').Trim()
                if ($tunnel -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') {
                    throw '請輸入現有 Tunnel 的名稱或 UUID。'
                }
            }
            '3' {
                $mode = 'token'
                $token = Read-Host '貼上現有 Tunnel token 本身' -AsSecureString
                if ($token.Length -eq 0) { throw 'Tunnel token 是空的。' }
                $tunnelToken = ConvertFrom-SecureString $token
            }
            '4' { $mode = 'quick' }
            '' { $mode = 'none' }
            default { throw '請選 1、2、3、4 或直接按 Enter。' }
        }
        if ($mode -in @('service', 'named', 'token')) {
            $publicUrl = (Read-Host 'Cloudflare 訪客頁 HTTPS 網址（可留空）').Trim()
            if ($publicUrl -and ($publicUrl -notmatch '^https://[^\s]+$' -or -not [Uri]::IsWellFormedUriString($publicUrl, [UriKind]::Absolute))) {
                throw 'Cloudflare 網址須為完整的 HTTPS 網址。'
            }
        }
        $settings = [pscustomobject]@{
            google = $google
            seatKey = ConvertFrom-SecureString $key
            tunnelMode = $mode
            tunnel = $tunnel
            tunnelToken = $tunnelToken
            publicUrl = $publicUrl
        }
        $settings | ConvertTo-Json | Set-Content -LiteralPath $settingsPath -Encoding UTF8
    }

    $google = Read-GoogleUrl ([string]$settings.google)
    $seatKey = Restore-Secret $settings.seatKey
    if ($seatKey.Length -lt 32) { throw '儲存的 SEAT_KEY 不完整。請執行 start-smart-seat.bat --setup 重新設定。' }

    $logs = Join-Path $storage ('logs\' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
    New-Item -ItemType Directory -Force -Path $logs | Out-Null

    Show-LanIps

    $existingHub = Get-CimInstance Win32_Process -Filter "Name = 'node.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -match '(?i)server[\\/]index\.js' } |
        Select-Object -First 1

    if (Test-Hub 8080) {
        Write-Host 'Hub 已在運行，沿用現有的 8080 連線。' -ForegroundColor Yellow
        if ($existingHub) {
            Write-Host "  現有 Hub 程序 PID=$($existingHub.ProcessId)（若剛更新程式，請先關閉舊視窗再重開）"
        }
    } else {
        if (-not (Test-Path -LiteralPath 'node_modules\ws\package.json')) {
            Write-Host '第一次啟動，正在安裝 npm 套件。'
            & npm.cmd ci
            if ($LASTEXITCODE -ne 0) { throw 'npm ci 失敗，請查看上方訊息。' }
        }

        $env:PORT = '8080'
        $env:HUB_HOST = '0.0.0.0'
        $env:PUBLIC_PORT = '8081'
        $env:PUBLIC_HOST = '127.0.0.1'
        $hub = Start-Logged $node.Source @('server/index.js') 'hub'
        $children += $hub

        $ready = $false
        for ($i = 0; $i -lt 16; $i++) {
            if (Test-Hub 8080) { $ready = $true; break }
            if ($hub.HasExited) { break }
            Start-Sleep -Milliseconds 500
        }
        if (-not $ready) {
            Get-LastLines (Join-Path $logs 'hub-error.log') | Write-Host
            throw 'Hub 未能在 8080 啟動，請檢查上面的錯誤訊息。'
        }
        Write-Host 'Hub 已啟動，館內管理頁使用 8080，唯讀訪客埠使用 8081。' -ForegroundColor Green
    }

    $existingUpload = Get-CimInstance Win32_Process -Filter "Name = 'node.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -match '(?i)(?:^|[\\/\s"])seat-upload\.cjs(?:[\s"]|$)' } |
        Select-Object -First 1

    $upload = $null
    if ($existingUpload) {
        Write-Host '偵測到已有 Google 上傳程式，沿用現有程序。'
    } else {
        $env:SEAT_URL = $google
        $env:SEAT_KEY = $seatKey
        try {
            $upload = Start-Logged $node.Source @('seat-upload.cjs') 'google'
            $children += $upload
        } finally {
            Remove-Item Env:\SEAT_KEY -ErrorAction SilentlyContinue
        }
    }
    $seatKey = $null

    $quickUrl = ''
    if ($settings.tunnelMode -ne 'none') {
        try {
            if (-not (Test-Hub 8081)) {
                Write-Warning '現有 Hub 沒有開啟 8081 訪客埠。如果 Tunnel 指向 8081，請先關閉舊 Hub 再重開。'
            }
            if ($settings.tunnelMode -eq 'service') {
                $service = Get-Service -Name 'cloudflared'
                if ($service.Status -ne 'Running') { Start-Service -Name $service.Name }
                Write-Host 'Cloudflare Windows 服務已運行。' -ForegroundColor Green
            } else {
                $cloudflared = $null
                foreach ($cand in @(
                    (Join-Path $root 'cloudflared.exe'),
                    (Join-Path $env:USERPROFILE 'cloudflared.exe')
                )) {
                    if (Test-Path -LiteralPath $cand -PathType Leaf) { $cloudflared = $cand; break }
                }
                if (-not $cloudflared) {
                    $cloudflared = (Get-Command cloudflared.exe -CommandType Application).Source
                }
                if ($settings.tunnelMode -eq 'named') {
                    $tunnelProcess = Start-Logged $cloudflared @('tunnel', 'run', $settings.tunnel) 'tunnel'
                } elseif ($settings.tunnelMode -eq 'token') {
                    $env:TUNNEL_TOKEN = Restore-Secret $settings.tunnelToken
                    try {
                        $tunnelProcess = Start-Logged $cloudflared @('tunnel', 'run') 'tunnel'
                    } finally {
                        Remove-Item Env:\TUNNEL_TOKEN -ErrorAction SilentlyContinue
                    }
                } elseif ($settings.tunnelMode -eq 'quick') {
                    $tunnelProcess = Start-Logged $cloudflared @('tunnel', '--url', 'http://127.0.0.1:8081', '--no-autoupdate') 'tunnel'
                    for ($i = 0; $i -lt 25; $i++) {
                        Start-Sleep -Seconds 1
                        if ($tunnelProcess.HasExited) { break }
                        foreach ($cfLog in @((Join-Path $logs 'tunnel-error.log'), (Join-Path $logs 'tunnel.log'))) {
                            if (Test-Path -LiteralPath $cfLog) {
                                $m = Select-String -Path $cfLog -Pattern 'https://[a-z0-9-]+\.trycloudflare\.com' | Select-Object -First 1
                                if ($m) { $quickUrl = $m.Matches[0].Value; break }
                            }
                        }
                        if ($quickUrl) { break }
                    }
                } else {
                    throw '無法辨識 Cloudflare 設定，請用 --setup 重新設定。'
                }
                $children += $tunnelProcess
                if ($quickUrl) {
                    Write-Host "Cloudflare 臨時訪客網址：$quickUrl" -ForegroundColor Green
                } else {
                    Write-Host 'Cloudflare Tunnel 程式已啟動，連線細節見 tunnel-error.log。'
                }
            }
        } catch {
            Write-Warning "Cloudflare 啟動未完成：$($_.Exception.Message)"
        }
    }

    Open-Page 'http://localhost:8080/'
    Open-Page $google
    if ($quickUrl) { Open-Page $quickUrl }
    elseif ($settings.publicUrl) { Open-Page $settings.publicUrl }

    if ($upload) {
        $confirmed = $null
        for ($i = 0; $i -lt 15; $i++) {
            $confirmed = Get-LastLines (Join-Path $logs 'google.log') |
                Where-Object { $_ -match '^Synced \d+ seats$' } | Select-Object -Last 1
            if ($confirmed -or $upload.HasExited) { break }
            Start-Sleep -Seconds 1
        }
        if ($confirmed) {
            Write-Host "Google 上傳成功：$confirmed" -ForegroundColor Green
        } else {
            Write-Warning '尚未確認 Google 收到資料。請看下方紀錄（若出現 fetch failed 或 timeout，請檢查網路或暫時關閉 VPN / 代理）：'
            Get-LastLines (Join-Path $logs 'google-error.log') | Write-Host
        }
    }

    Write-Host "紀錄資料夾：$logs"
    [void](Read-Host '保持這個視窗開啟。要停止本次啟動的程式，按 Enter')
} catch {
    $exitCode = 1
    Write-Host $_.Exception.Message -ForegroundColor Red
} finally {
    foreach ($process in $children) {
        if (-not $process.HasExited) { Stop-Process -InputObject $process -ErrorAction SilentlyContinue }
    }
    if ($locked) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
exit $exitCode
