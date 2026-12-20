# Demarre toute la stack Flow sur le PC (flow-server High-RAM + Caddy HTTPS + Flow PCC)
$ErrorActionPreference = "Stop"
$root = Split-Path $PSScriptRoot -Parent
$serverScript = Join-Path $root "FlowServerRust\run-pc.ps1"
$caddyScript = Join-Path $root "FlowServerRust\start-caddy.ps1"
$pccExe = Join-Path $root "FlowPCC\bin\Release\net8.0-windows10.0.19041.0\win-x64\FlowPCC.exe"

if (-not (Get-Process -Name "flow-server" -ErrorAction SilentlyContinue)) {
    Write-Host "Demarrage de FlowServerRust (High-RAM)..." -ForegroundColor Green
    Start-Process -FilePath "powershell.exe" -ArgumentList "-NoExit","-ExecutionPolicy","Bypass","-File","`"$serverScript`"" -WindowStyle Minimized
    Start-Sleep -Seconds 2
} else {
    Write-Host "flow-server est deja actif." -ForegroundColor Yellow
}

if (-not (Get-Process -Name "caddy" -ErrorAction SilentlyContinue)) {
    Write-Host "Demarrage de Caddy HTTPS..." -ForegroundColor Green
    Start-Process -FilePath "powershell.exe" -ArgumentList "-NoExit","-ExecutionPolicy","Bypass","-File","`"$caddyScript`"" -WindowStyle Minimized
    Start-Sleep -Seconds 1
} else {
    Write-Host "caddy est deja actif." -ForegroundColor Yellow
}

if (Test-Path $pccExe) {
    Write-Host "Ouverture de Flow PCC..." -ForegroundColor Cyan
    Start-Process -FilePath $pccExe
} else {
    Write-Error "FlowPCC.exe introuvable : $pccExe"
    exit 1
}
