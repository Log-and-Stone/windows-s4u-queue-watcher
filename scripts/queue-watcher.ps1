param(
  [string]$RepoDir = "C:\QueueWatcher",
  [int]$PollSeconds = 5,
  [string]$WorkerHost = "worker-gpu-pc",
  [string]$WorkerRepoDir = "C:\QueueWatcher",
  [string]$MutexName = "Local\Windows-S4U-Queue-Watcher"
)
$ErrorActionPreference = "Stop"

# Optional config.json in the repo root fills in any parameter not passed on the command line.
$configPath = Join-Path $RepoDir "config.json"
if (Test-Path $configPath) {
  try {
    $cfg = Get-Content -Path $configPath -Raw | ConvertFrom-Json
    if (-not $PSBoundParameters.ContainsKey("PollSeconds") -and $cfg.poll_seconds) { $PollSeconds = [int]$cfg.poll_seconds }
    if (-not $PSBoundParameters.ContainsKey("WorkerHost") -and $cfg.worker_ssh_host) { $WorkerHost = [string]$cfg.worker_ssh_host }
    if (-not $PSBoundParameters.ContainsKey("WorkerRepoDir") -and $cfg.worker_repo_dir) { $WorkerRepoDir = [string]$cfg.worker_repo_dir }
  } catch {
    Write-Warning "Could not read $configPath; using defaults. $($_.Exception.Message)"
  }
}

$queueDir   = Join-Path $RepoDir "queue"
$inboxDir   = Join-Path $queueDir "inbox"
$doneDir    = Join-Path $queueDir "done"
$reportsDir = Join-Path $RepoDir "reports"
$logPath    = Join-Path $queueDir "watcher.log"
$pidPath    = Join-Path $queueDir "watcher.pid"
$runnerPath = Join-Path $RepoDir "scripts\runner.ps1"

New-Item -ItemType Directory -Force -Path $queueDir, $inboxDir, $doneDir, $reportsDir | Out-Null

function Write-Log([string]$msg) {
  $ts = (Get-Date).ToString("yyyy-MM-ddTHH:mm:ss.fffK")
  Add-Content -Path $logPath -Value "[$ts] $msg" -Encoding UTF8
}

# Single-instance guard using a named local Mutex.
# A "Local\" mutex is scoped to the logon session. The S4U task and every safety-net
# relaunch of it run in session 0, so they all see the same mutex. If a duplicate
# starts, it logs and exits 0, which keeps the task in the Running state.
$createdNew = $false
$mutex = New-Object System.Threading.Mutex($true, $MutexName, [ref]$createdNew)
if (-not $createdNew) {
  Write-Log "Another Windows S4U Queue Watcher instance is already running (PID $(Get-Content $pidPath -ErrorAction SilentlyContinue)). Exiting."
  exit 0
}

try {
  $PID | Set-Content -Path $pidPath -Encoding ASCII
  $sessionId = (Get-Process -Id $PID).SessionId
  Write-Log ("Windows S4U Queue Watcher started (PID=" + $PID + ", session=" + $sessionId + ", user=" + $env:USERDOMAIN + "\" + $env:USERNAME + ", poll=" + $PollSeconds + "s).")

  $allowedTypes = @("demo", "gpu-and-disk", "gpu-and-disk-sim-offline", "readback", "status")

  function Write-RejectionReport([string]$jobId, [string]$jobTypeRaw, [string]$reason) {
    $now = (Get-Date).ToString("yyyy-MM-ddTHH:mm:ss.fffK")
    $hostName = (hostname)
    $rep = [ordered]@{
      job_id            = $jobId
      job_type          = $jobTypeRaw
      generated_at      = $now
      computer          = $hostName
      overall_status    = "rejected"
      reason            = $reason
      allowed_job_types = $allowedTypes
    }
    $jsonOut = Join-Path $reportsDir "$jobId-report.json"
    $mdOut   = Join-Path $reportsDir "$jobId-report.md"
    $rep | ConvertTo-Json -Depth 6 | Set-Content -Path $jsonOut -Encoding UTF8
    $md = @(
      "# Two-PC Job Report: $jobId",
      "",
      "- **Overall status:** rejected",
      "- **Generated:** $now",
      "- **Host:** $hostName",
      "- **Requested job_type:** $jobTypeRaw",
      "- **Reason:** $reason",
      "- **Allowed job types:** " + ($allowedTypes -join ", ")
    )
    $md -join [Environment]::NewLine | Set-Content -Path $mdOut -Encoding UTF8
  }

  function Write-FailureReport([string]$jobId, [string]$jobType, [string]$reason) {
    $now = (Get-Date).ToString("yyyy-MM-ddTHH:mm:ss.fffK")
    $rep = [ordered]@{
      job_id         = $jobId
      job_type       = $jobType
      generated_at   = $now
      computer       = (hostname)
      overall_status = "failed"
      reason         = $reason
    }
    $rep | ConvertTo-Json -Depth 6 | Set-Content -Path (Join-Path $reportsDir "$jobId-report.json") -Encoding UTF8
    @("# Two-PC Job Report: $jobId", "", "- **Overall status:** failed", "- **Generated:** $now", "- **Reason:** $reason") -join [Environment]::NewLine |
      Set-Content -Path (Join-Path $reportsDir "$jobId-report.md") -Encoding UTF8
  }

  while ($true) {
    try {
      $files = Get-ChildItem -Path $inboxDir -Filter "*.json" -File -ErrorAction SilentlyContinue | Sort-Object CreationTimeUtc
      foreach ($file in $files) {
        $raw = $null
        for ($attempt = 0; $attempt -lt 3; $attempt++) {
          try {
            $raw = Get-Content -Path $file.FullName -Raw -ErrorAction Stop
            break
          } catch {
            Start-Sleep -Milliseconds 200
          }
        }
        if ($null -eq $raw) {
          Write-Log "Could not read $($file.Name); skipping for next poll."
          continue
        }

        $req = $null
        try {
          $req = $raw | ConvertFrom-Json -ErrorAction Stop
        } catch {
          $safeId = "invalid-json-" + (Get-Date -Format "yyyyMMdd-HHmmss")
          Write-RejectionReport $safeId "<unparseable>" "Request file $($file.Name) is not valid JSON."
          Move-Item -Path $file.FullName -Destination (Join-Path $doneDir "$safeId-rejected.json") -Force
          Write-Log "REJECTED $($file.Name) -> $safeId (invalid JSON)."
          continue
        }

        $jobId = if ($null -ne $req.job_id) { [string]$req.job_id } else { "" }
        $jobType = if ($null -ne $req.job_type) { [string]$req.job_type } else { "" }

        if ($jobId -notmatch '^[A-Za-z0-9_-]{1,64}$') {
          $safeId = "invalid-id-" + (Get-Date -Format "yyyyMMdd-HHmmss")
          Write-RejectionReport $safeId $jobType "job_id must match ^[A-Za-z0-9_-]{1,64}$."
          Move-Item -Path $file.FullName -Destination (Join-Path $doneDir "$safeId-rejected.json") -Force
          Write-Log "REJECTED $($file.Name) -> $safeId (invalid job_id)."
          continue
        }

        if ($allowedTypes -notcontains $jobType) {
          Write-RejectionReport $jobId $jobType "Job type '$jobType' is not in the allowed whitelist."
          Move-Item -Path $file.FullName -Destination (Join-Path $doneDir "$jobId-rejected.json") -Force
          Write-Log "REJECTED job_id=$jobId job_type=$jobType (not whitelisted)."
          continue
        }

        Write-Log "DISPATCH job_id=$jobId job_type=$jobType"
        $runnerArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $runnerPath, "-JobId", $jobId, "-RepoDir", $RepoDir, "-WorkerHost", $WorkerHost, "-WorkerRepoDir", $WorkerRepoDir)
        switch ($jobType) {
          "demo"                     { $runnerArgs += @("-Action", "run",    "-JobType", "demo") }
          "gpu-and-disk"             { $runnerArgs += @("-Action", "run",    "-JobType", "gpu-and-disk") }
          "gpu-and-disk-sim-offline" { $runnerArgs += @("-Action", "run",    "-JobType", "gpu-and-disk", "-SimulateWorkerOffline") }
          "readback"                 { $runnerArgs += @("-Action", "run",    "-JobType", "readback") }
          "status"                   { $runnerArgs += @("-Action", "status", "-JobType", "status") }
        }

        $exitCode = $null
        try {
          $ErrorActionPreference = "Continue"
          $runOut = & powershell.exe @runnerArgs 2>&1
          $exitCode = $LASTEXITCODE
          $ErrorActionPreference = "Stop"
        } catch {
          $ErrorActionPreference = "Stop"
          Write-Log "ERROR job_id=$jobId runner threw: $($_.Exception.Message)"
        }

        # Always leave the submitter a report, even if the runner died before writing one.
        $jsonReport = Join-Path $reportsDir "$jobId-report.json"
        $mdReport   = Join-Path $reportsDir "$jobId-report.md"
        if (-not ((Test-Path $jsonReport) -and (Test-Path $mdReport))) {
          Write-FailureReport $jobId $jobType "Runner exited with code $exitCode and wrote no report. See queue\watcher.log."
        }

        try {
          Move-Item -Path $file.FullName -Destination (Join-Path $doneDir "$jobId.json") -Force -ErrorAction Stop
        } catch {
          Write-Log "Could not move $($file.Name) to done: $($_.Exception.Message)"
        }
        Write-Log "DONE job_id=$jobId job_type=$jobType exit=$exitCode"
      }
    } catch {
      # One bad poll must not kill the watcher.
      $ErrorActionPreference = "Stop"
      Write-Log "POLL ERROR: $($_.Exception.Message)"
    }
    Start-Sleep -Seconds $PollSeconds
  }
} finally {
  Write-Log "Windows S4U Queue Watcher stopping (PID=$PID)."
  try { Remove-Item -Path $pidPath -Force -ErrorAction SilentlyContinue } catch {}
  try { $mutex.ReleaseMutex() } catch {}
  $mutex.Dispose()
}
