# Lance Caddy HTTPS (apiflow.hd.free.fr -> 127.0.0.1:3001)
$ErrorActionPreference = "Stop"
$env:PATH = [System.Environment]::GetEnvironmentVariable("Path","Machine") + ";" + [System.Environment]::GetEnvironmentVariable("Path","User")
Set-Location $PSScriptRoot

$existing = Get-Process -Name "caddy" -ErrorAction SilentlyContinue
if ($existing) {
    Write-Host "Caddy tourne deja (PID $($existing[0].Id))." -ForegroundColor Yellow
    exit 0
}

Write-Host "Demarrage de Caddy HTTPS (apiflow.hd.free.fr -> 127.0.0.1:3001)..." -ForegroundColor Green
caddy run --config (Join-Path $PSScriptRoot "Caddyfile.windows")
