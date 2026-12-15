<#
.SYNOPSIS
  전(before) / 중(during) / 후(after) 구간에 고정 주소로 요청을 보내며 blue-green.ps1을 실행하고,
  결과를 Markdown 요약(GITHUB_STEP_SUMMARY 등)으로 기록한다.

.NOTES
  이 파일은 한글을 포함하므로 UTF-8 BOM으로 저장해야 Windows PowerShell 5.1에서 깨지지 않는다.

  종료 코드
    0  배포 성공 + "후" 구간이 모두 HTTP 200 / 새 revision (+ 최초 전환이 아니면 실패 0건)
    1  그 외. 요약의 SUCCESS/FAIL 표시는 이와 별개로 "실패 요청 0건"일 때만 SUCCESS.
#>
param(
  [Parameter(Mandatory)] [string] $Image,
  [Parameter(Mandatory)] [string] $ExpectedRevision,
  [Parameter(Mandatory)] [string] $WorkDir,
  [string] $SummaryPath = '',
  [string] $Suffix = '',
  [int] $Port = 8000,
  [string] $LegacyContainer = 'food-log-mlops',
  [int] $BeforeCount = 20,
  [int] $AfterCount = 20,
  [int] $IntervalMs = 200
)

$ErrorActionPreference = 'Continue'
$probe = Join-Path $PSScriptRoot 'probe.ps1'
$blueGreen = Join-Path $PSScriptRoot 'blue-green.ps1'
$psExe = (Get-Process -Id $PID).Path
$fixed = "http://127.0.0.1:$Port"
$url = "$fixed/api/version"

New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
$csv = @{ before = Join-Path $WorkDir 'before.csv'; during = Join-Path $WorkDir 'during.csv'; after = Join-Path $WorkDir 'after.csv' }
$stopFile = Join-Path $WorkDir 'during.stop'
$resultFile = Join-Path $WorkDir 'deploy-result.json'
foreach ($f in @($csv.Values) + $stopFile + $resultFile) { Remove-Item -Force $f -ErrorAction SilentlyContinue }

function Invoke-ProbePhase([string] $phase, [int] $count) {
  & $psExe -NoProfile -ExecutionPolicy Bypass -File $probe -Phase $phase -OutCsv $csv[$phase] -Url $url -Count $count -IntervalMs $IntervalMs
}

# --- 전 ----------------------------------------------------------------------------
Write-Host "== before: $BeforeCount requests -> $url"
Invoke-ProbePhase 'before' $BeforeCount

# --- 중: probe를 백그라운드로 돌리며 배포 --------------------------------------------
Write-Host '== during: background probe + blue-green deploy'
$q = { param($s) '"' + $s + '"' }
$probeArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (& $q $probe), '-Phase', 'during',
  '-OutCsv', (& $q $csv.during), '-Url', $url, '-Count', '0', '-IntervalMs', "$IntervalMs", '-StopFile', (& $q $stopFile))
$bgProbe = Start-Process -FilePath $psExe -ArgumentList $probeArgs -PassThru -NoNewWindow
# 첫 요청이 기록된 뒤에 배포를 시작해야 "중" 구간이 전환 전체를 덮는다.
$wait = (Get-Date).AddSeconds(20)
while ((Get-Date) -lt $wait) {
  if ((Test-Path $csv.during) -and @(Get-Content $csv.during).Count -ge 3) { break }
  Start-Sleep -Milliseconds 200
}

$bgArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $blueGreen, '-Image', $Image,
  '-ExpectedRevision', $ExpectedRevision, '-Port', "$Port", '-ResultFile', $resultFile)
if ($Suffix) { $bgArgs += @('-Suffix', $Suffix) }
if ($LegacyContainer) { $bgArgs += @('-LegacyContainer', $LegacyContainer) }
& $psExe @bgArgs
$deployExit = $LASTEXITCODE

Start-Sleep -Seconds 2   # 전환 직후 몇 건을 더 "중" 구간에 담는다
New-Item -ItemType File -Force -Path $stopFile | Out-Null
if (-not $bgProbe.WaitForExit(20000)) { $bgProbe.Kill() }

# --- 후 ----------------------------------------------------------------------------
Write-Host "== after: $AfterCount requests -> $url"
Invoke-ProbePhase 'after' $AfterCount

# --- 집계 --------------------------------------------------------------------------
$deploy = $null
if (Test-Path $resultFile) { $deploy = Get-Content -Raw $resultFile | ConvertFrom-Json }
$deployOk = ($deployExit -eq 0) -and $deploy -and $deploy.ok
$migrated = [bool]($deploy -and $deploy.migratedFromLegacy)

function Get-Rows([string] $phase) {
  if (Test-Path $csv[$phase]) { return @(Import-Csv $csv[$phase]) } else { return @() }
}
function Format-Rev([string] $r) { if ($r -match '^[0-9a-f]{40}$') { $r.Substring(0, 7) } else { $r } }
# 연속 구간을 합쳐 순서대로: 200×20, 또는 f008950×12 → 1a2b3c4×40
function Format-Runs($values, [scriptblock] $fmt) {
  $runs = New-Object System.Collections.ArrayList
  foreach ($v in $values) {
    if ($runs.Count -and $runs[$runs.Count - 1].v -eq $v) { $runs[$runs.Count - 1].n++ }
    else { [void]$runs.Add([pscustomobject]@{ v = $v; n = 1 }) }
  }
  ($runs | ForEach-Object { '{0}×{1}' -f (& $fmt $_.v), $_.n }) -join ' → '
}

$phases = @(
  @{ key = 'before'; label = '전 (before)' },
  @{ key = 'during'; label = '중 (during)' },
  @{ key = 'after'; label = '후 (after)' }
)
$all = @(); $tableRows = @()
foreach ($p in $phases) {
  $rows = Get-Rows $p.key
  $all += $rows
  $ok = @($rows | Where-Object { $_.code -eq '200' }).Count
  $start = if ($rows.Count) { ([DateTime]$rows[0].utc).ToUniversalTime().ToString('HH:mm:ss.fff') } else { '-' }
  $http = if ($rows.Count) { Format-Runs ($rows | ForEach-Object { $_.code }) { param($v) $v } } else { '-' }
  $revs = if ($rows.Count) { Format-Runs ($rows | ForEach-Object { $_.revision }) { param($v) '`' + (Format-Rev $v) + '`' } } else { '-' }
  $tableRows += ('| {0} | {1}/{2} | `GET /api/version` | {3} | {4} | {5} |' -f $p.label, $ok, $rows.Count, $start, $http, $revs)
}

$total = $all.Count
$success = @($all | Where-Object { $_.code -eq '200' }).Count
$failed = $total - $success
$verdict = if ($failed -eq 0 -and $deployOk) { 'SUCCESS' } else { 'FAIL' }
$window = '-'
if ($total) {
  $t0 = ([DateTime]$all[0].utc).ToUniversalTime(); $t1 = ([DateTime]$all[$total - 1].utc).ToUniversalTime()
  $window = '{0} ~ {1}' -f $t0.ToString('yyyy-MM-dd HH:mm:ss'), $t1.ToString('HH:mm:ss')
}

$afterRows = Get-Rows 'after'
$afterGood = ($afterRows.Count -gt 0) -and
  (@($afterRows | Where-Object { $_.code -ne '200' -or $_.revision -ne $ExpectedRevision }).Count -eq 0)
$beforeRows = Get-Rows 'before'
$prevRev = if ($beforeRows.Count) { $beforeRows[$beforeRows.Count - 1].revision } else { '-' }

$icon = if ($verdict -eq 'SUCCESS') { '✅' } else { '❌' }
$lines = @()
$lines += ('{0} **{1}** · 고정 주소 `{2}` · 측정 시간대(UTC) {3} · 전체 {4} / 성공 {5} / 실패 {6}' -f $icon, $verdict, $fixed, $window, $total, $success, $failed)
$lines += ''
$lines += '### Before / during / after'
$lines += ''
$lines += '| 구간 | 요청 ok/total | 대표 요청 | UTC 시작 | HTTP | 응답 revision |'
$lines += '|---|---:|---|---|---|---|'
$lines += $tableRows
$lines += ''
$lines += ('- 배포 이미지: `{0}`' -f $Image)
$fromColor = if ($deploy -and $deploy.fromColor) { $deploy.fromColor } elseif ($migrated) { 'legacy 컨테이너' } else { '-' }
$toColor = if ($deploy -and $deploy.toColor) { $deploy.toColor } else { '-' }
$lines += ('- 트래픽 전환: {0} → {1} (nginx `food-log-proxy{2}`)' -f $fromColor, $toColor, $Suffix)
$lines += ('- revision: `{0}` → `{1}`' -f $prevRev, $ExpectedRevision)
$lines += ('- 배포 스크립트: {0}' -f $(if ($deployOk) { '성공' } else { '실패 — ' + $(if ($deploy) { $deploy.error } else { "exit $deployExit" }) }))
$lines += ('- "후" 구간 검증(HTTP 200 + 새 revision): {0}' -f $(if ($afterGood) { '통과' } else { '실패' }))
if ($migrated) {
  $lines += '- 이번 실행은 기존 단일 컨테이너에서 nginx로 8000번 포트를 넘겨받는 **최초 전환**입니다. 기존 이미지에는 `/api/version`이 없어 `legacy`(404)로 집계되고, 포트 인계 순간의 연결 실패(000)가 포함될 수 있습니다. 다음 배포부터 blue-green 무중단 전환이 측정됩니다.'
}
$bad = @($all | Where-Object { $_.code -ne '200' })
if ($bad.Count) {
  $lines += ''
  $lines += ('<details><summary>실패 요청 {0}건 (최대 20건 표시)</summary>' -f $bad.Count)
  $lines += ''
  $lines += '| 구간 | # | UTC | HTTP | revision | ms |'
  $lines += '|---|---:|---|---|---|---:|'
  foreach ($r in ($bad | Select-Object -First 20)) {
    $lines += ('| {0} | {1} | {2} | {3} | {4} | {5} |' -f $r.phase, $r.seq, $r.utc, $r.code, (Format-Rev $r.revision), $r.ms)
  }
  $lines += ''
  $lines += '</details>'
}
$lines += ''
$md = ($lines -join "`n") + "`n"

# 원시 데이터 한 파일로 합치기 (artifact 업로드용)
$merged = Join-Path $WorkDir 'probe.csv'
'phase,seq,utc,code,revision,ms' | Out-File -FilePath $merged -Encoding ascii
foreach ($p in $phases) { if (Test-Path $csv[$p.key]) { Get-Content $csv[$p.key] | Select-Object -Skip 1 | Add-Content -Path $merged -Encoding ascii } }
[IO.File]::WriteAllText((Join-Path $WorkDir 'summary.md'), $md, (New-Object Text.UTF8Encoding $false))
if ($SummaryPath) { [IO.File]::AppendAllText($SummaryPath, $md, (New-Object Text.UTF8Encoding $false)) }
Write-Host ''
Write-Host $md

$exitCode = 0
if (-not $deployOk) { $exitCode = 1 }
elseif (-not $afterGood) { $exitCode = 1 }
elseif (-not $migrated -and $failed -gt 0) { $exitCode = 1 }
exit $exitCode
