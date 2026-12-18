<#
.SYNOPSIS
  One-time Administrator setup for the Windows S4U Queue Watcher scheduled task.

.DESCRIPTION
  Registers (or updates) a scheduled task that runs queue-watcher.ps1 as the given
  user with LogonType S4U and RunLevel Limited. S4U runs the watcher in session 0,
  detached from the desktop, so console closes and Store/MSIX app updates cannot
  send it a Ctrl+C (exit code 0xC000013A).

  A repeating safety-net trigger re-launches the task every few minutes. Combined
  with MultipleInstances = IgnoreNew and the watcher's own mutex, a duplicate
  launch is a no-op while the watcher is alive, and a dead watcher comes back
  within one interval.

  Also enables the Microsoft-Windows-TaskScheduler/Operational event log so a
  future exit has an exact timestamp and event ID.

  Needs elevation once. After that the watcher itself runs without admin rights.
  Uses the built-in Windows PowerShell (powershell.exe), not Microsoft Store pwsh.

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\install-watcher-task.ps1 -SelfElevate
#>
param(
  [string]$TaskName = "Windows S4U Queue Watcher",
  [string]$RepoDir = "C:\QueueWatcher",
  [string]$UserId = "$env:USERDOMAIN\$env:USERNAME",
  [ValidateRange(1, 1439)][int]$SafetyNetMinutes = 5,
  [switch]$SelfElevate
)

$ErrorActionPreference = "Stop"
$logName = "Microsoft-Windows-TaskScheduler/Operational"
$psExe = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"

function Test-Elevated {
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  return ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-Elevated)) {
  if (-not $SelfElevate) {
    Write-Error "Registering an S4U task needs Administrator rights. Re-run from an elevated PowerShell, or add -SelfElevate to get a single UAC prompt."
    exit 1
  }
  $elevateArgs = @(
    "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$PSCommandPath`"",
    "-TaskName", "`"$TaskName`"", "-RepoDir", "`"$RepoDir`"", "-UserId", "`"$UserId`"",
    "-SafetyNetMinutes", "$SafetyNetMinutes"
  )
  Write-Host "Not elevated. Asking Windows for a single UAC approval..."
  $p = Start-Process -FilePath $psExe -Verb RunAs -Wait -PassThru -ArgumentList $elevateArgs
  exit $p.ExitCode
}

$watcherScript = Join-Path $RepoDir "scripts\queue-watcher.ps1"
if (-not (Test-Path $watcherScript)) {
  Write-Error "Watcher script not found at $watcherScript. Copy the repo to $RepoDir first, or pass -RepoDir."
  exit 1
}

# 1. Diagnostics log
& "$env:SystemRoot\System32\wevtutil.exe" sl $logName /e:true
if ($LASTEXITCODE -ne 0) {
  Write-Warning "Could not enable $logName (wevtutil exit $LASTEXITCODE). The task will still be installed."
}
$logEnabled = ((& "$env:SystemRoot\System32\wevtutil.exe" gl $logName) | Select-String "enabled:\s*true") -ne $null

# 2. Stop any existing instance before changing it
$existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($existing) {
  Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
  Start-Sleep -Seconds 2
}

# 3. Build the task
$action = New-ScheduledTaskAction -Execute $psExe `
  -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$watcherScript`" -RepoDir `"$RepoDir`"" `
  -WorkingDirectory $RepoDir

$principal = New-ScheduledTaskPrincipal -UserId $UserId -LogonType S4U -RunLevel Limited

$logonTrigger = New-ScheduledTaskTrigger -AtLogOn -User $UserId

# Repeating trigger. Windows caps RepetitionDuration, so repeat for one day and
# let the daily trigger restart the repetition each day.
$netTrigger = New-ScheduledTaskTrigger -Daily -At "00:00"
$netTrigger.Repetition = (New-ScheduledTaskTrigger -Once -At "00:00" `
  -RepetitionInterval (New-TimeSpan -Minutes $SafetyNetMinutes) `
  -RepetitionDuration (New-TimeSpan -Days 1)).Repetition

$settings = New-ScheduledTaskSettingsSet `
  -ExecutionTimeLimit ([TimeSpan]::Zero) `
  -AllowStartIfOnBatteries `
  -DontStopIfGoingOnBatteries `
  -StartWhenAvailable `
  -MultipleInstances IgnoreNew `
  -RestartCount 3 `
  -RestartInterval (New-TimeSpan -Minutes 1)

Register-ScheduledTask -TaskName $TaskName -Action $action -Principal $principal `
  -Trigger @($logonTrigger, $netTrigger) -Settings $settings -Force | Out-Null

# 4. Start and verify
Start-ScheduledTask -TaskName $TaskName
Start-Sleep -Seconds 5

$task = Get-ScheduledTask -TaskName $TaskName
$info = Get-ScheduledTaskInfo -TaskName $TaskName
$pidPath = Join-Path $RepoDir "queue\watcher.pid"
$watcherPid = if (Test-Path $pidPath) { (Get-Content $pidPath -Raw).Trim() } else { $null }
$alive = $false
if ($watcherPid -match '^\d+$') { $alive = [bool](Get-Process -Id ([int]$watcherPid) -ErrorAction SilentlyContinue) }
$count = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
  Where-Object { $_.CommandLine -like "*queue-watcher.ps1*" }).Count

[pscustomobject]@{
  TaskName            = $task.TaskName
  State               = $task.State
  LogonType           = $task.Principal.LogonType
  RunLevel            = $task.Principal.RunLevel
  UserId              = $task.Principal.UserId
  Execute             = $task.Actions[0].Execute
  WorkingDirectory    = $task.Actions[0].WorkingDirectory
  Triggers            = ($task.Triggers | ForEach-Object { $_.CimClass.CimClassName + $(if ($_.Repetition.Interval) { " every " + $_.Repetition.Interval } else { "" }) }) -join "; "
  ExecutionTimeLimit  = $task.Settings.ExecutionTimeLimit
  MultipleInstances   = $task.Settings.MultipleInstances
  StartWhenAvailable  = $task.Settings.StartWhenAvailable
  RestartCount        = $task.Settings.RestartCount
  LastTaskResult      = $info.LastTaskResult
  WatcherPid          = $watcherPid
  WatcherPidAlive     = $alive
  WatcherProcessCount = $count
  OperationalLogOn    = $logEnabled
} | Format-List

if ($task.State -eq "Running" -and $alive -and $count -eq 1) { exit 0 }
Write-Warning "Task registered, but the watcher is not confirmed healthy yet. Check $RepoDir\queue\watcher.log."
exit 2
