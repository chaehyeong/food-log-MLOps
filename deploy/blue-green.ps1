<#
.SYNOPSIS
  Zero-downtime blue-green deploy of food-log-MLOps behind an nginx proxy.

.DESCRIPTION
  client -> :<Port> food-log-proxy (nginx) -> food-log-blue | food-log-green   (docker network food-log-net)

  1. Start the new image in the color that is NOT live (same data volume).
  2. Wait for /healthz = 200 (model preloaded) and check /api/version revision == ExpectedRevision.
     On failure: remove only the new container. The live color keeps serving.
  3. Point /etc/nginx/upstream/active.conf at the new color, `nginx -t`, graceful `nginx -s reload`.
  4. Verify through the fixed address, then drain and remove the previous color.
     If verification fails, active.conf is restored and nginx reloaded again.

  First run (no proxy yet): the legacy container that publishes <Port> directly is stopped right before the
  proxy starts, because both cannot bind the same host port. That hand-over is the only gap; the new color
  is already started and warmed before it happens. The legacy container is removed after success.

  Every name gets -Suffix appended (e.g. -Suffix -test) so a test stack can run beside production.
  Only ASCII in this file: Windows PowerShell 5.1 reads BOM-less scripts in the ANSI code page.
#>
param(
  [Parameter(Mandatory)] [string] $Image,
  [Parameter(Mandatory)] [string] $ExpectedRevision,
  [string] $Suffix = '',
  [int] $Port = 8000,
  [string] $LegacyContainer = 'food-log-mlops',
  [string] $DataVolume = '',
  [string] $NginxImage = 'nginx:1.28-alpine',
  [int] $ReadyTimeoutSec = 300,
  [int] $DrainSeconds = 10,
  [string] $ResultFile = ''
)

$ErrorActionPreference = 'Continue'
$here = $PSScriptRoot
$proxy = "food-log-proxy$Suffix"
$net = "food-log-net$Suffix"
if (-not $DataVolume) { $DataVolume = "food-log-mlops-data$Suffix" }
function Get-ColorName([string] $color) { "food-log-$color$Suffix" }

function Write-Step([string] $msg) { Write-Host ('[{0:HH:mm:ss}Z] {1}' -f [DateTime]::UtcNow, $msg) }

# Runs docker and throws on a non-zero exit code. Native stderr is not turned into errors (EAP = Continue).
function Invoke-Docker {
  $out = & docker @args
  if ($LASTEXITCODE -ne 0) { throw ("docker {0} failed (exit {1})" -f ($args -join ' '), $LASTEXITCODE) }
  return $out
}
function Test-Container([string] $name) {
  $names = & docker ps -a --filter ('name=^/{0}$' -f $name) --format '{{.Names}}' 2>$null
  return [bool](@($names) -contains $name)
}
function Get-ContainerState([string] $name) {
  $s = & docker inspect -f '{{.State.Status}}' $name 2>$null
  if ($LASTEXITCODE -ne 0) { return 'missing' }
  return "$s".Trim()
}
# HTTP GET from inside an app container (no host port is published for blue/green).
function Invoke-InContainer([string] $name, [string] $path) {
  $py = "import urllib.request as u;print(u.urlopen('http://127.0.0.1:8000$path',timeout=4).read().decode())"
  $out = & docker exec $name python -c $py 2>$null
  return [pscustomobject]@{ ok = ($LASTEXITCODE -eq 0); body = ($out -join "`n") }
}
function Get-FixedAddressRevision {
  try {
    $r = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/api/version" -TimeoutSec 3 -DisableKeepAlive -UseBasicParsing
    return $r.revision
  } catch { return $null }
}
function Write-ActiveConf([string] $dir, [string] $appHost) {
  $text = (Get-Content -Raw -Path (Join-Path $here 'active.conf')) -replace '__APP_HOST__', $appHost
  New-Item -ItemType Directory -Force -Path $dir | Out-Null
  $file = Join-Path $dir 'active.conf'
  [IO.File]::WriteAllText($file, ($text -replace "`r`n", "`n"), [Text.Encoding]::ASCII)
  return $file
}

$result = [ordered]@{
  ok = $false; image = $Image; expectedRevision = $ExpectedRevision
  fromColor = $null; toColor = $null; migratedFromLegacy = $false; error = $null
}
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('food-log-bg-' + [guid]::NewGuid().ToString('N'))
$newName = $null; $newStarted = $false; $switched = $false
$oldConfFile = $null; $proxyCreated = $false; $legacyStopped = $false

try {
  # --- network + current live color -------------------------------------------------
  if (-not (& docker network ls --filter ('name=^{0}$' -f $net) --format '{{.Name}}')) {
    Write-Step "create network $net"
    Invoke-Docker network create $net | Out-Null
  }
  $proxyExists = Test-Container $proxy
  $activeColor = $null
  if ($proxyExists) {
    if ((Get-ContainerState $proxy) -ne 'running') { Invoke-Docker start $proxy | Out-Null }
    $conf = (& docker exec $proxy cat /etc/nginx/upstream/active.conf 2>$null) -join "`n"
    if ($conf -match 'food-log-(blue|green)') { $activeColor = $Matches[1] }
  }
  $target = if ($activeColor -eq 'blue') { 'green' } else { 'blue' }
  $newName = Get-ColorName $target
  $result.fromColor = $activeColor; $result.toColor = $target
  Write-Step ("live color: {0}; deploying {1} to {2}" -f ($(if ($activeColor) { $activeColor } else { 'none' })), $Image, $target)

  # --- 1. start the idle color --------------------------------------------------------
  if (Test-Container $newName) {
    Write-Step "remove leftover idle container $newName"
    Invoke-Docker rm -f $newName | Out-Null
  }
  Invoke-Docker run -d --name $newName --network $net --restart unless-stopped `
    -v "${DataVolume}:/app/data" $Image | Out-Null
  $newStarted = $true

  # --- 2. wait for /healthz and check the revision -------------------------------------
  $deadline = (Get-Date).AddSeconds($ReadyTimeoutSec)
  $ready = $false
  while ((Get-Date) -lt $deadline) {
    $state = Get-ContainerState $newName
    if ($state -in @('exited', 'dead', 'missing')) { throw "new container $newName is $state during startup" }
    if ((Invoke-InContainer $newName '/healthz').ok) { $ready = $true; break }
    Start-Sleep -Seconds 2
  }
  if (-not $ready) { throw "new container $newName did not pass /healthz within $ReadyTimeoutSec s" }
  $ver = Invoke-InContainer $newName '/api/version'
  $rev = $null
  try { $rev = ($ver.body | ConvertFrom-Json).revision } catch {}
  if ($rev -ne $ExpectedRevision) { throw "revision mismatch: expected $ExpectedRevision, got '$rev'" }
  Write-Step "$newName healthy (model preloaded), revision $rev"

  # --- 3. switch nginx --------------------------------------------------------------
  $upstreamDir = Join-Path $tmp 'upstream'
  $newConf = Write-ActiveConf $upstreamDir $newName
  $nginxConf = Join-Path $here 'nginx.conf'
  if ($proxyExists) {
    $oldConfFile = Join-Path $tmp 'active.conf.previous'
    $oldNginxConf = Join-Path $tmp 'nginx.conf.previous'
    Invoke-Docker cp "${proxy}:/etc/nginx/upstream/active.conf" $oldConfFile | Out-Null
    Invoke-Docker cp "${proxy}:/etc/nginx/nginx.conf" $oldNginxConf | Out-Null
    Invoke-Docker cp $nginxConf "${proxy}:/etc/nginx/nginx.conf" | Out-Null
    Invoke-Docker cp $newConf "${proxy}:/etc/nginx/upstream/active.conf" | Out-Null
    & docker exec $proxy nginx -t
    if ($LASTEXITCODE -ne 0) {
      Invoke-Docker cp $oldConfFile "${proxy}:/etc/nginx/upstream/active.conf" | Out-Null
      Invoke-Docker cp $oldNginxConf "${proxy}:/etc/nginx/nginx.conf" | Out-Null
      throw 'nginx -t failed; previous nginx.conf and active.conf restored'
    }
    Invoke-Docker exec $proxy nginx -s reload | Out-Null
    $switched = $true
    Write-Step "nginx reloaded: traffic -> $newName"
  } else {
    Write-Step "first run: create proxy $proxy on host port $Port"
    & docker image inspect $NginxImage *> $null
    if ($LASTEXITCODE -ne 0) { Invoke-Docker pull $NginxImage | Out-Null }
    Invoke-Docker create --name $proxy --network $net --restart unless-stopped -p "${Port}:80" $NginxImage | Out-Null
    $proxyCreated = $true
    Invoke-Docker cp $nginxConf "${proxy}:/etc/nginx/nginx.conf" | Out-Null
    Invoke-Docker cp $upstreamDir "${proxy}:/etc/nginx/upstream" | Out-Null
    if ($LegacyContainer -and (Test-Container $LegacyContainer) -and ((Get-ContainerState $LegacyContainer) -eq 'running')) {
      Write-Step "hand over port ${Port}: stop legacy $LegacyContainer, start $proxy"
      Invoke-Docker stop -t 10 $LegacyContainer | Out-Null
      $legacyStopped = $true
      $result.migratedFromLegacy = $true
    }
    Invoke-Docker start $proxy | Out-Null
    $switched = $true
    Write-Step "proxy started: traffic -> $newName"
  }

  # --- 4. verify through the fixed address, then retire the old color ------------------
  $ok = 0
  $verifyDeadline = (Get-Date).AddSeconds(30)
  while ($ok -lt 3 -and (Get-Date) -lt $verifyDeadline) {
    if ((Get-FixedAddressRevision) -eq $ExpectedRevision) { $ok++ } else { $ok = 0 }
    Start-Sleep -Milliseconds 300
  }
  if ($ok -lt 3) { throw "fixed address http://127.0.0.1:$Port does not serve revision $ExpectedRevision" }
  Write-Step "verified via http://127.0.0.1:$Port"

  if ($activeColor) {
    $oldName = Get-ColorName $activeColor
    Write-Step "drain $DrainSeconds s, then stop $oldName"
    Start-Sleep -Seconds $DrainSeconds
    Invoke-Docker stop -t 30 $oldName | Out-Null
    Invoke-Docker rm $oldName | Out-Null
  }
  if ($legacyStopped) {
    Write-Step "remove legacy container $LegacyContainer (data stays in volume $DataVolume)"
    Invoke-Docker rm $LegacyContainer | Out-Null
  }
  $result.ok = $true
  Write-Step "deploy complete: $newName serves $ExpectedRevision"
} catch {
  $result.error = "$($_.Exception.Message)"
  Write-Host "DEPLOY FAILED: $($result.error)"
  # Undo the switch first so the previous service keeps answering.
  if ($switched -and $oldConfFile) {
    Write-Host 'restore previous upstream and reload nginx'
    & docker cp $oldConfFile "${proxy}:/etc/nginx/upstream/active.conf"
    & docker exec $proxy nginx -s reload
  }
  if ($proxyCreated) {
    Write-Host "remove new proxy $proxy"
    & docker rm -f $proxy 2>$null | Out-Null
    if ($legacyStopped) {
      Write-Host "restart legacy $LegacyContainer"
      & docker start $LegacyContainer | Out-Null
    }
  }
  if ($newStarted -and $newName) {
    Write-Host "logs of $newName (tail 40):"
    & docker logs --tail 40 $newName 2>&1 | ForEach-Object { Write-Host "  $_" }
    Write-Host "remove new container $newName (live service unchanged)"
    & docker rm -f $newName 2>$null | Out-Null
  }
} finally {
  Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
  if ($ResultFile) {
    ($result | ConvertTo-Json) | Out-File -FilePath $ResultFile -Encoding ascii
  }
}

if ($result.ok) { exit 0 } else { exit 1 }
