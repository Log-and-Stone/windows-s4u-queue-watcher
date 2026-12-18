param(
  [Parameter(Mandatory=$true)][string]$JobId,
  [ValidateSet("gpu-check","gpu-memory","write-readback")][string]$Task = "gpu-check",
  [string]$RepoDir = "C:\QueueWatcher"
)
$ErrorActionPreference = "Stop"

if ($JobId -notmatch '^[A-Za-z0-9_-]{1,64}$') {
  throw "Invalid JobId '$JobId'. Must match ^[A-Za-z0-9_-]{1,64}$."
}

$jobsDir = Join-Path $RepoDir "jobs"
New-Item -ItemType Directory -Force -Path $jobsDir | Out-Null
$recordPath = Join-Path $jobsDir "$JobId-worker.json"

function Get-GitVersion([string]$dir) {
  $branch = (git -C $dir rev-parse --abbrev-ref HEAD 2>$null)
  $sha    = (git -C $dir rev-parse --short HEAD 2>$null)
  if ($sha) { return "$branch@$sha" }
  return "unknown"
}

function Get-GpuInfo {
  $smi = Get-Command nvidia-smi -ErrorAction SilentlyContinue
  if (-not $smi) {
    $fallback = Join-Path $env:SystemRoot "System32\nvidia-smi.exe"
    if (Test-Path $fallback) { $smi = $fallback } else { return $null }
  } else {
    $smi = $smi.Source
  }
  $line = (& $smi --query-gpu=name,memory.total,memory.used,memory.free --format=csv,noheader,nounits 2>$null | Select-Object -First 1)
  if (-not $line) { return $null }
  $p = $line.Split(",") | ForEach-Object { $_.Trim() }
  return [ordered]@{
    name            = $p[0]
    memory_total_mb = $p[1]
    memory_used_mb  = $p[2]
    memory_free_mb  = $p[3]
  }
}

$start = Get-Date
$status = "completed"
try {
  switch ($Task) {
    "write-readback" {
      $payloadPath = Join-Path $jobsDir "$JobId-worker-payload.txt"
      $payload = "readback payload for $JobId from " + (hostname) + " at " + $start.ToString("o")
      [System.IO.File]::WriteAllText($payloadPath, $payload, [System.Text.UTF8Encoding]::new($false))
      $result = [ordered]@{
        payload_file = $payloadPath
        sha256       = (Get-FileHash -Path $payloadPath -Algorithm SHA256).Hash
      }
    }
    "gpu-memory" {
      $gpu = Get-GpuInfo
      if ($gpu) { $result = $gpu } else { $result = [ordered]@{ gpu = "none detected (nvidia-smi not found)" } }
    }
    default {
      Start-Sleep -Milliseconds 500
      $gpu = Get-GpuInfo
      $result = [ordered]@{
        message = "Worker GPU check ran."
        gpu     = if ($gpu) { $gpu.name } else { "none detected (nvidia-smi not found)" }
      }
    }
  }
} catch {
  $status = "failed"
  $result = [ordered]@{ error = $_.Exception.Message }
}
$end = Get-Date

$record = [ordered]@{
  job_id       = $JobId
  git_version  = (Get-GitVersion $RepoDir)
  computer     = (hostname)
  role         = "gpu-worker"
  task         = $Task
  status       = $status
  started_at   = $start.ToString("yyyy-MM-ddTHH:mm:ss.fffK")
  ended_at     = $end.ToString("yyyy-MM-ddTHH:mm:ss.fffK")
  duration_sec = [math]::Round(($end - $start).TotalSeconds, 3)
  result       = $result
}
$json = $record | ConvertTo-Json -Depth 6
$json | Set-Content -Path $recordPath -Encoding UTF8
# runner.ps1 reads this JSON from stdout over SSH.
Write-Output $json
