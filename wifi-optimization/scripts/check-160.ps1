# check-160.ps1 - one command to see which clients are on 160 MHz and on which AP.
# Requires the SSH key that is already installed on the units.
#   powershell -ExecutionPolicy Bypass -File check-160.ps1
# or just double-click check-160.cmd

$ErrorActionPreference = "SilentlyContinue"
$key = "$env:USERPROFILE\.ssh\id_ed25519"
$units = @{
    "192.168.1.1"  = "Gateway"
    "192.168.1.6"  = "Node .6"
    "192.168.1.7"  = "Node .7"
    "192.168.1.22" = "Node .22"
}

# names from the local dashboard
$names = @{}
try {
    $j = (Invoke-WebRequest -Uri "http://192.168.1.1/wsfix_api.cgi?action=clients" -TimeoutSec 20 -UseBasicParsing).Content | ConvertFrom-Json
    foreach ($c in $j.clients) { if ($c.mac) { $names[$c.mac.ToLower()] = [string]$c.hostname } }
} catch { }

$rows = @()
foreach ($ip in ($units.Keys | Sort-Object { [int]($_ -split '\.')[3] })) {
    $out = ssh -o BatchMode=yes -o ConnectTimeout=10 -i $key "root@$ip" "sh /configs/wsfix/check-width.sh" 2>$null
    if (-not $out) { Write-Host "$($units[$ip]) ($ip): no answer" -ForegroundColor DarkYellow; continue }

    $radio = ($out | Select-String -Pattern '5 GHz     :').Line
    $tx    = ($out | Select-String -Pattern '5 GHz tx  :').Line
    Write-Host ""
    Write-Host "$($units[$ip])  $($radio -replace '.*: ', '')  $($tx -replace '.*: ', '')" -ForegroundColor Cyan

    foreach ($line in $out) {
        if ($line -match '^([0-9a-f]{2}:){5}[0-9a-f]{2}\s') {
            $f = $line -split '\s+'
            $mac = $f[0].ToLower()
            $rows += [pscustomobject]@{
                Device = if ($names[$mac]) { $names[$mac] } else { "-" }
                MAC    = $mac
                Unit   = $units[$ip]
                VAP    = $f[1]
                Width  = $f[2]
                Mode   = $f[3]
                Rate   = $f[4]
                RSSI   = $f[5]
            }
        }
    }
}

if ($rows.Count -eq 0) { Write-Host "`nNo clients found." -ForegroundColor Yellow; exit }

Write-Host ""
$rows | Sort-Object Width, Device | Format-Table Device, Unit, VAP, Width, Mode, Rate, RSSI -AutoSize
$n160 = ($rows | Where-Object { $_.Width -eq "160" }).Count
Write-Host "$n160 of $($rows.Count) clients on 160 MHz." -ForegroundColor Green
