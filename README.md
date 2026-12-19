# Windows S4U Queue Watcher

**Scheduled PowerShell task dies with `0xC000013A` and "Restart on failure" never brings it back?**
This repo fixes that with plain PowerShell: a Task Scheduler task that runs as **S4U**, plus a **5-minute safety-net trigger** with **IgnoreNew**.
It also lets a **sandboxed AI agent that can't SSH out (`WSAEACCES 10013`)** hand jobs to this PC and a second PC through a local file queue (see [openai/codex#61120](https://github.com/openai/codex/issues/61120) and [openai/codex#57671](https://github.com/openai/codex/issues/57671)).

```mermaid
flowchart LR
  B1["BEFORE<br/>Interactive task<br/>'Run only when user is logged on'"] --> B2["Terminal closes or<br/>Store/MSIX update<br/>sends Ctrl+C"] --> B3["Exit 0xC000013A<br/>treated as user cancel"] --> B4["RestartOnFailure<br/>does NOT fire<br/>Watcher stays dead"]
  A1["AFTER<br/>LogonType S4U,<br/>RunLevel Limited<br/>session 0, no stored password"] --> A2["Desktop console<br/>events can't reach it"] --> A3["Trigger every 5 min<br/>+ IgnoreNew<br/>+ named mutex"] --> A4["If it ever dies, back<br/>within ~5 min<br/>(tested: 221.9 s)"]
  B4 -. fix .-> A1
  classDef bad fill:#fde8e8,stroke:#c0392b
  classDef good fill:#e6f7ee,stroke:#1e8e4e
  class B1,B2,B3,B4 bad
  class A1,A2,A3,A4 good
```

**Quick fix (two commands, asks for admin once):**
```powershell
git clone https://github.com/Log-and-Stone/windows-s4u-queue-watcher C:\QueueWatcher
powershell -NoProfile -ExecutionPolicy Bypass -File C:\QueueWatcher\scripts\install-watcher-task.ps1 -SelfElevate
```
No `git`? Use **Code → Download ZIP** on this page and extract it to `C:\QueueWatcher` instead of the clone line.

The installer registers the S4U task, the 5-minute safety net and the logon trigger, sets no time limit, keeps restart-on-failure as a backup, and turns on the Task Scheduler Operational log. It then prints the task state, logon type and watcher PID. Full two-PC setup is in [Quick start](#quick-start).

**Only need the resilience settings, not the queue?** These three lines are the core:
```powershell
# 1. Run detached from the desktop session, as a normal user, with no stored password.
$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType S4U -RunLevel Limited

# 2. Safety net: IgnoreNew means a launch does nothing while the watcher is alive.
$settings  = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -StartWhenAvailable

# 3. Turn on the Task Scheduler log so the next exit has an exact time and event ID.
wevtutil sl Microsoft-Windows-TaskScheduler/Operational /e:true
```
The repeating 5-minute trigger is built by [`scripts/install-watcher-task.ps1`](scripts/install-watcher-task.ps1); see [The fix](#the-fix) below.

MIT · Windows 11 · PowerShell 5.1 (built-in `powershell.exe`) · [Pressure test 4/4](#pressure-test-4-of-4-passed)

It does two jobs:

1. **Keeps a long-running PowerShell watcher alive.** A scheduled task set to "run only when the user is logged on" (Interactive) dies with exit code `0xC000013A` when its console goes away. Task Scheduler treats that code as a user cancel, so "restart on failure" never brings it back. Running the task as **S4U** moves it out of the desktop session, and a **repeating trigger** with **IgnoreNew** restarts it if it ever dies.
2. **Bridges a sandboxed AI agent to a second PC.** The agent drops a JSON job file into a local folder. The watcher picks it up, runs the job on this PC (Controller-PC) and over SSH on a GPU PC (Worker-GPU-PC), and writes a JSON and Markdown report back.

No third-party binaries. Setup needs admin rights once. After that the watcher runs as a normal user.

## The problem

**Silent kills with `0xC000013A`.** `0xC000013A` is `STATUS_CONTROL_C_EXIT`. A task started in the interactive session shares a console with the desktop. When Windows Terminal closes, or a Microsoft Store (MSIX) update shuts down the app that owns that console, Windows sends the process a Ctrl+C. The task ends, and Task Scheduler logs it like someone pressed cancel. `RestartOnFailure` does not fire for that code, so the watcher stays dead until the next logon or a manual start. Nothing pops up to tell you.


**Sandboxed agents can't SSH out.** Some Windows AI agent sandboxes block outbound SSH. In [openai/codex#61120](https://github.com/openai/codex/issues/61120), new Codex Desktop threads fail outbound TCP 22 with Windows error `10013` (access denied), while the same SSH command works from a normal PowerShell. A file queue gets around that: the agent only writes a file, and the watcher does the SSH.

## The fix

Three settings do the work:

```powershell
# 1. Run detached from the desktop session, as a normal user, with no stored password.
$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType S4U -RunLevel Limited

# 2. Safety net: re-launch every 5 minutes. IgnoreNew means a launch does nothing while the watcher is alive.
$settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -StartWhenAvailable

# 3. Turn on the Task Scheduler log so the next exit has an exact time and event ID.
wevtutil sl Microsoft-Windows-TaskScheduler/Operational /e:true
```

The repeating trigger is a daily trigger whose repetition runs every 5 minutes for a day. Inside the watcher, a named mutex (`Local\Windows-S4U-Queue-Watcher`) is a second guard against two copies running at once.

`scripts/install-watcher-task.ps1` sets all of this up, including the logon trigger, no time limit, battery settings, and restart-on-failure (3 tries, 1 minute apart).

## Pressure test: 4 of 4 passed

Tested on the live S4U setup on Windows 11, with no config or script changes during the test. Controller-PC runs the watcher. Worker-GPU-PC is reached over SSH.

| # | Scenario | Result | Numbers |
|---|---|---|---|
| 1 | Rapid-fire burst: 5 jobs back to back, 0 s delay (`status`, `gpu-and-disk`, `status`, `gpu-and-disk`, `status`) | PASS | **30.82 s** total. 5/5 `completed` on both Controller-PC and Worker-GPU-PC. 0 stuck in the inbox. |
| 2 | Concurrent drop: 3 jobs submitted at the same moment | PASS | **10.81 s** wall clock. 3/3 `completed`. No race, no dropped or corrupt reports. |
| 3 | Bad input: non-whitelisted job type, then a valid `status` job | PASS | Rejected in **5 s** with a rejection report. Watcher kept running. Follow-up `status` passed in **6.34 s**. |
| 4 | Kill the watcher, wait for the 5-minute trigger to revive it | PASS | **221.9 s** from kill to the new watcher starting, relaunched by the scheduled trigger (**Event ID 107**). Post-revive `status` job, including SSH to Worker-GPU-PC, passed in **5.35 s**. |

On scenario 4: a non-admin `Stop-Process` against the watcher returned **Access is denied**. That is expected, because the S4U watcher runs in session 0 and a normal desktop session can't kill it. The test stopped the task with `Stop-ScheduledTask` instead, then waited without starting anything by hand.

## Things to know before you use it

- **Use the built-in `powershell.exe`**, at `%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe`, not the Microsoft Store `pwsh`. A Store app update can shut down processes it launched. The installer and the task both use the built-in one.
- **Launch `powershell.exe -File queue-watcher.ps1` directly.** Do not put a wrapper process in front of it: if the watcher dies while a wrapper stays alive, `IgnoreNew` sees the task as still running and blocks the 5-minute recovery trigger.
- **`RestartOnFailure` does not cover `0xC000013A`.** Keep it set, but don't count on it. The real safety net is the repeating trigger plus `IgnoreNew`, with the mutex as backup.
- **S4U has limits on credentials.** Microsoft documents S4U as having "no access to either the network or encrypted files." In practice "network" means signing in to network shares as the user. Keep the queue on a local disk. Don't rely on DPAPI-protected secrets or `ssh-agent` keys, which need an interactive logon or a stored password to unlock. Use a passphrase-less key file with tight ACLs, named by `IdentityFile` in `~/.ssh/config`, and connect with `BatchMode=yes`. `BatchMode=yes` also avoids a known hang when `ssh -i` runs inside a task started by `Start-ScheduledTask` ([Win32-OpenSSH#2448](https://github.com/PowerShell/Win32-OpenSSH/issues/2448)). The runner already passes `BatchMode=yes`, `StrictHostKeyChecking=yes` and `ConnectTimeout=8`.
- **The Task Scheduler log may be off.** Don't assume `Microsoft-Windows-TaskScheduler/Operational` is enabled. Check it, or let the installer enable it. Without it, you won't get an exact time for a future exit.
- **The sandbox still has to write files.** A file queue avoids the SSH `10013` error only if the sandboxed agent can write to the queue folder. At least one commenter on #61120 saw file writes fail with `0x80070005` (access denied). Test a write from inside the sandbox before relying on this. If the agent should only be able to add jobs, give it write/create rights on `queue\inbox` and nothing else. `submit-job.ps1` writes each request in one call, so it works with that kind of permission.
- **Worst-case downtime is one safety-net interval** (5 minutes by default), plus the time the trigger takes to fire.

## Quick start

1. Copy this repo to `C:\QueueWatcher` on Controller-PC and on Worker-GPU-PC. Worker-GPU-PC needs `scripts\worker-remote.ps1` and a `jobs\` folder.

2. Set up key-based SSH from Controller-PC to Worker-GPU-PC. Example `%USERPROFILE%\.ssh\config`:

   ```
   Host worker-gpu-pc
       HostName 198.51.100.10
       User worker
       IdentityFile ~/.ssh/queue_watcher_worker
       IdentitiesOnly yes
       BatchMode yes
       StrictHostKeyChecking yes
   ```

   Use a passphrase-less key and lock the key file down so only your user can read it. Connect once by hand so the host key lands in `known_hosts`. Then check it works without a prompt:

   ```powershell
   ssh -o BatchMode=yes worker-gpu-pc hostname
   ```

3. Optional: copy `config.example.json` to `config.json` and change the worker host or poll interval.

4. Install and start the task. This asks for one UAC approval:

   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File C:\QueueWatcher\scripts\install-watcher-task.ps1 -SelfElevate
   ```

   It prints the task state, logon type, watcher PID and whether the Operational log is on.

5. Submit a job:

   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File C:\QueueWatcher\scripts\submit-job.ps1 -JobType status
   ```

6. Run the pressure test:

   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File C:\QueueWatcher\scripts\pressure-test.ps1
   ```

   Scenario 4 stops the watcher on purpose and can take up to about 6 minutes. Use `-SkipKillTest` to leave it out.

## How the queue works

```
queue\inbox\<job_id>.json   job request: {"job_id":"...","job_type":"status"}
queue\done\                 processed and rejected requests
queue\watcher.log           watcher log
queue\watcher.pid           PID of the running watcher
reports\<job_id>-report.json / .md
jobs\                       per-PC job records
```

- `job_id` must match `^[A-Za-z0-9_-]{1,64}$`.
- `job_type` must be one of: `demo`, `gpu-and-disk`, `gpu-and-disk-sim-offline`, `readback`, `status`.
- Anything else gets a rejection report with `overall_status = "rejected"`, and the watcher moves on to the next job.
- `gpu-and-disk-sim-offline` points the SSH call at `192.0.2.1` (a reserved documentation address) to test what happens when Worker-GPU-PC can't be reached.

| Script | Purpose |
|---|---|
| `scripts/queue-watcher.ps1` | Polls the inbox, checks each job, runs the runner, moves requests to `done`. |
| `scripts/runner.ps1` | Runs the Controller-PC and Worker-GPU-PC parts and writes the combined report. |
| `scripts/worker-controller.ps1` | Controller-PC side of a job (disk space, schedule test). |
| `scripts/worker-remote.ps1` | Worker-GPU-PC side of a job (GPU check, GPU memory, write-readback). |
| `scripts/submit-job.ps1` | Writes a request and waits for its report. |
| `scripts/install-watcher-task.ps1` | One-time admin setup of the S4U task, safety-net trigger and Operational log. |
| `scripts/pressure-test.ps1` | The four scenarios above. |

## Credits

- **Log-and-Stone**: author
- **Mystro**: co-developer

## License

MIT. See [LICENSE](LICENSE).
