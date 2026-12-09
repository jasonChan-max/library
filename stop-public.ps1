# stop-public.ps1 — 停掉 start-public.ps1 啟動的 Hub 與隧道
$ErrorActionPreference = 'Continue'
$root = $PSScriptRoot
$pidFile = Join-Path $root '.public-state\pids.json'

if (-not (Test-Path $pidFile)) {
  Write-Host '沒有在跑的紀錄（.public-state\pids.json 不存在）。'
  exit 0
}

$info = Get-Content $pidFile -Raw | ConvertFrom-Json
foreach ($id in @($info.hub, $info.tunnel)) {
  if ($id) {
    Stop-Process -Id $id -Force -ErrorAction SilentlyContinue
    Write-Host ("已停止 PID {0}" -f $id)
  }
}
Remove-Item $pidFile -Force -ErrorAction SilentlyContinue
Write-Host '已全部停止。'
