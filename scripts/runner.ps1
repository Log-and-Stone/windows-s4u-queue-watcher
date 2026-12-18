param(
  [ValidateSet("run","status")][string]$Action = "run",
  [ValidateSet("demo","gpu-and-disk","readback","status")][string]$JobType = "demo",
  [string]$JobId = "",
  [string]$WorkerHost = "worker-gpu-pc",
  [string]$RepoDir = "C:\QueueWatcher",
  [string]$WorkerRepoDir = "C:\QueueWatcher",
  [switch]$SimulateWorkerOffline
)
$ErrorActionPreference = "Stop"

if ($JobType -eq "status") { $Action = "status" }

if (-not $JobId) {
  if ($Action -eq "status") { throw "Specify -JobId when using -Action status." }
  $JobId = "job-" + (Get-Date -Format "yyyyMMdd-HHmmss")
}
if ($JobId -notmatch '^[A-Za-z0-9_-]{1,64}$') {
  throw "Invalid JobId '$JobId'. Must match ^[A-Za-z0-9_-]{1,64}$."
}

$jobsDir = Join-Path $RepoDir "jobs"
$reportsDir = Join-Path $RepoDir "reports"
New-Item -ItemType Directory -Force -Path $jobsDir, $reportsDir | Out-Null

$sshCfg = Join-Path $env:USERPROFILE ".ssh\config"
$sshBaseArgs = @()
if (Test-Path $sshCfg) { $sshBaseArgs += @("-F", $sshCfg) }
$sshBaseArgs += @("-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "ConnectTimeout=8")

$controllerRecordPath = Join-Path $jobsDir "$JobId-controller.json"
$workerRecordPath  = Join-Path $jobsDir "$JobId-worker.json"
$lf = [string][char]10

function Read-JsonIfExists([string]$p) {
  if (Test-Path $p) { return (Get-Content $p -Raw | ConvertFrom-Json) }
  return $null
}

function Write-CombinedReport($jobId, $jobType, $controllerRec, $workerRec, $simulatedOffline) {
  $overlap = $false
  if ($controllerRec -and $workerRec -and $controllerRec.started_at -and $controllerRec.ended_at -and $workerRec.started_at -and $workerRec.ended_at) {
    $sStart = [datetimeoffset]::Parse($controllerRec.started_at)
    $sEnd   = [datetimeoffset]::Parse($controllerRec.ended_at)
    $rStart = [datetimeoffset]::Parse($workerRec.started_at)
    $rEnd   = [datetimeoffset]::Parse($workerRec.ended_at)
    $overlap = ($sStart -lt $rEnd) -and ($rStart -lt $sEnd)
  }

  $controllerDefaultTask = switch ($jobType) {
    "gpu-and-disk" { "disk-space" }
    "readback"     { "readback-verify" }
    "status"       { "system-status" }
    default        { "schedule-test" }
  }
  $workerDefaultTask = switch ($jobType) {
    "gpu-and-disk" { "gpu-memory" }
    "readback"     { "write-readback" }
    "status"       { "ssh-status" }
    default        { "gpu-check" }
  }

  $completed = @()
  $pending   = @()
  if ($controllerRec -and $controllerRec.status -eq "completed") { $completed += "$($controllerRec.computer) ($($controllerRec.task))" } else { $pending += "Controller-PC ($controllerDefaultTask)" }
  if ($workerRec  -and $workerRec.status  -eq "completed") { $completed += "$($workerRec.computer) ($($workerRec.task))" }   else { $pending += "Worker-GPU-PC ($workerDefaultTask)" }

  $overall = if ($pending.Count -eq 0) { "completed" } elseif ($completed.Count -gt 0) { "partial" } else { "pending" }
  $combined = [ordered]@{
    job_id            = $jobId
    job_type          = $jobType
    generated_at      = (Get-Date).ToString("yyyy-MM-ddTHH:mm:ss.fffK")
    overall_status    = $overall
    parallel_overlap  = $overlap
    simulated_offline = [bool]$simulatedOffline
    completed_tasks   = $completed
    pending_tasks     = $pending
    coordinator_job   = $controllerRec
    gpu_worker_job    = $workerRec
  }

  $jsonOut = Join-Path $reportsDir "$jobId-report.json"
  $mdOut   = Join-Path $reportsDir "$jobId-report.md"
  $combined | ConvertTo-Json -Depth 8 | Set-Content -Path $jsonOut -Encoding UTF8

  $md = @()
  $md += "# Two-PC Job Report: $jobId"
  $md += ""
  $md += "- **Job type:** $jobType"
  $md += "- **Overall status:** $overall"
  $md += "- **Generated:** $($combined.generated_at)"
  $md += "- **Parallel overlap proven:** $overlap"
  if ($simulatedOffline) { $md += "- **Failure simulation:** Worker-GPU-PC forced unreachable (192.0.2.1)" }
  $md += "- **Completed:** " + ($(if ($completed.Count) { $completed -join ", " } else { "none" }))
  $md += "- **Pending:** " + ($(if ($pending.Count) { $pending -join ", " } else { "none" }))
  $md += ""
  $md += "## Coordinator (Controller-PC)"
  if ($controllerRec) {
    $md += "- Host: $($controllerRec.computer) | Task: $($controllerRec.task) | Version: $($controllerRec.git_version) | Status: $($controllerRec.status)"
    $md += "- Window: $($controllerRec.started_at) -> $($controllerRec.ended_at) ($($controllerRec.duration_sec)s)"
    $md += "- Result: " + ($controllerRec.result | ConvertTo-Json -Compress -Depth 6)
  } else {
    $md += "- Status: pending (no record)"
  }
  $md += ""
  $md += "## GPU Worker (Worker-GPU-PC)"
  if ($workerRec) {
    $md += "- Host: $($workerRec.computer) | Task: $($workerRec.task) | Version: $($workerRec.git_version) | Status: $($workerRec.status)"
    $md += "- Window: $($workerRec.started_at) -> $($workerRec.ended_at) ($($workerRec.duration_sec)s)"
    $md += "- Result: " + ($workerRec.result | ConvertTo-Json -Compress -Depth 6)
  } else {
    $md += "- Status: pending (unreachable or not yet run)"
  }
  $md += ""
  if ($pending.Count -gt 0) {
    $md += "## Next Step (Idempotent Check / Resume)"
    $md += "powershell -NoProfile -ExecutionPolicy Bypass -File $RepoDir\scripts\submit-job.ps1 -JobType status"
  }
  $md -join [Environment]::NewLine | Set-Content -Path $mdOut -Encoding UTF8
  return $combined
}

if ($Action -eq "status") {
  $controllerRec = Read-JsonIfExists $controllerRecordPath
  $workerRec  = Read-JsonIfExists $workerRecordPath
  if (-not $workerRec -or $workerRec.status -ne "completed") {
    $ErrorActionPreference = "Continue"
    $psSnippet = "if (Test-Path '$WorkerRepoDir\jobs\$JobId-worker.json') { Get-Content '$WorkerRepoDir\jobs\$JobId-worker.json' -Raw }"
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($psSnippet))
    $out = & ssh @sshBaseArgs $WorkerHost "powershell -NoProfile -EncodedCommand $enc" 2>$null
    $rCheckCode = $LASTEXITCODE
    $ErrorActionPreference = "Stop"
    $joined = ($out -join $lf).Trim()
    $idx = $joined.IndexOf("{")
    if ($rCheckCode -eq 0 -and $idx -ge 0) {
      $jsonTxt = $joined.Substring($idx)
      $jsonTxt | Set-Content -Path $workerRecordPath -Encoding UTF8
      $workerRec = $jsonTxt | ConvertFrom-Json
    }
  }

  # If no prior records exist for this JobId, perform a live two-PC status check
  if (-not $controllerRec -and -not $workerRec) {
    $sStart = Get-Date
    $gitVer = (git -C $RepoDir rev-parse --short HEAD 2>$null)
    $gitBranch = (git -C $RepoDir rev-parse --abbrev-ref HEAD 2>$null)
    $reportCount = (Get-ChildItem -Path $reportsDir -Filter "*-report.json" -ErrorAction SilentlyContinue | Measure-Object).Count
    $watcherPidPath = Join-Path $RepoDir "queue\watcher.pid"
    $watcherRunning = $false
    $watcherPid = $null
    if (Test-Path $watcherPidPath) {
      $watcherPid = (Get-Content $watcherPidPath -Raw).Trim()
      if ($watcherPid -match '^\d+$' -and (Get-Process -Id ([int]$watcherPid) -ErrorAction SilentlyContinue)) {
        $watcherRunning = $true
      }
    }
    $sEnd = Get-Date
    $controllerRec = [ordered]@{
      job_id       = $JobId
      git_version  = "$gitBranch@$gitVer"
      computer     = (hostname)
      role         = "coordinator"
      task         = "system-status"
      status       = "completed"
      started_at   = $sStart.ToString("yyyy-MM-ddTHH:mm:ss.fffK")
      ended_at     = $sEnd.ToString("yyyy-MM-ddTHH:mm:ss.fffK")
      duration_sec = [math]::Round(($sEnd - $sStart).TotalSeconds, 3)
      result       = [ordered]@{
        watcher_running = $watcherRunning
        watcher_pid     = $watcherPid
        reports_count   = $reportCount
        ssh_strict_mode = $true
      }
    }

    $rStart = Get-Date
    $ErrorActionPreference = "Continue"
    $statusSnippet = "Write-Output ((hostname) + '|' + (git -C '$WorkerRepoDir' rev-parse --abbrev-ref HEAD) + '@' + (git -C '$WorkerRepoDir' rev-parse --short HEAD))"
    $encStatus = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($statusSnippet))
    $rOut = & ssh @sshBaseArgs $WorkerHost "powershell -NoProfile -EncodedCommand $encStatus" 2>&1
    $rCode = $LASTEXITCODE
    $ErrorActionPreference = "Stop"
    $rEnd = Get-Date
    if ($rCode -eq 0) {
      $line = ($rOut | Where-Object { $_ -match '\|' } | Select-Object -Last 1).ToString().Trim()
      $rParts = $line.Split("|")
      $workerRec = [ordered]@{
        job_id       = $JobId
        git_version  = if ($rParts.Count -ge 2) { $rParts[1] } else { "unknown" }
        computer     = if ($rParts.Count -ge 1) { $rParts[0] } else { "Worker-GPU-PC" }
        role         = "gpu-worker"
        task         = "ssh-status"
        status       = "completed"
        started_at   = $rStart.ToString("yyyy-MM-ddTHH:mm:ss.fffK")
        ended_at     = $rEnd.ToString("yyyy-MM-ddTHH:mm:ss.fffK")
        duration_sec = [math]::Round(($rEnd - $rStart).TotalSeconds, 3)
        result       = [ordered]@{
          ssh_reachable = $true
          hostname      = $rParts[0]
        }
      }
    } else {
      $workerRec = [ordered]@{
        job_id       = $JobId
        git_version  = "unknown"
        computer     = "Worker-GPU-PC"
        role         = "gpu-worker"
        task         = "ssh-status"
        status       = "pending"
        started_at   = $rStart.ToString("yyyy-MM-ddTHH:mm:ss.fffK")
        ended_at     = $rEnd.ToString("yyyy-MM-ddTHH:mm:ss.fffK")
        duration_sec = [math]::Round(($rEnd - $rStart).TotalSeconds, 3)
        result       = [ordered]@{ ssh_reachable = $false; error = ($rOut -join " ") }
      }
    }
  }

  $rep = Write-CombinedReport $JobId "status" $controllerRec $workerRec $SimulateWorkerOffline
  $rep | ConvertTo-Json -Depth 8
  exit 0
}

if ($JobType -eq "readback") {
  # Step 1: Run write-readback on Worker-GPU-PC
  $workerRec = Read-JsonIfExists $workerRecordPath
  if (-not $workerRec -or $workerRec.status -ne "completed") {
    $ErrorActionPreference = "Continue"
    $remoteCmd = "powershell -NoProfile -ExecutionPolicy Bypass -File $WorkerRepoDir\scripts\worker-remote.ps1 -JobId $JobId -Task write-readback -RepoDir $WorkerRepoDir"
    $out = & ssh @sshBaseArgs $WorkerHost $remoteCmd 2>&1
    $rCode = $LASTEXITCODE
    $ErrorActionPreference = "Stop"
    if ($rCode -eq 0) {
      $rawText = ($out -join $lf).Trim()
      $idx = $rawText.IndexOf("{")
      if ($idx -ge 0) {
        $jsonPart = $rawText.Substring($idx)
        $jsonPart | Set-Content -Path $workerRecordPath -Encoding UTF8
        $workerRec = $jsonPart | ConvertFrom-Json
      }
    } else {
      $workerRec = [ordered]@{
        job_id       = $JobId
        git_version  = "unknown"
        computer     = "Worker-GPU-PC"
        role         = "gpu-worker"
        task         = "write-readback"
        status       = "failed"
        started_at   = (Get-Date).ToString("yyyy-MM-ddTHH:mm:ss.fffK")
        ended_at     = (Get-Date).ToString("yyyy-MM-ddTHH:mm:ss.fffK")
        duration_sec = 0
        result       = [ordered]@{ error = ($out -join " ") }
      }
    }
  }

  # Step 2: Copy file back to Controller-PC over scp and verify
  $controllerRec = Read-JsonIfExists $controllerRecordPath
  if (-not $controllerRec -or $controllerRec.status -ne "completed") {
    $sStart = Get-Date
    $gitVer = (git -C $RepoDir rev-parse --short HEAD 2>$null)
    $gitBranch = (git -C $RepoDir rev-parse --abbrev-ref HEAD 2>$null)
    $localCopyPath = Join-Path $jobsDir "$JobId-readback.txt"
    $remoteJobs = ($WorkerRepoDir -replace "\\", "/").TrimEnd("/")
    $remoteSrc = $WorkerHost + ":" + $remoteJobs + "/jobs/$JobId-worker-payload.txt"
    try {
      if (-not $workerRec -or $workerRec.status -ne "completed") {
        throw "Worker-GPU-PC write-readback did not complete."
      }
      $ErrorActionPreference = "Continue"
      $scpOut = & scp @sshBaseArgs $remoteSrc $localCopyPath 2>&1
      $scpCode = $LASTEXITCODE
      $ErrorActionPreference = "Stop"
      if ($scpCode -ne 0 -or -not (Test-Path $localCopyPath)) {
        throw ("scp readback failed: " + ($scpOut -join " "))
      }
      $localContent = (Get-Content -Path $localCopyPath -Raw).Trim()
      $localHash = (Get-FileHash -Path $localCopyPath -Algorithm SHA256).Hash
      $expectedHash = $workerRec.result.sha256
      $hashMatch = ($localHash -eq $expectedHash)
      if (-not $hashMatch) {
        throw "SHA-256 mismatch: expected $expectedHash, got $localHash"
      }
      $sEnd = Get-Date
      $controllerRec = [ordered]@{
        job_id       = $JobId
        git_version  = "$gitBranch@$gitVer"
        computer     = (hostname)
        role         = "coordinator"
        task         = "readback-verify"
        status       = "completed"
        started_at   = $sStart.ToString("yyyy-MM-ddTHH:mm:ss.fffK")
        ended_at     = $sEnd.ToString("yyyy-MM-ddTHH:mm:ss.fffK")
        duration_sec = [math]::Round(($sEnd - $sStart).TotalSeconds, 3)
        result       = [ordered]@{
          local_copy_path = $localCopyPath
          sha256          = $localHash
          sha256_matches  = $hashMatch
          content         = $localContent
          passed          = $hashMatch
        }
      }
    } catch {
      $sEnd = Get-Date
      $controllerRec = [ordered]@{
        job_id       = $JobId
        git_version  = "$gitBranch@$gitVer"
        computer     = (hostname)
        role         = "coordinator"
        task         = "readback-verify"
        status       = "failed"
        started_at   = $sStart.ToString("yyyy-MM-ddTHH:mm:ss.fffK")
        ended_at     = $sEnd.ToString("yyyy-MM-ddTHH:mm:ss.fffK")
        duration_sec = [math]::Round(($sEnd - $sStart).TotalSeconds, 3)
        result       = [ordered]@{ error = $_.Exception.Message; passed = $false }
      }
    }
    $controllerRec | ConvertTo-Json -Depth 6 | Set-Content -Path $controllerRecordPath -Encoding UTF8
  }

  $combined = Write-CombinedReport $JobId "readback" $controllerRec $workerRec $false
  $combined | ConvertTo-Json -Depth 8
  exit 0
}

# Action = run (demo or gpu-and-disk): dispatch local and remote jobs in parallel
$controllerTask = if ($JobType -eq "gpu-and-disk") { "disk-space" } else { "schedule-test" }
$workerTask  = if ($JobType -eq "gpu-and-disk") { "gpu-memory" } else { "gpu-check" }

$controllerScript = Join-Path $RepoDir "scripts\worker-controller.ps1"
$localJob = Start-Job -ScriptBlock {
  param($scriptPath, $jid, $taskName, $rdir)
  & powershell -NoProfile -ExecutionPolicy Bypass -File $scriptPath -JobId $jid -Task $taskName -RepoDir $rdir
} -ArgumentList $controllerScript, $JobId, $controllerTask, $RepoDir

$simFlag = if ($SimulateWorkerOffline) { 1 } else { 0 }
$remoteJob = Start-Job -ScriptBlock {
  param($cfgFile, $hostAlias, $jid, $taskName, $remoteDir, $simInt)
  $ErrorActionPreference = "Continue"
  $nl = [string][char]10
  if ($simInt -eq 1) {
    $err = & ssh -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=3 192.0.2.1 hostname 2>&1
    return [ordered]@{ ok = $false; error = "Simulated Worker-GPU-PC unreachable (192.0.2.1): " + ($err -join " ") }
  }
  $sArgs = @()
  if ($cfgFile -and (Test-Path $cfgFile)) { $sArgs += @("-F", $cfgFile) }
  $sArgs += @("-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "ConnectTimeout=8")
  $remoteCmd = "powershell -NoProfile -ExecutionPolicy Bypass -File $remoteDir\scripts\worker-remote.ps1 -JobId $jid -Task $taskName -RepoDir $remoteDir"
  $out = & ssh @sArgs $hostAlias $remoteCmd 2>&1
  if ($LASTEXITCODE -ne 0) {
    return [ordered]@{ ok = $false; error = ($out -join " ") }
  }
  return [ordered]@{ ok = $true; raw = ($out -join $nl) }
} -ArgumentList $sshCfg, $WorkerHost, $JobId, $workerTask, $WorkerRepoDir, $simFlag

Wait-Job -Job @($localJob, $remoteJob) | Out-Null
$localOut  = Receive-Job -Job $localJob
$remoteOut = Receive-Job -Job $remoteJob
Remove-Job -Job @($localJob, $remoteJob) -Force

$controllerRec = Read-JsonIfExists $controllerRecordPath
$workerRec  = $null
if ($remoteOut -and $remoteOut.ok -and $remoteOut.raw) {
  $rawText = $remoteOut.raw.Trim()
  $idx = $rawText.IndexOf("{")
  if ($idx -ge 0) {
    $jsonPart = $rawText.Substring($idx)
    $jsonPart | Set-Content -Path $workerRecordPath -Encoding UTF8
    $workerRec = $jsonPart | ConvertFrom-Json
  }
}
if (-not $workerRec) {
  $workerRec = [ordered]@{
    job_id       = $JobId
    git_version  = "unknown"
    computer     = "Worker-GPU-PC"
    role         = "gpu-worker"
    task         = $workerTask
    status       = "pending"
    started_at   = $null
    ended_at     = $null
    duration_sec = $null
    result       = [ordered]@{ error = if ($remoteOut -and $remoteOut.error) { $remoteOut.error } else { "Worker-GPU-PC unreachable or returned invalid JSON." } }
  }
}

$combined = Write-CombinedReport $JobId $JobType $controllerRec $workerRec $SimulateWorkerOffline
$combined | ConvertTo-Json -Depth 8
