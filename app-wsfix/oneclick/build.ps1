# Build wsfix-oneclick.exe + release bundle.
#
# Usage (from this folder):
#   powershell -ExecutionPolicy Bypass -File build.ps1
#
# Needs Python 3.8+ with paramiko, and PyInstaller:
#   pip install paramiko pyinstaller
#
# Output:
#   release\wsfix-oneclick.exe
#   release\wsfix-oneclick-src.zip

$ErrorActionPreference = "Stop"

$root = $PSScriptRoot
$repo = Split-Path $root -Parent
Push-Location $root
try {
    Write-Host "== syncing payload from ..\scripts =="
    $payload = Join-Path $root "payload\scripts"
    Remove-Item -Recurse -Force (Join-Path $root "payload") -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force -Path `
        (Join-Path $payload "appcache"), (Join-Path $payload "dashboard") | Out-Null

    Copy-Item (Join-Path $repo "scripts\ws_app_boot.sh")   $payload -Force
    Copy-Item (Join-Path $repo "scripts\install-hook.sh")  $payload -Force
    Copy-Item (Join-Path $repo "scripts\verify.sh")        $payload -Force
    Copy-Item (Join-Path $repo "scripts\99-rollback.sh")   $payload -Force
    Copy-Item (Join-Path $repo "scripts\appcache\*.sh"), `
              (Join-Path $repo "scripts\appcache\*.lua") `
              (Join-Path $payload "appcache") -Force
    Copy-Item (Join-Path $repo "scripts\dashboard\api.cgi"), `
              (Join-Path $repo "scripts\dashboard\index.html"), `
              (Join-Path $repo "scripts\dashboard\install_dashboard.sh"), `
              (Join-Path $repo "scripts\dashboard\node_temp_poll.sh") `
              (Join-Path $payload "dashboard") -Force

    Write-Host "== self-test =="
    python (Join-Path $root "wsfix_oneclick.py") --selftest
    Get-Content (Join-Path $env:TEMP "wsfix-oneclick-selftest.txt") | Write-Host

    Write-Host "== cleaning =="
    Remove-Item -Recurse -Force "build", "dist", "release" -ErrorAction SilentlyContinue

    Write-Host "== building wsfix-oneclick.exe (GUI) =="
    python -m PyInstaller --noconfirm --clean --onefile --windowed `
        --name wsfix-oneclick `
        --paths . `
        --add-data "payload;payload" `
        --hidden-import paramiko `
        --distpath dist `
        --workpath build `
        wsfix_oneclick.py

    Write-Host "== building wsfix-oneclick-cli.exe (console) =="
    python -m PyInstaller --noconfirm --clean --onefile --console `
        --name wsfix-oneclick-cli `
        --paths . `
        --add-data "payload;payload" `
        --hidden-import paramiko `
        --distpath dist `
        --workpath build `
        wsfix_oneclick.py

    Write-Host "== staging release =="
    New-Item -ItemType Directory -Force -Path "release" | Out-Null
    Copy-Item "dist\wsfix-oneclick.exe" -Destination "release"
    Copy-Item "dist\wsfix-oneclick-cli.exe" -Destination "release"

    $src = Join-Path $root "release\src"
    New-Item -ItemType Directory -Force -Path $src | Out-Null
    Copy-Item "README.md", "LICENSE", "wsfix_oneclick.py", "ddm_patch.py", `
        "build.ps1" -Destination $src
    Copy-Item "payload" -Destination $src -Recurse -Force
    Compress-Archive -Path $src -DestinationPath "release\wsfix-oneclick-src.zip" -Force
    Remove-Item -Recurse -Force $src

    Write-Host "== done =="
    Get-ChildItem "release" | Select-Object Name, Length | Format-Table -AutoSize
}
finally {
    Pop-Location
}
