<#
.SYNOPSIS
  Four-scenario pressure test for the Windows S4U Queue Watcher.

.DESCRIPTION
  1. Rapid-fire burst: 5 jobs submitted back to back.
  2. Concurrent drop: 3 jobs submitted at the same moment.
  3. Bad input: a non-whitelisted job type, then a valid status job.
  4. Kill and auto-revive: stop the watcher, do NOT start it by hand, and wait
     for the repeating safety-net trigger to bring it back. Then run a status job.

  Scenario 4 stops the live watcher on purpose. It changes no task settings or
  scripts. Skip it with -SkipKillTest.

  Writes a summary table to the console and to reports\pressure-test-<stamp>.md.
#>
param(
  [string]$RepoDir = "C:\QueueWatcher",
  [string]$TaskName = "Windows S4U Queue Watcher",
  [int]$ReviveTimeoutSec = 340,
  [switch]$SkipKillTest
)

$ErrorActionPreference = "Stop"
$submit   = Join-Path $RepoDir "scripts\submit-job.ps1"
$psExe    = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$inboxDir = Join-Path $RepoDir "queue\inbox"
$doneDir  = Join-Path $RepoDir "queue\done"
$pidPath  = Join-Path $RepoDir "queue\watcher.pid"
$logPath  = Join-Path $RepoDir "queue\watcher.log"
$reports  = Join-Path $RepoDir "reports"
$stamp    = Get-Date -Format "yyyyMMdd-HHmmss"
$results  = New-Object System.Collections.Generic.List[object]

function Now { (Get-Date).ToString("HH:mm:ss.fff") }

function Get-WatcherPid {
  if (-not (Test-Path $pidPath)) { return $null }
  $p = (Get-Content $pidPath -Raw).Trim()
  if ($p -match '^\d+$' -and (Get-Process -Id ([int]$p) -ErrorAction SilentlyContinue)) { return [int]$p }
  return $null
}

function Get-ReportStatus([string]$jobId) {
  $j = Join-Path $reports "$jobId-report.json"
  if (-not (Test-Path $j)) { return "missing" }
  try { return [string]((Get-Content $j -Raw | ConvertFrom-Json).overall_status) } catch { return "corrupt" }
}

function Invoke-Submit([string]$jobType, [string]$jobId, [int]$timeout = 180) {
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $out = & $psExe -NoProfile -ExecutionPolicy Bypass -File $submit -JobType $jobType -JobId $jobId -TimeoutSec $timeout -RepoDir $RepoDir 2>&1
  $code = $LASTEXITCODE
  $sw.Stop()
  return [pscustomobject]@{ JobId = $jobId; Type = $jobType; Exit = $code; Seconds = [math]::Round($sw.Elapsed.TotalSeconds, 2); Status = (Get-ReportStatus $jobId); Output = ($out -join "`n") }
}

function Get-StuckCount {
  return @(Get-ChildItem -Path $inboxDir -Filter "*.json" -File -ErrorAction SilentlyContinue).Count
}

function Add-Result([string]$scenario, [string]$verdict, [string]$detail) {
  $results.Add([pscustomobject]@{ Scenario = $scenario; Result = $verdict; Detail = $detail })
  Write-Host ("[{0}] {1}: {2} - {3}" -f (Now), $scenario, $verdict, $detail)
}

$livePid = Get-WatcherPid
if (-not $livePid) { throw "No live watcher found via $pidPath. Install and start '$TaskName' first." }
Write-Host "Watcher PID $livePid is alive. Starting pressure test $stamp."

# ---------- Scenario 1: rapid-fire burst ----------
$types1 = @("status", "gpu-and-disk", "status", "gpu-and-disk", "status")
$runs1 = @()
$sw1 = [Diagnostics.Stopwatch]::StartNew()
for ($i = 0; $i -lt $types1.Count; $i++) {
  $runs1 += Invoke-Submit $types1[$i] ("pt1-" + $stamp + "-" + ($i + 1))
}
$sw1.Stop()
$ok1 = @($runs1 | Where-Object { $_.Status -eq "completed" }).Count
$stuck1 = Get-StuckCount
$per1 = ($runs1 | ForEach-Object { "$($_.Type)=$($_.Seconds)s/$($_.Status)" }) -join ", "
Add-Result "1 burst (5 jobs)" $(if ($ok1 -eq 5 -and $stuck1 -eq 0) { "PASS" } else { "FAIL" }) ("total {0}s; {1}/5 completed; stuck in inbox={2}; {3}" -f [math]::Round($sw1.Elapsed.TotalSeconds, 2), $ok1, $stuck1, $per1)

# ---------- Scenario 2: concurrent drop ----------
$types2 = @("status", "gpu-and-disk", "status")
$sw2 = [Diagnostics.Stopwatch]::StartNew()
$procs = @()
for ($i = 0; $i -lt $types2.Count; $i++) {
  $id = "pt2-" + $stamp + "-" + ($i + 1)
  $procs += [pscustomobject]@{ Id = $id; Proc = (Start-Process -FilePath $psExe -PassThru -WindowStyle Hidden -ArgumentList @(
    "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$submit`"", "-JobType", $types2[$i], "-JobId", $id, "-TimeoutSec", "180", "-RepoDir", "`"$RepoDir`"")) }
}
$procs | ForEach-Object { $_.Proc.WaitForExit() }
$sw2.Stop()
$st2 = $procs | ForEach-Object { "$($_.Id)=$(Get-ReportStatus $_.Id)/exit$($_.Proc.ExitCode)" }
$ok2 = @($procs | Where-Object { (Get-ReportStatus $_.Id) -eq "completed" }).Count
$done2 = @($procs | Where-Object { Test-Path (Join-Path $doneDir "$($_.Id).json") }).Count
$stuck2 = Get-StuckCount
Add-Result "2 concurrent (3 jobs)" $(if ($ok2 -eq 3 -and $done2 -eq 3 -and $stuck2 -eq 0) { "PASS" } else { "FAIL" }) ("wall {0}s; {1}/3 completed; {2}/3 moved to done; stuck in inbox={3}; {4}" -f [math]::Round($sw2.Elapsed.TotalSeconds, 2), $ok2, $done2, $stuck2, ($st2 -join ", "))

# ---------- Scenario 3: bad input ----------
$badId = "pt3-bad-" + $stamp
$bad = Invoke-Submit "bogus-pressure-test" $badId 60
$badMoved = Test-Path (Join-Path $doneDir "$badId-rejected.json")
$aliveAfterBad = [bool](Get-WatcherPid)
$goodId = "pt3-status-" + $stamp
$good = Invoke-Submit "status" $goodId
$pass3 = ($bad.Status -eq "rejected") -and $badMoved -and $aliveAfterBad -and ($good.Status -eq "completed")
Add-Result "3 bad input" $(if ($pass3) { "PASS" } else { "FAIL" }) ("rejection {0}s (status={1}, moved to done={2}, watcher alive={3}); follow-up status {4}s (status={5})" -f $bad.Seconds, $bad.Status, $badMoved, $aliveAfterBad, $good.Seconds, $good.Status)

# ---------- Scenario 4: kill and auto-revive ----------
if ($SkipKillTest) {
  Add-Result "4 kill + revive" "SKIPPED" "-SkipKillTest was set."
} else {
  $deadlineIdle = (Get-Date).AddSeconds(60)
  while ((Get-StuckCount) -gt 0 -and (Get-Date) -lt $deadlineIdle) { Start-Sleep -Seconds 1 }
  $oldPid = Get-WatcherPid
  if (-not $oldPid) { throw "Watcher not alive before kill test." }

  $method = "Stop-Process -Id $oldPid -Force"
  $killNote = ""
  $killTime = Get-Date
  try {
    Stop-Process -Id $oldPid -Force -ErrorAction Stop
  } catch {
    $killNote = "Stop-Process denied: $($_.Exception.Message)"
    $method = "Stop-ScheduledTask -TaskName '$TaskName'"
    $killTime = Get-Date
    Stop-ScheduledTask -TaskName $TaskName
  }
  $gone = (Get-Date).AddSeconds(15)
  while ((Get-Process -Id $oldPid -ErrorAction SilentlyContinue) -and (Get-Date) -lt $gone) { Start-Sleep -Milliseconds 500 }
  $dead = -not (Get-Process -Id $oldPid -ErrorAction SilentlyContinue)
  Write-Host ("[{0}] Killed PID {1} with {2}. dead={3}. {4}" -f $killTime.ToString("HH:mm:ss.fff"), $oldPid, $method, $dead, $killNote)

  # Wait for the safety-net trigger. Never start the task by hand.
  $newPid = $null
  $reviveTime = $null
  $end = $killTime.AddSeconds($ReviveTimeoutSec)
  while ((Get-Date) -lt $end) {
    Start-Sleep -Seconds 5
    $p = Get-WatcherPid
    if ($p -and $p -ne $oldPid) { $newPid = $p; $reviveTime = Get-Date; break }
  }

  $events = @()
  try {
    $events = @(Get-WinEvent -FilterHashtable @{ LogName = "Microsoft-Windows-TaskScheduler/Operational"; StartTime = $killTime.AddSeconds(-5) } -ErrorAction Stop |
      Where-Object { $_.Message -like "*$TaskName*" } | Sort-Object TimeCreated)
  } catch { $events = @() }
  $evText = if ($events.Count) { ($events | ForEach-Object { "$($_.TimeCreated.ToString('HH:mm:ss')) ID $($_.Id)" }) -join ", " } else { "no TaskScheduler/Operational events readable" }
  $taskStarted = @($events | Where-Object { $_.Id -eq 107 -or $_.Id -eq 100 }).Count -gt 0

  if ($newPid) {
    $delay = [math]::Round(($reviveTime - $killTime).TotalSeconds, 1)
    $state = (Get-ScheduledTask -TaskName $TaskName).State
    $finalId = "pt4-status-" + $stamp
    $final = Invoke-Submit "status" $finalId
    $pass4 = $dead -and ($state -eq "Running") -and ($final.Status -eq "completed")
    Add-Result "4 kill + revive" $(if ($pass4) { "PASS" } else { "FAIL" }) ("kill {0} via {1}; old PID {2} -> new PID {3}; revived {4} ({5}s after kill); task state {6}; events: {7}; post-revive status {8}s (status={9}). {10}" -f $killTime.ToString("HH:mm:ss"), $method, $oldPid, $newPid, $reviveTime.ToString("HH:mm:ss"), $delay, $state, $evText, $final.Seconds, $final.Status, $killNote)
    if (-not $taskStarted) { Write-Warning "Revive happened, but no task-start event (ID 100/107) was found for '$TaskName'." }
  } else {
    Add-Result "4 kill + revive" "FAIL" ("no new watcher PID within $ReviveTimeoutSec s of kill at $($killTime.ToString('HH:mm:ss')) via $method; events: $evText. $killNote")
  }
}

# ---------- Summary ----------
$md = @("# Pressure test $stamp", "", "| Scenario | Result | Detail |", "|---|---|---|")
foreach ($r in $results) { $md += "| $($r.Scenario) | $($r.Result) | $($r.Detail -replace '\|', '/') |" }
$outFile = Join-Path $reports "pressure-test-$stamp.md"
$md -join [Environment]::NewLine | Set-Content -Path $outFile -Encoding UTF8
Write-Host ""
$results | Format-Table -AutoSize -Wrap
Write-Host "Summary written to $outFile"
if (@($results | Where-Object { $_.Result -eq "FAIL" }).Count -gt 0) { exit 1 }
exit 0
