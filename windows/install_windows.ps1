# Installs (or uninstalls) MediaOrganizer on this Windows machine.
#
#   powershell -ExecutionPolicy Bypass -File install_windows.ps1
#   powershell -ExecutionPolicy Bypass -File install_windows.ps1 -AddToStartup
#   powershell -ExecutionPolicy Bypass -File install_windows.ps1 -Uninstall [-PurgeData]
#
# Installs to %LOCALAPPDATA%\Programs\MediaOrganizer with Start Menu and
# Desktop shortcuts. Settings/history live in %APPDATA%\MediaOrganizer and
# are kept on uninstall unless -PurgeData is passed.
[CmdletBinding()]
param(
    [switch]$AddToStartup,
    [switch]$NoDesktopShortcut,
    [switch]$Uninstall,
    [switch]$PurgeData,
    [string]$ExePath
)

$ErrorActionPreference = "Stop"
$AppName = "Media Organizer"
$InstallDir = Join-Path $env:LOCALAPPDATA "Programs\MediaOrganizer"
$InstalledExe = Join-Path $InstallDir "MediaOrganizer.exe"
$DataDir = Join-Path $env:APPDATA "MediaOrganizer"
$StartMenuDir = Join-Path $env:APPDATA "Microsoft\Windows\Start Menu\Programs"
$StartupDir = Join-Path $StartMenuDir "Startup"

function New-Shortcut([string]$LinkPath, [string]$Target, [string]$WorkingDir) {
    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($LinkPath)
    $shortcut.TargetPath = $Target
    $shortcut.WorkingDirectory = $WorkingDir
    $shortcut.Description = $AppName
    $shortcut.Save()
    Write-Host "Shortcut: $LinkPath"
}

function Stop-App {
    $procs = Get-Process -Name MediaOrganizer -ErrorAction SilentlyContinue
    foreach ($proc in $procs) {
        Write-Host "Stopping running MediaOrganizer (PID $($proc.Id))..."
        Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
    }
}

if ($Uninstall) {
    Stop-App
    foreach ($link in @(
        (Join-Path $StartMenuDir "$AppName.lnk"),
        (Join-Path ([Environment]::GetFolderPath("Desktop")) "$AppName.lnk"),
        (Join-Path $StartupDir "$AppName.lnk")
    )) {
        if (Test-Path $link) { Remove-Item $link -Force; Write-Host "Removed: $link" }
    }
    if (Test-Path $InstallDir) { Remove-Item $InstallDir -Recurse -Force; Write-Host "Removed: $InstallDir" }
    if ($PurgeData -and (Test-Path $DataDir)) {
        Remove-Item $DataDir -Recurse -Force
        Write-Host "Purged settings/history: $DataDir"
    } else {
        Write-Host "Kept settings/history in $DataDir (use -PurgeData to delete)"
    }
    Write-Host "Uninstall complete."
    return
}

# Locate the exe: explicit path, then next to this script, then repo dist.
if (-not $ExePath) {
    $candidates = @(
        (Join-Path $PSScriptRoot "MediaOrganizer.exe"),
        (Join-Path $PSScriptRoot "dist\MediaOrganizer.exe"),
        (Join-Path $PSScriptRoot "release\MediaOrganizer-v*-windows-x64\MediaOrganizer.exe")
    )
    foreach ($candidate in $candidates) {
        $found = Get-Item $candidate -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($found) { $ExePath = $found.FullName; break }
    }
}
if (-not $ExePath -or -not (Test-Path $ExePath)) {
    throw "MediaOrganizer.exe kedikkala. First build pannu: powershell -ExecutionPolicy Bypass -File windows\build_windows.ps1"
}

Stop-App
New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
Copy-Item $ExePath $InstalledExe -Force
Write-Host "Installed: $InstalledExe"

New-Shortcut (Join-Path $StartMenuDir "$AppName.lnk") $InstalledExe $InstallDir
if (-not $NoDesktopShortcut) {
    New-Shortcut (Join-Path ([Environment]::GetFolderPath("Desktop")) "$AppName.lnk") $InstalledExe $InstallDir
}
if ($AddToStartup) {
    New-Item -ItemType Directory -Force -Path $StartupDir | Out-Null
    New-Shortcut (Join-Path $StartupDir "$AppName.lnk") $InstalledExe $InstallDir
}

Write-Host ""
Write-Host "Install complete. Run it:"
Write-Host "  & `"$InstalledExe`""
Write-Host "One-time scan from terminal:"
Write-Host "  & `"$InstalledExe`" --scan-now"
