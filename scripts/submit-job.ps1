param(
  [Parameter(Mandatory=$true)][string]$JobType,
  [string]$JobId = "",
  [int]$TimeoutSec = 120,
  [string]$RepoDir = "C:\QueueWatcher"
)
$ErrorActionPreference = "Stop"

if (-not $JobId) {
  $safePrefix = ($JobType -replace '[^A-Za-z0-9_-]', '')
  if (-not $safePrefix) { $safePrefix = "job" }
  if ($safePrefix.Length -gt 24) { $safePrefix = $safePrefix.Substring(0, 24) }
  $JobId = "$safePrefix-" + (Get-Date -Format "yyyyMMdd-HHmmss") + "-" + (Get-Random -Minimum 100 -Maximum 999)
}
if ($JobId -notmatch '^[A-Za-z0-9_-]{1,64}$') {
  throw "Invalid JobId '$JobId'. Must match ^[A-Za-z0-9_-]{1,64}$."
}

$inboxDir   = Join-Path $RepoDir "queue\inbox"
$reportsDir = Join-Path $RepoDir "reports"
$reqPath    = Join-Path $inboxDir "$JobId.json"
$jsonReport = Join-Path $reportsDir "$JobId-report.json"
$mdReport   = Join-Path $reportsDir "$JobId-report.md"

$payload = [ordered]@{
  job_id   = $JobId
  job_type = $JobType
} | ConvertTo-Json -Compress

# Write directly in a single call (compatible with write/create-only ACL on inbox)
[System.IO.File]::WriteAllText($reqPath, $payload, [System.Text.UTF8Encoding]::new($false))
Write-Output ("Submitted job_id=" + $JobId + " job_type=" + $JobType + " -> waiting up to " + $TimeoutSec + "s for report...")

$deadline = (Get-Date).AddSeconds($TimeoutSec)
while ((Get-Date) -lt $deadline) {
  if ((Test-Path $jsonReport) -and (Test-Path $mdReport)) {
    $mdLen = (Get-Item $mdReport -ErrorAction SilentlyContinue).Length
    if ($mdLen -gt 0) {
      $mdText = Get-Content -Path $mdReport -Raw
      $repObj = Get-Content -Path $jsonReport -Raw | ConvertFrom-Json
      Write-Output ""
      Write-Output $mdText
      Write-Output ""
      Write-Output "JSON report: $jsonReport"
      if ($repObj.overall_status -eq "rejected" -or $repObj.overall_status -eq "failed") {
        exit 2
      }
      exit 0
    }
  }
  Start-Sleep -Seconds 1
}

Write-Error ("Timed out after " + $TimeoutSec + "s waiting for report " + $jsonReport + ". Is the Windows S4U Queue Watcher running?")
exit 1

