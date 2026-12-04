# Docker Keep Awake

Windows watchdog for Docker Desktop. Prevents automatic system sleep while at least one running container in the selected Docker context has the label `keep-awake=true`. Releases the power request when no containers match or Docker becomes unavailable. Display timeout remains independent unless explicitly disabled.

## Requirements

- Windows with Docker Desktop and access to its Docker daemon from the current Windows user account.
- Windows PowerShell 5.1 or PowerShell 7.
- Docker CLI (`docker.exe`).

Run the watchdog on the Windows host, not inside WSL or a container. Administrator privileges are not required for normal watchdog operation.

## Quick start

From Windows PowerShell, in the directory containing `docker-keep-awake-v1.3.ps1`:

```powershell
Unblock-File .\docker-keep-awake-v1.3.ps1
.\docker-keep-awake-v1.3.ps1
```

Review the script before unblocking it. If execution is restricted by organizational policy, use the approved execution policy or signing procedure.

Stop a foreground instance with `Ctrl+C`.

## Container selection

Selection is label-based, not name-based. No container list needs to be maintained in the watchdog configuration.

For Docker Compose, add the label to each service whose running containers should prevent sleep:

```yaml
services:
  app:
    image: my-image
    labels:
      keep-awake: "true"
```

Apply the change from the Compose project directory:

```bash
docker compose up -d
```

For a standalone container:

```bash
docker run -d --name my-app --label keep-awake=true my-image
```

Container labels are immutable for the lifetime of a container. Recreate an existing container to add, change or remove the label. Preserve its volumes, networks, environment and other runtime configuration when recreating it.

The watchdog discovers newly labeled containers on its next successful poll. No watchdog restart is required. Stopping one of several matching containers does not release the power request until the last matching container stops.

## Inspect containers

Run these commands from Windows PowerShell. Use the same context as the watchdog in every command.

Available contexts:

```powershell
docker context ls
```

All running containers, with names, status and labels:

```powershell
docker --context desktop-linux ps --format 'table {{.Names}}\t{{.Status}}\t{{.Labels}}'
```

All containers, including stopped ones:

```powershell
docker --context desktop-linux ps -a
```

Containers currently selected by the watchdog:

```powershell
docker --context desktop-linux ps --filter status=running --filter label=keep-awake=true --format 'table {{.Names}}\t{{.Status}}'
```

Exact query executed by the watchdog:

```powershell
docker --context=desktop-linux ps --filter status=running --filter label=keep-awake=true --quiet --no-trunc
```

A successful query returning at least one container ID triggers sleep inhibition. A successful empty result releases it. A failed query is treated as Docker unavailable.

Inspect the labels of a specific container (replace `my-app` with its name or ID):

```powershell
docker --context desktop-linux inspect --format '{{json .Config.Labels}}' my-app
```

## Configuration

| Parameter | Default | Description |
| --- | --- | --- |
| `-Context` | `desktop-linux` | Docker context to query. |
| `-PollSeconds` | `10` | Delay between queries; 1–3600 seconds. |
| `-TimeoutSeconds` | `5` | Docker query timeout; 1–120 seconds. |
| `-KeepDisplayAwake` | Off | Also prevents idle display timeout. |

The label `keep-awake=true` is fixed in v1.3.

```powershell
.\docker-keep-awake-v1.3.ps1 -Context desktop-linux -PollSeconds 5 -TimeoutSeconds 3
```

Built-in help:

```powershell
Get-Help .\docker-keep-awake-v1.3.ps1 -Full
```

## Background installation

Stop any foreground watchdog before installing the scheduled task. Run the following from Windows PowerShell in the directory containing the script. Register the task under the Windows account that uses Docker Desktop; do not run it as `SYSTEM`.

```powershell
$dir = Join-Path $env:LOCALAPPDATA 'DockerKeepAwake'
$task = 'DockerKeepAwake'
$user = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
$scriptPath = Join-Path $dir 'watchdog.ps1'

New-Item -ItemType Directory -Path $dir -Force | Out-Null
Copy-Item .\docker-keep-awake-v1.3.ps1 $scriptPath -Force
Unblock-File $scriptPath

$action = New-ScheduledTaskAction `
    -Execute "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" `
    -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy RemoteSigned -File `"$scriptPath`""

$trigger = New-ScheduledTaskTrigger -AtLogOn -User $user

$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit ([TimeSpan]::Zero) `
    -MultipleInstances IgnoreNew `
    -RestartCount 3 `
    -RestartInterval (New-TimeSpan -Minutes 1) `
    -StartWhenAvailable

$principal = New-ScheduledTaskPrincipal `
    -UserId $user `
    -LogonType Interactive `
    -RunLevel Limited

Register-ScheduledTask -TaskName $task -Action $action `
    -Trigger $trigger -Settings $settings -Principal $principal -Force

Start-ScheduledTask -TaskName $task
```

The task starts at user logon and continues polling if Docker Desktop has not started yet. It runs on AC and battery power. Task registration may require elevation depending on local policy.

To override defaults, append watchdog parameters after the quoted script path in the task action's `-Argument` string.

## Operations

```powershell
Get-ScheduledTask -TaskName DockerKeepAwake
Get-ScheduledTaskInfo -TaskName DockerKeepAwake
```

| Operation | Command |
| --- | --- |
| Start | `Start-ScheduledTask -TaskName DockerKeepAwake` |
| Stop | `Stop-ScheduledTask -TaskName DockerKeepAwake` |
| Disable logon trigger | `Disable-ScheduledTask -TaskName DockerKeepAwake` |
| Enable logon trigger | `Enable-ScheduledTask -TaskName DockerKeepAwake` |

Disabling the task does not stop an already running instance. Stop it separately.

Runtime files:

```text
%LOCALAPPDATA%\DockerKeepAwake\
  watchdog.ps1    # Installed script
  watchdog.lock   # Exclusive per-user instance lock
  watchdog.log    # Current log
  watchdog.log.1  # Previous log, after rotation
```

The presence of `watchdog.lock` alone does not indicate that an instance is running. The open file handle provides the lock; it is released when the process exits.

Follow the log:

```powershell
Get-Content "$env:LOCALAPPDATA\DockerKeepAwake\watchdog.log" -Tail 20 -Wait
```

The watchdog logs state transitions and changes in the number of matching containers. Log rotation starts at 1 MiB and retains one previous file. If rotation fails, writes may continue until the current file reaches 2 MiB.

| State | Power request | Meaning |
| --- | --- | --- |
| `Running` | Active | At least one matching container is running. |
| `Idle` | Released | No matching containers. |
| `Unavailable` | Released | Docker query failed, timed out or returned invalid output. |

## Verify sleep inhibition

With the watchdog running, start a disposable test container. Docker may pull the Alpine image if it is not available locally.

```powershell
docker --context desktop-linux run -d --rm --name awake-test --label keep-awake=true alpine sleep 3600
```

Confirm the container appears in the watchdog query:

```powershell
docker --context desktop-linux ps --filter status=running --filter label=keep-awake=true
```

After a successful poll, check Windows power requests from an elevated PowerShell session:

```powershell
powercfg /requests
```

The watchdog's PowerShell process should appear under `SYSTEM`. With `-KeepDisplayAwake`, check `DISPLAY` as well.

Stop the test container:

```powershell
docker --context desktop-linux stop awake-test
```

After the next successful poll, the watchdog's power request should disappear, provided no other matching containers are running. Unrelated power requests from other applications may remain.

## Troubleshooting

| Symptom | Check |
| --- | --- |
| Container not selected | Context, running status and exact label value. |
| `docker.exe not found` | Docker Desktop installation and Windows `PATH`. |
| `Unavailable` | Run the exact Docker query as the task's Windows user; inspect the log for the CLI error. |
| No log | Task status, last run result, execution policy and access to `%LOCALAPPDATA%`. |
| Already running | Stop the foreground instance or scheduled task before launching another. |
| Windows still sleeps | Check `powercfg /requests`, Windows power policy and the sleep trigger. |
| Screen turns off | Expected unless `-KeepDisplayAwake` is enabled. |

## Update and removal

To replace the installed script, stop the task, copy the reviewed replacement and restart it:

```powershell
$task = 'DockerKeepAwake'
$dir = Join-Path $env:LOCALAPPDATA 'DockerKeepAwake'

Stop-ScheduledTask -TaskName $task
Copy-Item .\docker-keep-awake-v1.3.ps1 (Join-Path $dir 'watchdog.ps1') -Force
Unblock-File (Join-Path $dir 'watchdog.ps1')
Start-ScheduledTask -TaskName $task
```

To uninstall the scheduled task:

```powershell
Stop-ScheduledTask -TaskName DockerKeepAwake
Unregister-ScheduledTask -TaskName DockerKeepAwake -Confirm:$false
```

After stopping any remaining foreground instance, remove `%LOCALAPPDATA%\DockerKeepAwake` if the script and logs are no longer needed.

## Runtime behavior and limits

The watchdog uses Win32 `SetThreadExecutionState` with `ES_CONTINUOUS | ES_SYSTEM_REQUIRED` on a dedicated thread. Each successful poll with matching containers renews a timed lease. The lease expires after `PollSeconds + TimeoutSeconds + 5` seconds (20 seconds by default) if polling stalls and the power-management thread remains operational.

Docker query failures release the power request (fail-open), even if matching containers are still running. The watchdog resumes polling automatically after a failure unless it encounters a fatal internal error.

The script does not modify Windows power plans, simulate user input, prevent explicit sleep requests or override lid-close actions, critical battery protection or enforced power policies. It cannot guarantee release of the lease if the power-management thread itself stalls. The scheduled task runs in the interactive user session, not as a system service.

## References

- [Microsoft: SetThreadExecutionState](https://learn.microsoft.com/en-us/windows/win32/api/winbase/nf-winbase-setthreadexecutionstate)
- [Docker: docker container ls](https://docs.docker.com/reference/cli/docker/container/ls/)
- [Docker: Object labels](https://docs.docker.com/engine/manage-resources/labels/)
