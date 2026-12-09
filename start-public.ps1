# start-public.ps1 — 啟動館內 Hub，並開一條 Cloudflare 臨時隧道（quick tunnel）
#
# 用法：
#   .\start-public.ps1
#   .\start-public.ps1 -HubPort 8080
#
# 第一次跑之前：
#   1. 把 cloudflared.exe 放到 D:\20744\cloudflared\cloudflared.exe
#      （或 clone 一份到本目錄，腳本會自己找）
#   2. 在 server/ 下執行過 npm install（只有一個依賴 ws）
#
# 停止：.\stop-public.ps1

param(
  [int]$HubPort = 8080,
  [string]$AdminUser = 'admin',
  [string]$CloudflaredPath = ''
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$stateDir = Join-Path $root '.public-state'
New-Item -ItemType Directory -Force -Path $stateDir | Out-Null

# ---------- 讀 public.env（不存在就互動輸入）----------
$envFile = Join-Path $root 'public.env'
if (Test-Path $envFile) {
  Get-Content $envFile | ForEach-Object {
    if ($_ -match '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*?)\s*$') {
      Set-Item -Path ("env:" + $matches[1]) -Value $matches[2]
    }
  }
}
if ($env:HUB_PORT) { $HubPort = [int]$env:HUB_PORT }

$AdminPass = $env:ADMIN_PASS
if (-not $AdminPass) {
  Write-Host ''
  Write-Host '目前沒有設定管理員密碼。' -ForegroundColor Yellow
  $sec = Read-Host '輸入管理員密碼（直接按 Enter = 不設密碼，只適合本機/比賽演示）' -AsSecureString
  if ($sec.Length -gt 0) {
    $AdminPass = [System.Net.NetworkCredential]::new('', $sec).Password
  }
}

# ---------- 找 cloudflared ----------
$cf = $CloudflaredPath
if (-not $cf) { $cf = $env:CLOUDFLARED_PATH }
if (-not $cf) {
  foreach ($p in @('D:\20744\cloudflared\cloudflared.exe', (Join-Path $root 'cloudflared.exe'))) {
    if (Test-Path $p) { $cf = $p; break }
  }
}
if (-not $cf) {
  $cmd = Get-Command cloudflared -ErrorAction SilentlyContinue
  if ($cmd) { $cf = $cmd.Source }
}
if (-not $cf) {
  throw '找不到 cloudflared.exe。請把它放到 D:\20744\cloudflared\，或用 -CloudflaredPath 指定。'
}

# ---------- 檢查 node ----------
$node = Get-Command node -ErrorAction SilentlyContinue
if (-not $node) { throw '找不到 node.exe，請先安裝 Node.js。' }

# ---------- 清掉上次殘留 ----------
$oldPidFile = Join-Path $stateDir 'pids.json'
if (Test-Path $oldPidFile) {
  try {
    $old = Get-Content $oldPidFile -Raw | ConvertFrom-Json
    foreach ($id in @($old.hub, $old.tunnel)) {
      if ($id) { Stop-Process -Id $id -Force -ErrorAction SilentlyContinue }
    }
  } catch { }
  Remove-Item $oldPidFile -Force -ErrorAction SilentlyContinue
}

# ---------- 啟動 Hub ----------
$env:PORT = "$HubPort"
$env:ADMIN_USER = $AdminUser
if ($AdminPass) { $env:ADMIN_PASS = $AdminPass } else { $env:ADMIN_PASS = '' }

$hubOut = Join-Path $stateDir 'hub.log'
$hubErr = Join-Path $stateDir 'hub.err.log'
$hub = Start-Process -FilePath $node.Source -ArgumentList 'index.js' `
  -WorkingDirectory (Join-Path $root 'server') `
  -RedirectStandardOutput $hubOut -RedirectStandardError $hubErr -PassThru
Write-Host ("Hub 已啟動（PID {0}，端口 {1}）" -f $hub.Id, $HubPort) -ForegroundColor Green
Start-Sleep -Seconds 2
if ($hub.HasExited) {
  Get-Content $hubErr -ErrorAction SilentlyContinue | Select-Object -Last 10
  throw 'Hub 啟動失敗，請看上面的錯誤。'
}

# ---------- 啟動隧道 ----------
$cfOut = Join-Path $stateDir 'cloudflared.log'
$cfErr = Join-Path $stateDir 'cloudflared.err.log'
$tunnel = Start-Process -FilePath $cf `
  -ArgumentList @('tunnel', '--url', ("http://localhost:" + $HubPort), '--no-autoupdate') `
  -RedirectStandardOutput $cfOut -RedirectStandardError $cfErr -PassThru
Write-Host ("隧道正在建立（PID {0}）..." -f $tunnel.Id) -ForegroundColor Green

# ---------- 抓取公網地址 ----------
$url = $null
for ($i = 0; $i -lt 40; $i++) {
  Start-Sleep -Seconds 1
  foreach ($log in @($cfErr, $cfOut)) {
    if (Test-Path $log) {
      $m = Select-String -Path $log -Pattern 'https://[a-z0-9-]+\.trycloudflare\.com' | Select-Object -First 1
      if ($m) { $url = $m.Matches[0].Value; break }
    }
  }
  if ($url) { break }
  if ($tunnel.HasExited) { break }
}

if (-not $url) {
  # 隧道没起来：把已经启动的 Hub 也停掉，避免留下孤儿进程占着端口。
  Stop-Process -Id $hub.Id -Force -ErrorAction SilentlyContinue
  Stop-Process -Id $tunnel.Id -Force -ErrorAction SilentlyContinue
  $tail = Get-Content $cfErr -ErrorAction SilentlyContinue | Select-Object -Last 10
  $tail
  if ($tail -match '429') {
    throw 'Cloudflare 临时隧道被限流（429）：无账号的 quick tunnel 有速率限制，等几分钟再试，或改用固定隧道。'
  }
  throw '40 秒內沒有拿到隧道地址，請看 cloudflared.err.log。'
}

# ---------- 寫狀態 ----------
$info = [ordered]@{
  hub       = $hub.Id
  tunnel    = $tunnel.Id
  url       = $url
  port      = $HubPort
  startedAt = (Get-Date).ToString('s')
}
$info | ConvertTo-Json | Set-Content -Path $oldPidFile -Encoding UTF8
Set-Content -Path (Join-Path $root 'public-url.txt') -Value $url -Encoding UTF8

Write-Host ''
Write-Host '================ 公網入口 ================' -ForegroundColor Cyan
Write-Host ("管理員頁面：{0}/" -f $url)
if ($AdminPass) {
  Write-Host ("  帳號：{0}    密碼：{1}" -f $AdminUser, $AdminPass) -ForegroundColor Yellow
} else {
  Write-Host '  未設密碼（任何人打開都能操作）' -ForegroundColor Red
}
Write-Host ("訪客頁面：{0}/visit" -f $url)
Write-Host '=========================================' -ForegroundColor Cyan
Write-Host ''
Write-Host '這台電腦要保持開機、不睡眠。' -ForegroundColor DarkGray
Write-Host '這個視窗要一直開著；按 Ctrl+C 或關窗即停止。' -ForegroundColor DarkGray
Write-Host '（免費臨時隧道的地址每次重啟都會變，重啟後看這裡的新地址。）'

# 保持視窗存活：窗口關掉 = 服務斷掉，避免「以為在跑其實已退出」。
# 用輪詢而不是 Wait-Process：某些 PowerShell 環境下 Wait-Process 會靜默立即返回。
try {
  while (Get-Process -Id $tunnel.Id -ErrorAction SilentlyContinue) {
    Start-Sleep -Seconds 5
  }
} finally {
  foreach ($id in @($hub.Id, $tunnel.Id)) {
    if ($id) { Stop-Process -Id $id -Force -ErrorAction SilentlyContinue }
  }
  Remove-Item $oldPidFile -Force -ErrorAction SilentlyContinue
  Write-Host ''
  Write-Host '已停止 Hub 與隧道。'
}
