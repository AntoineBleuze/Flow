# Compile FlowPCC (.NET 8 / WinUI 3), genere resources.pri (sans Visual Studio) et lance l'app.
$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot

dotnet build -c Release

$outDir = Join-Path $PSScriptRoot "bin\Release\net8.0-windows10.0.19041.0\win-x64"
$makepri = Get-ChildItem "$env:USERPROFILE\.nuget\packages\microsoft.windows.sdk.buildtools" -Recurse -Filter "makepri.exe" |
    Where-Object { $_.FullName -match 'x64' } | Select-Object -First 1 -ExpandProperty FullName

if (-not $makepri) {
    Write-Error "makepri.exe introuvable dans le cache NuGet."
    exit 1
}

$priStage = Join-Path $PSScriptRoot "obj\pri_stage"
Remove-Item -Recurse -Force $priStage -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $priStage | Out-Null
Copy-Item "$outDir\App.xbf","$outDir\MainWindow.xbf","$outDir\Microsoft.UI.pri","$outDir\Microsoft.UI.Xaml.Controls.pri" $priStage -Force

$xml = @"
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<resources targetOsVersion="10.0.0" majorVersion="1">
  <index root="\" startIndexAt="\">
    <default>
      <qualifier name="Language" value="en-US"/>
      <qualifier name="Contrast" value="standard"/>
      <qualifier name="Scale" value="200"/>
      <qualifier name="HomeRegion" value="001"/>
      <qualifier name="TargetSize" value="256"/>
      <qualifier name="LayoutDirection" value="LTR"/>
      <qualifier name="DXFeatureLevel" value="DX9"/>
      <qualifier name="Configuration" value=""/>
      <qualifier name="AlternateForm" value=""/>
      <qualifier name="Platform" value="UAP"/>
    </default>
    <indexer-config type="folder" foldernameAsQualifier="true" filenameAsQualifier="true" qualifierDelimiter="."/>
    <indexer-config type="resw" convertDotsToSlashes="true" initialPath=""/>
    <indexer-config type="resjson" initialPath=""/>
    <indexer-config type="PRI"/>
  </index>
</resources>
"@
Set-Content -Path "$priStage\priconfig.xml" -Value $xml -Encoding UTF8
& $makepri new /pr "$priStage" /cf "$priStage\priconfig.xml" /of "$outDir\resources.pri" /o | Out-Null

Write-Host "Lancement de FlowPCC..." -ForegroundColor Green
Start-Process -FilePath "$outDir\FlowPCC.exe"
