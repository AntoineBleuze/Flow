# Configure l'auto-demarrage Windows (a l'ouverture de session) pour FlowServerRust (High-RAM) et Caddy HTTPS.
# A executer dans PowerShell en Administrateur si tu souhaites l'auto-demarrage automatique.

$ErrorActionPreference = "Stop"

$serverScript = "C:\Users\PC-Maison\Documents\GitHub\Flow\FlowServerRust\run-pc.ps1"
$caddyScript  = "C:\Users\PC-Maison\Documents\GitHub\Flow\FlowServerRust\start-caddy.ps1"

$actionServer = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-WindowStyle Hidden -ExecutionPolicy Bypass -File `"$serverScript`""
$actionCaddy  = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-WindowStyle Hidden -ExecutionPolicy Bypass -File `"$caddyScript`""
$trigger = New-ScheduledTaskTrigger -AtLogOn
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)

Register-ScheduledTask -TaskName "FlowServerRust" -Action $actionServer -Trigger $trigger -Settings $settings -Force
Register-ScheduledTask -TaskName "FlowCaddyHTTPS" -Action $actionCaddy -Trigger $trigger -Settings $settings -Force

Write-Host "Taches planifiees FlowServerRust & FlowCaddyHTTPS enregistrees (avec redemarrage auto x3)." -ForegroundColor Green
Write-Host "Pour desactiver la mise en veille sur secteur : powercfg /change standby-timeout-ac 0" -ForegroundColor Cyan
