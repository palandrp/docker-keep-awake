# Docker Keep Awake v1.3
#Requires -Version 5.1
<#
.SYNOPSIS
    Prevents idle sleep while labeled Docker containers are running.
.DESCRIPTION
    Polls the selected context for running containers labeled keep-awake=true.
    Releases the power request when no containers match or Docker is unavailable.
    A timed lease also releases the request if polling stalls.
.PARAMETER Context
    Docker context. Default: desktop-linux.
.PARAMETER PollSeconds
    Delay between queries, in seconds. Default: 10.
.PARAMETER TimeoutSeconds
    Docker query timeout, in seconds. Default: 5.
.PARAMETER KeepDisplayAwake
    Also prevents idle display timeout.
.EXAMPLE
    .\watchdog.ps1 -PollSeconds 5 -TimeoutSeconds 3
.NOTES
    Log: %LOCALAPPDATA%\DockerKeepAwake\watchdog.log
    Does not prevent manual sleep or override Windows power policy.
    Only running containers in the selected context are monitored.
    Runs in the current Windows user session.
#>
[CmdletBinding()]
param(
    [ValidatePattern('\A[a-zA-Z0-9][a-zA-Z0-9_.-]*\z')]
    [string]$Context = 'desktop-linux',
    [ValidateRange(1, 3600)]
    [int]$PollSeconds = 10,
    [ValidateRange(1, 120)]
    [int]$TimeoutSeconds = 5,
    [switch]$KeepDisplayAwake
)

$ErrorActionPreference = 'Stop'
if ($env:OS -ne 'Windows_NT') { throw 'This watchdog requires Windows.' }

$dataDir = Join-Path $env:LOCALAPPDATA 'DockerKeepAwake'
$logPath = Join-Path $dataDir 'watchdog.log'
$lockPath = Join-Path $dataDir 'watchdog.lock'
[void][System.IO.Directory]::CreateDirectory($dataDir)

# Keep the handle open for the lifetime of the process.
try {
    $instanceLock = [System.IO.File]::Open($lockPath, 'OpenOrCreate', 'ReadWrite', 'None')
} catch [System.IO.IOException] {
    $exception = $_.Exception
    while ($null -ne $exception.InnerException) { $exception = $exception.InnerException }
    $win32Code = $exception.HResult -band 0xffff
    if ($win32Code -in @(32, 33)) {
        Write-Warning 'Docker Keep Awake is already running for this user.'
        return
    }
    throw
}

$script:logWarningShown = $false
function Write-WatchdogLog {
    param([string]$Message)
    $line = '[{0:yyyy-MM-dd HH:mm:ss zzz}] {1}' -f (Get-Date), $Message
    try { Write-Host $line } catch { }
    try {
        $rotationError = $null
        if ((Test-Path -LiteralPath $logPath) -and
            ((Get-Item -LiteralPath $logPath).Length -ge 1MB)) {
            try {
                if ([System.IO.File]::Exists("$logPath.1")) {
                    [System.IO.File]::Replace($logPath, "$logPath.1", [NullString]::Value)
                } else {
                    [System.IO.File]::Move($logPath, "$logPath.1")
                }
            } catch {
                $rotationError = $_.Exception.Message
                # Allow writes during a temporary sharing violation, up to 2 MiB.
                if ((Get-Item -LiteralPath $logPath).Length -ge 2MB) {
                    throw "Log size limit reached; rotation failed: $rotationError"
                }
            }
        }
        [System.IO.File]::AppendAllText($logPath, $line + [Environment]::NewLine)
        if ($rotationError) {
            if (-not $script:logWarningShown) { Write-Warning "Log rotation failed: $rotationError" }
            $script:logWarningShown = $true
        } else {
            $script:logWarningShown = $false
        }
    } catch {
        if (-not $script:logWarningShown) {
            Write-Warning "Cannot write watchdog log: $($_.Exception.Message)"
            $script:logWarningShown = $true
        }
    }
}

function Get-DockerExecutable {
    $programFiles = $env:ProgramW6432
    if (-not $programFiles) { $programFiles = $env:ProgramFiles }
    $standardPath = Join-Path $programFiles 'Docker\Docker\resources\bin\docker.exe'
    if (Test-Path -LiteralPath $standardPath -PathType Leaf) { return $standardPath }
    $command = Get-Command docker.exe -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($null -ne $command) { return $command.Source }
    return $null
}

function Get-ContainerState {
    $process = $null
    $started = $false
    $stdout = $null
    $stderr = $null
    try {
        $docker = Get-DockerExecutable
        if (-not $docker) {
            return @{ State = 'Unavailable'; Detail = 'docker.exe not found' }
        }
        $process = New-Object System.Diagnostics.Process
        $process.StartInfo.FileName = $docker
        $process.StartInfo.Arguments = "--context=$Context ps --filter status=running --filter label=keep-awake=true --quiet --no-trunc"
        $process.StartInfo.UseShellExecute = $false
        $process.StartInfo.CreateNoWindow = $true
        $process.StartInfo.RedirectStandardOutput = $true
        $process.StartInfo.RedirectStandardError = $true

        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        $budget = $TimeoutSeconds * 1000
        $started = $process.Start()
        if (-not $started) { throw 'Docker CLI did not start.' }
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        $remaining = [int][Math]::Max(0, $budget - $clock.ElapsedMilliseconds)
        if (-not $process.WaitForExit($remaining)) {
            return @{ State = 'Unavailable'; Detail = 'Docker CLI timed out' }
        }
        # Share the query deadline across process exit and redirected streams.
        foreach ($reader in @($stdout, $stderr)) {
            $remaining = [int][Math]::Max(0, $budget - $clock.ElapsedMilliseconds)
            if (-not $reader.Wait($remaining)) {
                return @{ State = 'Unavailable'; Detail = 'Docker CLI output timed out' }
            }
        }
        if ($process.ExitCode -ne 0) {
            $detail = ($stderr.GetAwaiter().GetResult() -replace '\s+', ' ').Trim()
            if ($detail.Length -gt 500) { $detail = $detail.Substring(0, 500) }
            return @{ State = 'Unavailable'; Detail = "Docker exit $($process.ExitCode): $detail" }
        }
        $outputText = $stdout.GetAwaiter().GetResult()
        if ([string]::IsNullOrWhiteSpace($outputText)) {
            return @{ State = 'Idle'; Detail = 'no matching containers' }
        }
        $ids = @($outputText.Trim() -split '\r?\n')
        foreach ($id in $ids) {
            if ($id -cnotmatch '\A[0-9a-f]{64}\z') {
                return @{ State = 'Unavailable'; Detail = 'unexpected Docker CLI output' }
            }
        }
        return @{ State = 'Running'; Detail = "$($ids.Count) matching container(s)" }
    } catch {
        $detail = ($_.Exception.Message -replace '\s+', ' ').Trim()
        if ($detail.Length -gt 500) { $detail = $detail.Substring(0, 500) }
        return @{ State = 'Unavailable'; Detail = $detail }
    } finally {
        if ($null -ne $process) {
            if ($started) {
                try {
                    if (-not $process.HasExited) {
                        try { $process.Kill() }
                        catch { if (-not $process.HasExited) { throw } }
                        if (-not $process.WaitForExit(500)) {
                            throw 'Docker CLI did not terminate within 500 ms.'
                        }
                    }
                } finally {
                    try { $process.StandardOutput.Dispose() } catch { Write-Verbose $_.Exception.Message }
                    try { $process.StandardError.Dispose() } catch { Write-Verbose $_.Exception.Message }
                    $process.Dispose()
                }
            } else {
                $process.Dispose()
            }
        }
    }
}

$power = $null
try {
    if (-not ('DockerKeepAwake.PowerLeaseV13' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Threading;

namespace DockerKeepAwake {
    // Only this dedicated thread owns the Win32 execution state.
    public sealed class PowerLeaseV13 : IDisposable {
        private const uint Continuous = 0x80000000u;
        private const uint SystemRequired = 0x00000001u;
        private const uint DisplayRequired = 0x00000002u;

        [DllImport("kernel32.dll", ExactSpelling = true)]
        private static extern uint SetThreadExecutionState(uint flags);

        private readonly AutoResetEvent request = new AutoResetEvent(false);
        private readonly AutoResetEvent completed = new AutoResetEvent(false);
        private readonly Thread worker;
        private readonly int leaseMilliseconds;
        private volatile bool stopping;
        private uint desired;
        private long requestedDeadline;
        private bool expired;
        private bool expiredSinceUpdate;
        private Exception failure;
        private Exception cleanupFailure;
        private volatile Exception workerFailure;
        private bool disposed;

        public PowerLeaseV13(int leaseMilliseconds) {
            if (leaseMilliseconds <= 0) throw new ArgumentOutOfRangeException("leaseMilliseconds");
            this.leaseMilliseconds = leaseMilliseconds;
            worker = new Thread(Run);
            worker.IsBackground = true;
            worker.Name = "DockerKeepAwake.PowerLease";
            try { worker.Start(); }
            catch { request.Dispose(); completed.Dispose(); throw; }
        }

        private static void Apply(uint flags) {
            if (SetThreadExecutionState(flags) == 0)
                throw new InvalidOperationException("SetThreadExecutionState failed.");
        }

        public bool Set(bool enabled, bool display) {
            if (disposed) throw new ObjectDisposedException("PowerLeaseV13");
            if (!worker.IsAlive)
                throw new InvalidOperationException("Power request worker exited.", workerFailure);
            desired = Continuous;
            if (enabled) {
                desired |= SystemRequired;
                if (display) desired |= DisplayRequired;
            }
            requestedDeadline = Stopwatch.GetTimestamp() +
                (long)Math.Ceiling(leaseMilliseconds * (double)Stopwatch.Frequency / 1000);
            request.Set();
            if (!completed.WaitOne(5000))
                throw new TimeoutException("Power request worker did not respond.");
            if (failure != null)
                throw new InvalidOperationException("Cannot update power request.", failure);
            return expiredSinceUpdate;
        }

        private static int RemainingMilliseconds(long deadline) {
            double remaining = (deadline - Stopwatch.GetTimestamp()) * 1000.0 / Stopwatch.Frequency;
            return remaining <= 0 ? 0 : (int)Math.Min(int.MaxValue, Math.Ceiling(remaining));
        }

        private void Run() {
            bool active = false;
            long deadline = 0;
            try {
                while (true) {
                    bool signaled = request.WaitOne(active ? RemainingMilliseconds(deadline) : Timeout.Infinite);
                    if (stopping) break;
                    if (active && RemainingMilliseconds(deadline) == 0) {
                        Apply(Continuous);
                        active = false;
                        expired = true;
                    }
                    if (!signaled) continue;
                    try {
                        uint flags = desired;
                        long nextDeadline = requestedDeadline;
                        if ((flags & SystemRequired) != 0 && RemainingMilliseconds(nextDeadline) == 0)
                            throw new TimeoutException("Power lease expired before activation.");
                        Apply(flags);
                        active = (flags & SystemRequired) != 0;
                        deadline = nextDeadline;
                        expiredSinceUpdate = expired;
                        expired = false;
                        failure = null;
                    } catch (Exception ex) { failure = ex; }
                    finally { completed.Set(); }
                }
            } catch (Exception ex) {
                workerFailure = ex;
            } finally {
                try { Apply(Continuous); }
                catch (Exception ex) { cleanupFailure = ex; }
            }
        }

        public void Dispose() {
            if (disposed) return;
            disposed = true;
            stopping = true;
            request.Set();
            if (!worker.Join(5000))
                throw new TimeoutException("Power request worker did not terminate.");
            request.Dispose();
            completed.Dispose();
            if (cleanupFailure != null)
                throw new InvalidOperationException("Cannot explicitly clear power request.", cleanupFailure);
        }
    }
}
'@
    }

    # Allow one polling interval, one query, and 5 seconds of scheduling margin.
    $leaseSeconds = $PollSeconds + $TimeoutSeconds + 5
    $power = New-Object DockerKeepAwake.PowerLeaseV13 -ArgumentList ($leaseSeconds * 1000)
    $previous = $null
    Write-WatchdogLog "Started v1.3; context=$Context; label=keep-awake=true; poll=${PollSeconds}s; timeout=${TimeoutSeconds}s; lease=${leaseSeconds}s; display=$($KeepDisplayAwake.IsPresent)"
    while ($true) {
        $result = Get-ContainerState
        $awake = ($result.State -eq 'Running')
        $leaseExpired = $power.Set($awake, $KeepDisplayAwake.IsPresent)
        if ($leaseExpired) {
            Write-WatchdogLog 'Power lease expired between polls.'
            $previous = $null
        }
        $status = "$($result.State) | sleep inhibition: $awake | $($result.Detail)"
        if ($status -cne $previous) {
            Write-WatchdogLog $status
            $previous = $status
        }
        Start-Sleep -Seconds $PollSeconds
    }
} catch {
    Write-WatchdogLog "FATAL: $($_.Exception.Message)"
    throw
} finally {
    try {
        if ($null -ne $power) {
            $power.Dispose()
            Write-WatchdogLog 'Stopped; power request released.'
        }
    } catch {
        Write-WatchdogLog "Power cleanup error: $($_.Exception.Message)"
        throw
    } finally {
        $instanceLock.Dispose()
    }
}
