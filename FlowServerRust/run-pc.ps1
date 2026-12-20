# Lance FlowServerRust en natif Windows avec profil haute-RAM / haute-concurrence
# Exploite le CPU et les 32 Go de RAM du PC au lieu de la limite 1 Go / 1.5 vCPU de la VM.

$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot

if (-not (Test-Path ".env")) {
    Write-Error "Fichier .env manquant dans $PSScriptRoot. Copie le .env de la VM (IDFM_API_KEY, ADMIN_ACCESS_KEY, ...)."
    exit 1
}

$exe = Join-Path $PSScriptRoot "target\release\flow-server.exe"
if (-not (Test-Path $exe)) {
    Write-Error "Binaire introuvable : $exe. Compile d'abord avec 'cargo build --release'."
    exit 1
}

# Profil RAM & puissance PC (surcharge les valeurs par defaut prevues pour la VM 1 Go)
$env:PORT = "3001"
$env:RAM_ONLY_CACHE = "1"
$env:MAX_DEPARTURES_CACHE_ENTRIES = "100000"
$env:MAX_JOURNEYS_CACHE_ENTRIES = "20000"
$env:MAX_CONCURRENT_REQUESTS = "32"
$env:MAX_LOG_LINES = "50000"

Write-Host "Demarrage de FlowServerRust (PC High-RAM Mode) sur http://0.0.0.0:3001 ..." -ForegroundColor Green
Write-Host "  RAM_ONLY_CACHE=$env:RAM_ONLY_CACHE | DEPARTURES=$env:MAX_DEPARTURES_CACHE_ENTRIES | JOURNEYS=$env:MAX_JOURNEYS_CACHE_ENTRIES | CONCURRENCY=$env:MAX_CONCURRENT_REQUESTS"
& $exe
