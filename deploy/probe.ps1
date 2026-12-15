<#
.SYNOPSIS
  Sends repeated GET requests to the fixed service address and records each result as CSV.

.DESCRIPTION
  One CSV row per request: phase,seq,utc,code,revision,ms
    code      HTTP status code, or 000 when no HTTP response was received (connection refused/reset, timeout)
    revision  X-App-Revision header, else "revision" from the JSON body, else "legacy" (the app answered but
              does not expose a revision), or "-" when there was no response.
  Runs -Count requests, or, with -Count 0, keeps going until -StopFile exists (used for the "during" phase).
  Keep-alive is disabled so every request opens a new connection, like a fresh client would.
#>
param(
  [Parameter(Mandatory)] [string] $Phase,
  [Parameter(Mandatory)] [string] $OutCsv,
  [string] $Url = 'http://127.0.0.1:8000/api/version',
  [int] $Count = 20,
  [int] $IntervalMs = 200,
  [int] $TimeoutMs = 5000,
  [string] $StopFile = '',
  [int] $MaxSeconds = 900
)

$ErrorActionPreference = 'Continue'
if (-not (Test-Path $OutCsv)) {
  'phase,seq,utc,code,revision,ms' | Out-File -FilePath $OutCsv -Encoding ascii
}

function Invoke-Probe([string] $target) {
  $code = '000'; $rev = '-'
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $resp = $null
  try {
    $req = [Net.HttpWebRequest]::Create($target)
    $req.Method = 'GET'
    $req.KeepAlive = $false
    $req.Proxy = $null
    $req.Timeout = $TimeoutMs
    $req.ReadWriteTimeout = $TimeoutMs
    $resp = $req.GetResponse()
  } catch {
    # Non-2xx statuses arrive as WebException carrying the response; anything else is a transport failure.
    $ex = $_.Exception
    while ($ex -and -not ($ex -is [Net.WebException])) { $ex = $ex.InnerException }
    if ($ex -and $ex.Response) { $resp = $ex.Response }
  }
  if ($resp) {
    try {
      $code = '{0:000}' -f [int]$resp.StatusCode
      $rev = $resp.Headers['X-App-Revision']
      if (-not $rev) {
        $reader = New-Object IO.StreamReader($resp.GetResponseStream())
        $body = $reader.ReadToEnd(); $reader.Close()
        try { $rev = ($body | ConvertFrom-Json).revision } catch { $rev = $null }
      }
      if (-not $rev) { $rev = 'legacy' }
    } finally { $resp.Close() }
  }
  $sw.Stop()
  return [pscustomobject]@{ code = $code; revision = $rev; ms = [int]$sw.ElapsedMilliseconds }
}

$deadline = (Get-Date).AddSeconds($MaxSeconds)
$seq = 0
while ($true) {
  if ($Count -gt 0 -and $seq -ge $Count) { break }
  if ($Count -le 0 -and $StopFile -and (Test-Path $StopFile)) { break }
  if ((Get-Date) -gt $deadline) { break }
  $seq++
  $utc = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
  $r = Invoke-Probe $Url
  # Revision values never contain commas (hex SHA / "legacy" / "-"); strip just in case.
  $line = '{0},{1},{2},{3},{4},{5}' -f $Phase, $seq, $utc, $r.code, ($r.revision -replace ',', ''), $r.ms
  Add-Content -Path $OutCsv -Value $line -Encoding ascii
  Start-Sleep -Milliseconds $IntervalMs
}
