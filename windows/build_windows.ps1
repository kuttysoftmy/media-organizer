# Builds MediaOrganizer.exe (single-file, PyInstaller) and a release zip.
# Usage (from anywhere):  powershell -ExecutionPolicy Bypass -File windows\build_windows.ps1
$ErrorActionPreference = "Stop"

$WindowsDir = $PSScriptRoot
$RepoRoot = Split-Path $WindowsDir -Parent
Set-Location $RepoRoot

$Version = (& python -c "import sys; sys.path.insert(0, 'windows'); from media_organizer import __version__; print(__version__)").Trim()
if (-not $Version) { $Version = "1.2.0" }
$AssetName = "MediaOrganizer-v$Version-windows-x64"

$VenvPython = Join-Path $WindowsDir ".venv-build\Scripts\python.exe"
if (-not (Test-Path $VenvPython)) {
    Write-Host "Creating build venv..."
    python -m venv (Join-Path $WindowsDir ".venv-build")
    if ($LASTEXITCODE -ne 0) { throw "venv creation failed" }
}
Write-Host "Installing build dependencies (PyInstaller, Pillow, pystray)..."
& $VenvPython -m pip install --upgrade pip | Out-Null
& $VenvPython -m pip install -r (Join-Path $WindowsDir "requirements-build.txt")
if ($LASTEXITCODE -ne 0) { throw "pip install failed" }

# Generate the .ico from the same folder drawing the tray icon uses.
$IconPath = Join-Path $WindowsDir "assets\mediaorganizer.ico"
New-Item -ItemType Directory -Force -Path (Split-Path $IconPath -Parent) | Out-Null
$IconGen = @'
from PIL import Image, ImageDraw
img = Image.new("RGBA", (256, 256), (0, 0, 0, 0))
d = ImageDraw.Draw(img)
d.rounded_rectangle((30, 80, 118, 110), radius=14, fill=(245, 197, 66, 255))
d.rounded_rectangle((30, 96, 226, 210), radius=18, fill=(250, 208, 90, 255))
d.rectangle((30, 122, 226, 142), fill=(232, 176, 48, 255))
img.save("windows/assets/mediaorganizer.ico", sizes=[(256, 256), (64, 64), (48, 48), (32, 32), (16, 16)])
'@
$IconGen | & $VenvPython -
if ($LASTEXITCODE -ne 0) { throw "icon generation failed" }

Write-Host "Building MediaOrganizer.exe with PyInstaller..."
& $VenvPython -m PyInstaller `
    --onefile --clean --noconfirm `
    --name MediaOrganizer `
    --icon $IconPath `
    --distpath (Join-Path $WindowsDir "dist") `
    --workpath (Join-Path $WindowsDir "build") `
    --specpath (Join-Path $WindowsDir "build") `
    (Join-Path $WindowsDir "run_app.py")
if ($LASTEXITCODE -ne 0) { throw "PyInstaller build failed" }

$Exe = Join-Path $WindowsDir "dist\MediaOrganizer.exe"
if (-not (Test-Path $Exe)) { throw "exe not produced: $Exe" }

# Stage the release zip: exe + installer + README.
$Stage = Join-Path $WindowsDir "release\$AssetName"
if (Test-Path $Stage) { Remove-Item $Stage -Recurse -Force }
New-Item -ItemType Directory -Force -Path $Stage | Out-Null
Copy-Item $Exe $Stage
Copy-Item (Join-Path $WindowsDir "install_windows.ps1") $Stage
Copy-Item (Join-Path $WindowsDir "README.md") (Join-Path $Stage "README-Windows.md")

$Zip = Join-Path $WindowsDir "dist\$AssetName.zip"
if (Test-Path $Zip) { Remove-Item $Zip -Force }
Compress-Archive -Path "$Stage\*" -DestinationPath $Zip
$sha = [System.Security.Cryptography.SHA256]::Create()
$stream = [System.IO.File]::OpenRead($Zip)
try { $bytes = $sha.ComputeHash($stream) } finally { $stream.Close(); $sha.Dispose() }
$Hash = ([BitConverter]::ToString($bytes) -replace "-", "").ToLowerInvariant()
"$Hash  $(Split-Path $Zip -Leaf)" | Set-Content -Encoding ascii (Join-Path $WindowsDir "dist\SHA256SUMS.txt")

Write-Host ""
Write-Host "Built: $Exe"
Write-Host "Release zip: $Zip"
Write-Host "SHA256: $Hash"
