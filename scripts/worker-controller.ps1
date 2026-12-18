param(
  [Parameter(Mandatory=$true)][string]$JobId,
  [ValidateSet("schedule-test","disk-space")][string]$Task = "schedule-test",
  [string]$RepoDir = "C:\QueueWatcher"
)
$ErrorActionPreference = "Stop"

if ($JobId -notmatch '^[A-Za-z0-9_-]{1,64}$') {
  throw "Invalid JobId '$JobId'. Must match ^[A-Za-z0-9_-]{1,64}$."
}

$jobsDir = Join-Path $RepoDir "jobs"
New-Item -ItemType Directory -Force -Path $jobsDir | Out-Null
$recordPath = Join-Path $jobsDir "$JobId-controller.json"

function Get-GitVersion([string]$dir) {
  $branch = (git -C $dir rev-parse --abbrev-ref HEAD 2>$null)
  $sha    = (git -C $dir rev-parse --short HEAD 2>$null)
  if ($sha) { return "$branch@$sha" }
  return "unknown"
}

$start = Get-Date
$status = "completed"
try {
  switch ($Task) {
    "disk-space" {
      $drive = (Get-Item $RepoDir).PSDrive
      $result = [ordered]@{
        drive        = $drive.Name + ":"
        free_gb      = [math]::Round($drive.Free / 1GB, 2)
        used_gb      = [math]::Round($drive.Used / 1GB, 2)
        computer     = (hostname)
      }
    }
    default {
      Start-Sleep -Milliseconds 500
      $result = [ordered]@{
        message  = "Controller schedule test ran."
        computer = (hostname)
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
  role         = "coordinator"
  task         = $Task
  status       = $status
  started_at   = $start.ToString("yyyy-MM-ddTHH:mm:ss.fffK")
  ended_at     = $end.ToString("yyyy-MM-ddTHH:mm:ss.fffK")
  duration_sec = [math]::Round(($end - $start).TotalSeconds, 3)
  result       = $result
}
$record | ConvertTo-Json -Depth 6 | Set-Content -Path $recordPath -Encoding UTF8
$record | ConvertTo-Json -Depth 6
