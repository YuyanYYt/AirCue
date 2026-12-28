using System.Collections;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using AirCue.Core.Protocols;
using Microsoft.Win32.SafeHandles;

namespace AirCue.Platform.Windows.OsSystem;

/// <summary>
/// Executes local shell commands via <c>CreateProcessW</c> (<c>pwsh.exe</c> / <c>powershell.exe</c> / <c>cmd.exe</c>)
/// inside a hardened Windows Job Object (<c>JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE</c>, no breakaway flags,
/// active-process limit, and shatter-attack <c>JOB_OBJECT_UILIMIT_*</c> restrictions) with stdout/stderr
/// head+tail caps, environment scrubbing, timeout termination, and <c>launchEpoch</c> race protection.
/// </summary>
public sealed class JobObjectShellExecutor : IShellExecutor, IDisposable
{
    private const uint CreateSuspended = 0x00000004;
    private const uint CreateUnicodeEnvironment = 0x00000400;
    private const uint ExtendedStartupInfoPresent = 0x00080000;
    private const uint CreateNoWindow = 0x08000000;
    private const uint StartfUseStdHandles = 0x00000100;
    private const uint HandleFlagInherit = 0x00000001;
    private const uint WaitObject0 = 0x00000000;
    private const uint WaitTimeout = 0x00000102;
    private const nuint ProcThreadAttributeHandleList = 0x00020002;

    private const uint FileReadAttributes = 0x0080;
    private const uint FileShareAll = 0x00000007;
    private const uint OpenExisting = 3;
    private const uint FileFlagOpenReparsePoint = 0x00200000;
    private const uint FileFlagBackupSemantics = 0x02000000;
    private const uint FileAttributeReparsePoint = 0x00000400;
    private const uint FileNameNormalized = 0x00000000;
    private const uint VolumeNameDos = 0x00000000;

    private const int JobObjectBasicUIRestrictions = 4;
    private const int JobObjectExtendedLimitInformation = 9;
    private const uint JobObjectLimitActiveProcess = 0x00000008;
    private const uint JobObjectLimitProcessMemory = 0x00000100;
    private const uint JobObjectLimitJobMemory = 0x00000200;
    private const uint JobObjectLimitKillOnJobClose = 0x00002000;
    // Explicitly NEVER set JOB_OBJECT_LIMIT_BREAKAWAY_OK (0x0800) or SILENT_BREAKAWAY_OK (0x1000).

    private const uint JobObjectUiLimitHandles = 0x00000001;
    private const uint JobObjectUiLimitReadClipboard = 0x00000002;
    private const uint JobObjectUiLimitWriteClipboard = 0x00000004;
    private const uint JobObjectUiLimitSystemParameters = 0x00000008;
    private const uint JobObjectUiLimitDisplaySettings = 0x00000010;
    private const uint JobObjectUiLimitGlobalAtoms = 0x00000020;
    private const uint JobObjectUiLimitDesktop = 0x00000040;
    private const uint JobObjectUiLimitExitWindows = 0x00000080;
    private const uint MaxActiveProcesses = 16;
    private const nuint MaxProcessMemoryBytes = 512U * 1024U * 1024U;
    private const nuint MaxJobMemoryBytes = 1024U * 1024U * 1024U;

    private static readonly HashSet<string> ReservedDosDeviceNames = new(StringComparer.OrdinalIgnoreCase)
    {
        "CON", "PRN", "AUX", "NUL", "CLOCK$", "CONIN$", "CONOUT$",
        "COM0", "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
        "LPT0", "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
    };

    private static readonly string[] ScrubbedEnvSuffixes =
    [
        "_KEY",
        "_TOKEN",
        "_SECRET",
        "_PASSWORD",
        "_CREDENTIAL",
        "_CREDENTIALS",
        "_PASSPHRASE",
        "_PWD",
        "_PASS",
        "_AUTH",
        "_APIKEY",
        "_COOKIE",
    ];

    private static readonly string[] ScrubbedEnvPrefixes =
    [
        "AIRCUE_",
        "OPENAI_",
        "DASHSCOPE_",
        "ANTHROPIC_",
        "AWS_",
        "AZURE_",
        "GOOGLE_",
        "GEMINI_",
        "GH_TOKEN",
        "GITHUB_TOKEN",
        "NPM_TOKEN",
        "VOLC_",
        "ARK_",
        "STRIPE_",
    ];

    private static readonly HashSet<string> ScrubbedEnvExact = new(StringComparer.OrdinalIgnoreCase)
    {
        "HTTP_PROXY",
        "HTTPS_PROXY",
        "ALL_PROXY",
        "NO_PROXY",
        "SECRET",
        "PASSWORD",
        "TOKEN",
        "APIKEY",
        "DATABASE_URL",
        "CONNECTION_STRING",
    };

    private readonly ILogSink _log;
    private readonly Lock _activeLock = new();
    private readonly HashSet<TrackedJob> _activeJobs = [];
    private int _currentLaunchEpoch = 1;
    private bool _disposed;

    /// <inheritdoc />
    public int CurrentLaunchEpoch => Volatile.Read(ref _currentLaunchEpoch);

    /// <summary>Initializes a new Job-Object-sandboxed shell executor.</summary>
    public JobObjectShellExecutor(ILogSink? log = null)
    {
        _log = log ?? NullLogSink.Instance;
    }

    /// <inheritdoc />
    public int AdvanceLaunchEpoch()
    {
        int next = Interlocked.Increment(ref _currentLaunchEpoch);
        CancelActive();
        return next;
    }

    /// <inheritdoc />
    public void CancelActive()
    {
        TrackedJob[] jobs;
        lock (_activeLock)
        {
            jobs = [.. _activeJobs];
            _activeJobs.Clear();
        }

        foreach (TrackedJob tracked in jobs)
        {
            _ = tracked.TryTerminate(1);
        }
    }

    /// <inheritdoc />
    public Task<ShellExecutionResult> ExecuteAsync(ShellExecutionRequest request, CancellationToken ct = default)
    {
        ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed), this);
        ArgumentNullException.ThrowIfNull(request);

        return Task.Run(() => ExecuteCore(request, ct), ct);
    }

    /// <inheritdoc />
    public void Dispose()
    {
        lock (_activeLock)
        {
            if (_disposed)
            {
                return;
            }
            Volatile.Write(ref _disposed, true);
        }

        CancelActive();
    }

    private ShellExecutionResult ExecuteCore(ShellExecutionRequest request, CancellationToken ct)
    {
        var sw = Stopwatch.StartNew();
        int launchEpoch = request.LaunchEpoch != 0 ? request.LaunchEpoch : CurrentLaunchEpoch;
        if (request.LaunchEpoch != 0 && request.LaunchEpoch != CurrentLaunchEpoch)
        {
            return new ShellExecutionResult(
                ExitCode: -1,
                RedactedOutput: string.Empty,
                TimedOut: false,
                Truncated: false,
                DurationMs: 0,
                ShellKind: request.ShellKind,
                LaunchEpoch: launchEpoch,
                ErrorMessage: "Launch epoch superseded before process creation.");
        }

        int timeoutSeconds = request.TimeoutSeconds <= 0
            ? IShellExecutor.DefaultTimeoutSeconds
            : Math.Clamp(request.TimeoutSeconds, 1, IShellExecutor.MaxTimeoutSeconds);

        (string exePath, string arguments, ShellKind effectiveKind) = ResolveShellInvocation(request.ShellKind, request.Command);
        if (string.IsNullOrEmpty(exePath))
        {
            return new ShellExecutionResult(
                ExitCode: -1,
                RedactedOutput: string.Empty,
                TimedOut: false,
                Truncated: false,
                DurationMs: sw.ElapsedMilliseconds,
                ShellKind: effectiveKind,
                LaunchEpoch: launchEpoch,
                ErrorMessage: $"Unable to locate executable for shell '{request.ShellKind}'.");
        }

        if (!TryValidateAndCanonicalizeWorkingDirectory(request.WorkingDirectory, out string? workingDir, out string? cwdError))
        {
            return new ShellExecutionResult(
                ExitCode: -1,
                RedactedOutput: string.Empty,
                TimedOut: false,
                Truncated: false,
                DurationMs: sw.ElapsedMilliseconds,
                ShellKind: effectiveKind,
                LaunchEpoch: launchEpoch,
                ErrorMessage: SecretRedactor.Redact(cwdError));
        }

        TrackedJob tracked = new(CreateHardenedJobObject());
        SafeFileHandle? stdinRead = null;
        SafeFileHandle? stdinWrite = null;
        SafeFileHandle? stdoutRead = null;
        SafeFileHandle? stdoutWrite = null;
        SafeFileHandle? stderrRead = null;
        SafeFileHandle? stderrWrite = null;
        SafeProcessHandle? processHandle = null;
        SafeFileHandle? threadHandle = null;
        nint envBlockPtr = nint.Zero;
        nint handleListPtr = nint.Zero;
        nint attrListPtr = nint.Zero;
        bool attrListInitialized = false;

        try
        {
            var secAttr = new SecurityAttributes
            {
                NLength = Marshal.SizeOf<SecurityAttributes>(),
                BInheritHandle = true,
            };

            if (!NativeMethods.CreatePipe(out stdinRead, out stdinWrite, ref secAttr, 0)
                || !NativeMethods.CreatePipe(out stdoutRead, out stdoutWrite, ref secAttr, 0)
                || !NativeMethods.CreatePipe(out stderrRead, out stderrWrite, ref secAttr, 0))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error(), "CreatePipe failed.");
            }

            // Ensure parent-only pipe ends are never inherited by the child.
            if (!NativeMethods.SetHandleInformation(stdinWrite, HandleFlagInherit, 0)
                || !NativeMethods.SetHandleInformation(stdoutRead, HandleFlagInherit, 0)
                || !NativeMethods.SetHandleInformation(stderrRead, HandleFlagInherit, 0))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error(), "SetHandleInformation failed.");
            }

            // Explicitly whitelist ONLY stdin/stdout/stderr pipe handles via PROC_THREAD_ATTRIBUTE_HANDLE_LIST.
            const int handleCount = 3;
            handleListPtr = Marshal.AllocHGlobal(nint.Size * handleCount);
            Marshal.WriteIntPtr(handleListPtr, 0, stdinRead.DangerousGetHandle());
            Marshal.WriteIntPtr(handleListPtr, nint.Size, stdoutWrite.DangerousGetHandle());
            Marshal.WriteIntPtr(handleListPtr, nint.Size * 2, stderrWrite.DangerousGetHandle());

            nuint attrListSize = 0;
            _ = NativeMethods.InitializeProcThreadAttributeList(nint.Zero, 1, 0, ref attrListSize);
            if (attrListSize == 0)
            {
                throw new Win32Exception(Marshal.GetLastWin32Error(), "InitializeProcThreadAttributeList(size) failed.");
            }

            attrListPtr = Marshal.AllocHGlobal((nint)attrListSize);
            if (!NativeMethods.InitializeProcThreadAttributeList(attrListPtr, 1, 0, ref attrListSize))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error(), "InitializeProcThreadAttributeList failed.");
            }
            attrListInitialized = true;

            if (!NativeMethods.UpdateProcThreadAttribute(
                    attrListPtr,
                    0,
                    ProcThreadAttributeHandleList,
                    handleListPtr,
                    (nuint)(handleCount * nint.Size),
                    nint.Zero,
                    nint.Zero))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error(), "UpdateProcThreadAttribute(HANDLE_LIST) failed.");
            }

            string envBlock = BuildScrubbedEnvironmentBlock(request.AdditionalScrubbedEnvPrefixes);
            envBlockPtr = Marshal.StringToHGlobalUni(envBlock);

            var startupInfoEx = new StartupInfoExW
            {
                StartupInfo = new StartupInfoW
                {
                    Cb = Marshal.SizeOf<StartupInfoExW>(),
                    DwFlags = StartfUseStdHandles,
                    HStdInput = stdinRead.DangerousGetHandle(),
                    HStdOutput = stdoutWrite.DangerousGetHandle(),
                    HStdError = stderrWrite.DangerousGetHandle(),
                },
                LpAttributeList = attrListPtr,
            };

            var commandLine = new StringBuilder($"\"{exePath}\" {arguments}");
            bool created = NativeMethods.CreateProcessW(
                exePath,
                commandLine,
                nint.Zero,
                nint.Zero,
                inheritHandles: true,
                CreateSuspended | CreateUnicodeEnvironment | CreateNoWindow | ExtendedStartupInfoPresent,
                envBlockPtr,
                workingDir,
                ref startupInfoEx,
                out ProcessInformation procInfo);

            GC.KeepAlive(stdinRead);
            GC.KeepAlive(stdoutWrite);
            GC.KeepAlive(stderrWrite);

            if (!created)
            {
                throw new Win32Exception(Marshal.GetLastWin32Error(), "CreateProcessW failed.");
            }

            processHandle = new SafeProcessHandle(procInfo.HProcess, ownsHandle: true);
            threadHandle = new SafeFileHandle(procInfo.HThread, ownsHandle: true);

            // Assign child BEFORE ResumeThread so no grandchild can escape the Job Object.
            if (!tracked.TryAssignProcess(processHandle))
            {
                int err = Marshal.GetLastWin32Error();
                _ = NativeMethods.TerminateProcess(processHandle, 1);
                throw new Win32Exception(err, "AssignProcessToJobObject failed.");
            }

            bool superseded = false;
            bool executorDisposed = false;
            lock (_activeLock)
            {
                if (_disposed)
                {
                    executorDisposed = true;
                }
                else if (request.LaunchEpoch != 0 && request.LaunchEpoch != CurrentLaunchEpoch)
                {
                    superseded = true;
                }
                else
                {
                    _activeJobs.Add(tracked);
                }
            }

            if (executorDisposed || superseded)
            {
                _ = tracked.TryTerminate(1);
                return new ShellExecutionResult(
                    -1,
                    string.Empty,
                    false,
                    false,
                    sw.ElapsedMilliseconds,
                    effectiveKind,
                    launchEpoch,
                    executorDisposed ? "Executor disposed before process resume." : "Launch epoch superseded.");
            }

            // Close child-facing ends and parent stdin write end (immediate EOF for non-interactive shells).
            stdinWrite.Dispose();
            stdinWrite = null;
            stdinRead.Dispose();
            stdinRead = null;
            stdoutWrite.Dispose();
            stdoutWrite = null;
            stderrWrite.Dispose();
            stderrWrite = null;

            uint resumeResult = NativeMethods.ResumeThread(threadHandle);
            if (resumeResult == uint.MaxValue)
            {
                throw new Win32Exception(Marshal.GetLastWin32Error(), "ResumeThread failed.");
            }

            var stdoutRing = new HeadTailRingBuffer(IShellExecutor.RingHalfBytes);
            var stderrRing = new HeadTailRingBuffer(IShellExecutor.RingHalfBytes);

            Task stdoutPump = Task.Run(() => DrainPipe(stdoutRead, stdoutRing));
            Task stderrPump = Task.Run(() => DrainPipe(stderrRead, stderrRing));

            bool timedOut = false;
            bool canceled = false;
            long deadlineMs = sw.ElapsedMilliseconds + timeoutSeconds * 1000L;

            while (true)
            {
                if (ct.IsCancellationRequested || (request.LaunchEpoch != 0 && request.LaunchEpoch != CurrentLaunchEpoch))
                {
                    canceled = true;
                    _ = tracked.TryTerminate(1);
                    break;
                }

                long remaining = deadlineMs - sw.ElapsedMilliseconds;
                if (remaining <= 0)
                {
                    timedOut = true;
                    _ = tracked.TryTerminate(124);
                    break;
                }

                uint sliceMs = (uint)Math.Min(100, remaining);
                uint wait = NativeMethods.WaitForSingleObject(processHandle, sliceMs);
                if (wait == WaitObject0)
                {
                    break;
                }
                if (wait != WaitTimeout)
                {
                    break;
                }
            }

            // Guarantee zero orphans when job closes.
            if (timedOut || canceled)
            {
                _ = NativeMethods.WaitForSingleObject(processHandle, 1500);
            }

            _ = Task.WaitAll([stdoutPump, stderrPump], TimeSpan.FromSeconds(2));

            int exitCode = timedOut ? 124 : canceled ? -1 : 0;
            if (!timedOut && !canceled && NativeMethods.GetExitCodeProcess(processHandle, out uint rawExit))
            {
                exitCode = unchecked((int)rawExit);
            }

            string rawOut = stdoutRing.RenderUtf8(out bool outTrunc);
            string rawErr = stderrRing.RenderUtf8(out bool errTrunc);
            string combined = string.IsNullOrEmpty(rawErr)
                ? rawOut
                : string.IsNullOrEmpty(rawOut)
                    ? $"[stderr]\n{rawErr}"
                    : $"{rawOut}\n[stderr]\n{rawErr}";

            string redacted = SecretRedactor.Redact(combined);
            string bounded = TruncateUtf8Bytes(redacted, IShellExecutor.MaxOutputBytes, out bool utf8Trunc);

            return new ShellExecutionResult(
                ExitCode: exitCode,
                RedactedOutput: bounded,
                TimedOut: timedOut,
                Truncated: outTrunc || errTrunc || utf8Trunc,
                DurationMs: sw.ElapsedMilliseconds,
                ShellKind: effectiveKind,
                LaunchEpoch: launchEpoch,
                ErrorMessage: timedOut ? $"Command timed out after {timeoutSeconds}s and job was terminated."
                    : canceled ? "Command canceled and job terminated."
                    : null);
        }
        catch (Exception ex) when (ex is Win32Exception or IOException or InvalidOperationException or ObjectDisposedException)
        {
            _log.Write(LogLevel.Warning, nameof(JobObjectShellExecutor), "Job-object shell execution failed.", ex);
            _ = tracked.TryTerminate(1);
            return new ShellExecutionResult(
                ExitCode: -1,
                RedactedOutput: string.Empty,
                TimedOut: false,
                Truncated: false,
                DurationMs: sw.ElapsedMilliseconds,
                ShellKind: effectiveKind,
                LaunchEpoch: launchEpoch,
                ErrorMessage: SecretRedactor.Redact(ex.Message));
        }
        finally
        {
            lock (_activeLock)
            {
                _ = _activeJobs.Remove(tracked);
            }

            if (attrListInitialized)
            {
                NativeMethods.DeleteProcThreadAttributeList(attrListPtr);
            }
            if (attrListPtr != nint.Zero)
            {
                Marshal.FreeHGlobal(attrListPtr);
            }
            if (handleListPtr != nint.Zero)
            {
                Marshal.FreeHGlobal(handleListPtr);
            }
            if (envBlockPtr != nint.Zero)
            {
                Marshal.FreeHGlobal(envBlockPtr);
            }

            stdinWrite?.Dispose();
            stdinRead?.Dispose();
            stdoutWrite?.Dispose();
            stderrWrite?.Dispose();
            stdoutRead?.Dispose();
            stderrRead?.Dispose();
            threadHandle?.Dispose();
            processHandle?.Dispose();
            tracked.Release();
        }
    }

    private static SafeJobHandle CreateHardenedJobObject()
    {
        SafeJobHandle job = NativeMethods.CreateJobObjectW(nint.Zero, null);
        if (job.IsInvalid)
        {
            throw new Win32Exception(Marshal.GetLastWin32Error(), "CreateJobObjectW failed.");
        }

        var extInfo = new JobObjectExtendedLimitInfo
        {
            BasicLimitInformation = new JobObjectBasicLimitInfo
            {
                LimitFlags = JobObjectLimitKillOnJobClose
                    | JobObjectLimitActiveProcess
                    | JobObjectLimitProcessMemory
                    | JobObjectLimitJobMemory,
                ActiveProcessLimit = MaxActiveProcesses,
            },
            ProcessMemoryLimit = MaxProcessMemoryBytes,
            JobMemoryLimit = MaxJobMemoryBytes,
        };

        if (!NativeMethods.SetInformationJobObject(
                job,
                JobObjectExtendedLimitInformation,
                ref extInfo,
                (uint)Marshal.SizeOf<JobObjectExtendedLimitInfo>()))
        {
            int err = Marshal.GetLastWin32Error();
            job.Dispose();
            throw new Win32Exception(err, "SetInformationJobObject(ExtendedLimitInformation) failed.");
        }

        var uiRestrictions = new JobObjectBasicUiRestrictions
        {
            UiRestrictionsClass = JobObjectUiLimitHandles
                | JobObjectUiLimitReadClipboard
                | JobObjectUiLimitWriteClipboard
                | JobObjectUiLimitSystemParameters
                | JobObjectUiLimitDisplaySettings
                | JobObjectUiLimitGlobalAtoms
                | JobObjectUiLimitDesktop
                | JobObjectUiLimitExitWindows,
        };

        if (!NativeMethods.SetInformationJobObject(
                job,
                JobObjectBasicUIRestrictions,
                ref uiRestrictions,
                (uint)Marshal.SizeOf<JobObjectBasicUiRestrictions>()))
        {
            int err = Marshal.GetLastWin32Error();
            job.Dispose();
            throw new Win32Exception(err, "SetInformationJobObject(BasicUIRestrictions) failed.");
        }

        return job;
    }

    private static void DrainPipe(SafeFileHandle readHandle, HeadTailRingBuffer ring)
    {
        using var fs = new FileStream(readHandle, FileAccess.Read, 4096, isAsync: false);
        byte[] buffer = new byte[4096];
        try
        {
            int bytesRead;
            while ((bytesRead = fs.Read(buffer, 0, buffer.Length)) > 0)
            {
                ring.Append(buffer.AsSpan(0, bytesRead));
            }
        }
        catch (IOException)
        {
            // Pipe closed upon child exit / job termination.
        }
        catch (ObjectDisposedException)
        {
            // Handle closed during teardown.
        }
    }

    private static (string ExePath, string Arguments, ShellKind EffectiveKind) ResolveShellInvocation(ShellKind kind, string command)
    {
        string cmd = command ?? string.Empty;
        string sysDir = Environment.SystemDirectory;

        switch (kind)
        {
            case ShellKind.Pwsh:
            {
                string? pwsh = FindExecutable(
                [
                    Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "PowerShell", "7", "pwsh.exe"),
                    Path.Combine(sysDir, "pwsh.exe"),
                ]);
                if (pwsh is not null)
                {
                    return (pwsh, $"-NoProfile -NonInteractive -Command \"{EscapePowerShellDoubleQuotes(cmd)}\"", ShellKind.Pwsh);
                }

                string ps51 = Path.Combine(sysDir, "WindowsPowerShell", "v1.0", "powershell.exe");
                return File.Exists(ps51)
                    ? (ps51, $"-NoProfile -NonInteractive -Command \"{EscapePowerShellDoubleQuotes(cmd)}\"", ShellKind.PowerShell)
                    : (string.Empty, string.Empty, ShellKind.PowerShell);
            }

            case ShellKind.PowerShell:
            {
                string ps51 = Path.Combine(sysDir, "WindowsPowerShell", "v1.0", "powershell.exe");
                return File.Exists(ps51)
                    ? (ps51, $"-NoProfile -NonInteractive -Command \"{EscapePowerShellDoubleQuotes(cmd)}\"", ShellKind.PowerShell)
                    : (string.Empty, string.Empty, ShellKind.PowerShell);
            }

            case ShellKind.Cmd:
            default:
            {
                string cmdExe = Path.Combine(sysDir, "cmd.exe");
                return File.Exists(cmdExe)
                    ? (cmdExe, $"/d /s /c \"{cmd}\"", ShellKind.Cmd)
                    : (string.Empty, string.Empty, ShellKind.Cmd);
            }
        }
    }

    private static string EscapePowerShellDoubleQuotes(string command)
    {
        // Escape per Windows CommandLineToArgvW rules without corrupting literal backslashes in paths.
        var sb = new StringBuilder(command.Length + 8);
        int backslashes = 0;
        foreach (char ch in command)
        {
            if (ch == '\\')
            {
                backslashes++;
            }
            else if (ch == '"')
            {
                sb.Append('\\', backslashes * 2 + 1);
                sb.Append('"');
                backslashes = 0;
            }
            else
            {
                if (backslashes > 0)
                {
                    sb.Append('\\', backslashes);
                    backslashes = 0;
                }
                sb.Append(ch);
            }
        }
        if (backslashes > 0)
        {
            sb.Append('\\', backslashes * 2);
        }
        return sb.ToString();
    }

    private static string? FindExecutable(string[] knownLocations)
    {
        foreach (string path in knownLocations)
        {
            if (!string.IsNullOrWhiteSpace(path) && Path.IsPathFullyQualified(path) && File.Exists(path))
            {
                return path;
            }
        }

        return null;
    }

    private static bool TryValidateAndCanonicalizeWorkingDirectory(
        string? rawWorkingDir,
        out string? canonicalDir,
        out string? errorMessage)
    {
        canonicalDir = null;
        errorMessage = null;

        if (rawWorkingDir is null || rawWorkingDir.Length == 0)
        {
            return true;
        }

        if (!ValidateWorkingDirectorySyntax(rawWorkingDir, out string? trimmed, out errorMessage))
        {
            return false;
        }

        string fullPath;
        try
        {
            fullPath = Path.GetFullPath(trimmed!);
        }
        catch (Exception ex) when (ex is ArgumentException or NotSupportedException or PathTooLongException)
        {
            errorMessage = "WorkingDirectory could not be normalized.";
            return false;
        }

        if (!ValidateWorkingDirectorySyntax(fullPath, out _, out errorMessage))
        {
            return false;
        }

        if (!Directory.Exists(fullPath))
        {
            errorMessage = "WorkingDirectory does not exist.";
            return false;
        }

        if (!TryGetFinalDirectoryPath(fullPath, out string? resolvedPath, out errorMessage))
        {
            return false;
        }

        if (!ValidateWorkingDirectorySyntax(resolvedPath!, out _, out errorMessage))
        {
            return false;
        }

        if (IsSensitiveDirectory(fullPath) || IsSensitiveDirectory(resolvedPath!))
        {
            errorMessage = "WorkingDirectory targets a protected AirCue or credential directory.";
            return false;
        }

        canonicalDir = resolvedPath;
        return true;
    }

    private static bool ValidateWorkingDirectorySyntax(string candidate, out string? trimmed, out string? errorMessage)
    {
        trimmed = null;
        errorMessage = null;

        if (string.IsNullOrWhiteSpace(candidate))
        {
            errorMessage = "WorkingDirectory must not be blank or whitespace.";
            return false;
        }

        foreach (char ch in candidate)
        {
            if (ch < 0x20)
            {
                errorMessage = "WorkingDirectory contains forbidden control characters.";
                return false;
            }
        }

        string value = candidate.TrimStart();
        if (value.StartsWith(@"\\?\", StringComparison.Ordinal)
            || value.StartsWith(@"\\.\", StringComparison.Ordinal)
            || value.StartsWith(@"\??\", StringComparison.Ordinal)
            || value.StartsWith("//?/", StringComparison.Ordinal)
            || value.StartsWith("//./", StringComparison.Ordinal)
            || value.StartsWith("/??/", StringComparison.Ordinal)
            || value.StartsWith(@"\\", StringComparison.Ordinal)
            || value.StartsWith("//", StringComparison.Ordinal))
        {
            errorMessage = "WorkingDirectory rejects UNC, device, and NT object namespace paths.";
            return false;
        }

        if (!IsLocalDriveRootedPath(value))
        {
            errorMessage = "WorkingDirectory must be a rooted local drive path.";
            return false;
        }

        if (value.IndexOf(':', 2) >= 0)
        {
            errorMessage = "WorkingDirectory rejects alternate data stream colons.";
            return false;
        }

        string[] segments = value[2..].Split(['\\', '/'], StringSplitOptions.RemoveEmptyEntries);
        foreach (string segment in segments)
        {
            if (segment == "..")
            {
                errorMessage = "WorkingDirectory rejects path traversal segments.";
                return false;
            }

            string clean = segment.TrimEnd(' ', '.');
            int dot = clean.IndexOf('.');
            string baseName = (dot >= 0 ? clean[..dot] : clean).TrimEnd(' ', '.');
            if (baseName.Length > 0 && ReservedDosDeviceNames.Contains(baseName))
            {
                errorMessage = "WorkingDirectory rejects reserved DOS device names.";
                return false;
            }
        }

        trimmed = value;
        return true;
    }

    private static bool IsLocalDriveRootedPath(string path) =>
        path.Length >= 3
        && char.IsAsciiLetter(path[0])
        && path[1] == ':'
        && (path[2] == '\\' || path[2] == '/');

    private static bool TryGetFinalDirectoryPath(string fullPath, out string? canonicalPath, out string? errorMessage)
    {
        canonicalPath = null;
        errorMessage = null;

        using SafeFileHandle dirHandle = NativeMethods.CreateFileW(
            fullPath,
            FileReadAttributes,
            FileShareAll,
            nint.Zero,
            OpenExisting,
            FileFlagOpenReparsePoint | FileFlagBackupSemantics,
            nint.Zero);

        if (dirHandle.IsInvalid)
        {
            errorMessage = "Unable to open WorkingDirectory handle for canonicalization.";
            return false;
        }

        if (!NativeMethods.GetFileInformationByHandle(dirHandle, out ByHandleFileInformation info))
        {
            errorMessage = "Unable to inspect WorkingDirectory attributes.";
            return false;
        }

        if ((info.DwFileAttributes & FileAttributeReparsePoint) != 0)
        {
            errorMessage = "WorkingDirectory rejects symbolic links and junctions.";
            return false;
        }

        char[] buffer = new char[512];
        uint required = NativeMethods.GetFinalPathNameByHandleW(dirHandle, buffer, (uint)buffer.Length, FileNameNormalized | VolumeNameDos);
        if (required == 0)
        {
            errorMessage = "GetFinalPathNameByHandleW failed for WorkingDirectory.";
            return false;
        }

        if (required >= buffer.Length)
        {
            buffer = new char[required + 1];
            required = NativeMethods.GetFinalPathNameByHandleW(dirHandle, buffer, (uint)buffer.Length, FileNameNormalized | VolumeNameDos);
            if (required == 0 || required >= buffer.Length)
            {
                errorMessage = "GetFinalPathNameByHandleW failed for WorkingDirectory.";
                return false;
            }
        }

        string finalPath = new string(buffer, 0, (int)required);
        if (finalPath.StartsWith(@"\\?\UNC\", StringComparison.OrdinalIgnoreCase)
            || finalPath.StartsWith(@"\\UNC\", StringComparison.OrdinalIgnoreCase)
            || finalPath.StartsWith(@"\\.\", StringComparison.Ordinal)
            || finalPath.StartsWith(@"\??\", StringComparison.Ordinal))
        {
            errorMessage = "Canonical WorkingDirectory resolved to a UNC or device path.";
            return false;
        }

        if (finalPath.StartsWith(@"\\?\", StringComparison.Ordinal))
        {
            string stripped = finalPath[4..];
            if (!IsLocalDriveRootedPath(stripped))
            {
                errorMessage = "Canonical WorkingDirectory resolved to a non-drive device path.";
                return false;
            }
            finalPath = stripped;
        }

        canonicalPath = finalPath;
        return true;
    }

    private static bool IsSensitiveDirectory(string path)
    {
        string normalizedCandidate = NormalizeDirForPrefixMatch(path);
        foreach (string rawSensitive in GetSensitiveDirectories())
        {
            if (string.IsNullOrWhiteSpace(rawSensitive))
            {
                continue;
            }

            string normalizedSensitive = NormalizeDirForPrefixMatch(rawSensitive);
            if (IsPathEqualOrUnder(normalizedCandidate, normalizedSensitive))
            {
                return true;
            }

            // Canonicalize existing sensitive dirs too so 8.3 short names or junctions cannot hide them.
            if (Directory.Exists(rawSensitive) && TryGetFinalDirectoryPath(rawSensitive, out string? canonicalSensitive, out _) && canonicalSensitive is not null)
            {
                if (IsPathEqualOrUnder(normalizedCandidate, NormalizeDirForPrefixMatch(canonicalSensitive)))
                {
                    return true;
                }
            }
        }

        return false;
    }

    private static IEnumerable<string> GetSensitiveDirectories()
    {
        string localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        string appData = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        string userProfile = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        string commonAppData = Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData);

        if (!string.IsNullOrEmpty(localAppData))
        {
            yield return Path.Combine(localAppData, "AirCue");
            yield return Path.Combine(localAppData, "AirCue Dev");
            yield return Path.Combine(localAppData, "Microsoft", "Credentials");
            yield return Path.Combine(localAppData, "Microsoft", "Vault");
        }

        if (!string.IsNullOrEmpty(appData))
        {
            yield return Path.Combine(appData, "AirCue");
            yield return Path.Combine(appData, "AirCue Dev");
            yield return Path.Combine(appData, "Microsoft", "Credentials");
            yield return Path.Combine(appData, "Microsoft", "Protect");
        }

        if (!string.IsNullOrEmpty(userProfile))
        {
            yield return Path.Combine(userProfile, ".ssh");
            yield return Path.Combine(userProfile, ".aws");
            yield return Path.Combine(userProfile, ".azure");
            yield return Path.Combine(userProfile, ".gnupg");
            yield return Path.Combine(userProfile, ".kube");
            yield return Path.Combine(userProfile, ".docker");
            yield return Path.Combine(userProfile, ".config", "gcloud");
            yield return Path.Combine(userProfile, ".password-store");
        }

        if (!string.IsNullOrEmpty(commonAppData))
        {
            yield return Path.Combine(commonAppData, "AirCue");
            yield return Path.Combine(commonAppData, "AirCue Dev");
            yield return Path.Combine(commonAppData, "Microsoft", "Crypto");
        }
    }

    private static string NormalizeDirForPrefixMatch(string path) =>
        path.Replace('/', '\\').TrimEnd('\\');

    private static bool IsPathEqualOrUnder(string candidate, string root) =>
        string.Equals(candidate, root, StringComparison.OrdinalIgnoreCase)
        || (candidate.Length > root.Length
            && candidate[root.Length] == '\\'
            && candidate.StartsWith(root, StringComparison.OrdinalIgnoreCase));

    private static string BuildScrubbedEnvironmentBlock(IReadOnlyList<string>? additionalPrefixes)
    {
        var entries = new SortedDictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        foreach (DictionaryEntry de in Environment.GetEnvironmentVariables())
        {
            if (de.Key is not string key || de.Value is not string value)
            {
                continue;
            }

            if (ShouldScrubEnvVar(key, additionalPrefixes))
            {
                continue;
            }

            entries[key] = value;
        }

        var sb = new StringBuilder();
        foreach (var kv in entries)
        {
            sb.Append(kv.Key).Append('=').Append(kv.Value).Append('\0');
        }
        sb.Append('\0');
        return sb.ToString();
    }

    private static bool ShouldScrubEnvVar(string name, IReadOnlyList<string>? additionalPrefixes)
    {
        if (ScrubbedEnvExact.Contains(name))
        {
            return true;
        }

        foreach (string prefix in ScrubbedEnvPrefixes)
        {
            if (name.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
        }

        foreach (string suffix in ScrubbedEnvSuffixes)
        {
            if (name.EndsWith(suffix, StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
        }

        if (additionalPrefixes is not null)
        {
            foreach (string extra in additionalPrefixes)
            {
                if (!string.IsNullOrWhiteSpace(extra) && name.StartsWith(extra, StringComparison.OrdinalIgnoreCase))
                {
                    return true;
                }
            }
        }

        return false;
    }

    private static string TruncateUtf8Bytes(string input, int maxBytes, out bool truncated)
    {
        byte[] bytes = Encoding.UTF8.GetBytes(input);
        if (bytes.Length <= maxBytes)
        {
            truncated = false;
            return input;
        }

        truncated = true;
        int end = maxBytes;
        // Back up to avoid splitting a UTF-8 multi-byte sequence.
        while (end > 0 && (bytes[end] & 0xC0) == 0x80)
        {
            end--;
        }
        return Encoding.UTF8.GetString(bytes, 0, end);
    }

    /// <summary>Bounded 16 KiB head + 16 KiB tail capture ring buffer.</summary>
    private sealed class HeadTailRingBuffer(int halfBytes)
    {
        private readonly byte[] _head = new byte[halfBytes];
        private readonly byte[] _tail = new byte[halfBytes];
        private int _headLen;
        private int _tailPos;
        private int _tailLen;
        private long _totalBytes;

        public void Append(ReadOnlySpan<byte> chunk)
        {
            _totalBytes += chunk.Length;
            int offset = 0;
            if (_headLen < _head.Length)
            {
                int copyHead = Math.Min(_head.Length - _headLen, chunk.Length);
                chunk.Slice(0, copyHead).CopyTo(_head.AsSpan(_headLen));
                _headLen += copyHead;
                offset += copyHead;
            }

            while (offset < chunk.Length)
            {
                int remain = chunk.Length - offset;
                int space = _tail.Length - _tailPos;
                int copy = Math.Min(remain, space);
                chunk.Slice(offset, copy).CopyTo(_tail.AsSpan(_tailPos));
                _tailPos = (_tailPos + copy) % _tail.Length;
                _tailLen = Math.Min(_tail.Length, _tailLen + copy);
                offset += copy;
            }
        }

        public string RenderUtf8(out bool truncated)
        {
            truncated = _totalBytes > _head.Length + _tail.Length;
            if (_tailLen == 0)
            {
                return Encoding.UTF8.GetString(_head, 0, _headLen);
            }

            byte[] merged = new byte[_tailLen];
            if (_tailLen < _tail.Length)
            {
                Buffer.BlockCopy(_tail, 0, merged, 0, _tailLen);
            }
            else
            {
                int firstLen = _tail.Length - _tailPos;
                Buffer.BlockCopy(_tail, _tailPos, merged, 0, firstLen);
                Buffer.BlockCopy(_tail, 0, merged, firstLen, _tailPos);
            }

            string headText = Encoding.UTF8.GetString(_head, 0, _headLen);
            string tailText = Encoding.UTF8.GetString(merged);
            return truncated
                ? $"{headText}\n...[truncated {_totalBytes - _headLen - _tailLen} bytes]...\n{tailText}"
                : headText + tailText;
        }
    }

    private sealed class TrackedJob(SafeJobHandle handle)
    {
        private readonly Lock _gate = new();
        private bool _released;

        public bool TryAssignProcess(SafeProcessHandle processHandle)
        {
            lock (_gate)
            {
                if (_released || handle.IsInvalid || handle.IsClosed)
                {
                    return false;
                }
                return NativeMethods.AssignProcessToJobObject(handle, processHandle);
            }
        }

        public bool TryTerminate(uint exitCode)
        {
            lock (_gate)
            {
                if (_released || handle.IsInvalid || handle.IsClosed)
                {
                    return false;
                }
                try
                {
                    return NativeMethods.TerminateJobObject(handle, exitCode);
                }
                catch (ObjectDisposedException)
                {
                    return false;
                }
            }
        }

        public void Release()
        {
            lock (_gate)
            {
                if (_released)
                {
                    return;
                }
                _released = true;
                handle.Dispose();
            }
        }
    }

    private sealed class SafeJobHandle : SafeHandleZeroOrMinusOneIsInvalid
    {
        private SafeJobHandle() : base(ownsHandle: true)
        {
        }

        protected override bool ReleaseHandle() => NativeMethods.CloseHandle(handle);
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct FileTime
    {
        public uint DwLowDateTime;
        public uint DwHighDateTime;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct ByHandleFileInformation
    {
        public uint DwFileAttributes;
        public FileTime FtCreationTime;
        public FileTime FtLastAccessTime;
        public FileTime FtLastWriteTime;
        public uint DwVolumeSerialNumber;
        public uint NFileSizeHigh;
        public uint NFileSizeLow;
        public uint NNumberOfLinks;
        public uint NFileIndexHigh;
        public uint NFileIndexLow;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct SecurityAttributes
    {
        public int NLength;
        public nint LpSecurityDescriptor;
        [MarshalAs(UnmanagedType.Bool)]
        public bool BInheritHandle;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct StartupInfoW
    {
        public int Cb;
        public string? LpReserved;
        public string? LpDesktop;
        public string? LpTitle;
        public int DwX;
        public int DwY;
        public int DwXSize;
        public int DwYSize;
        public int DwXCountChars;
        public int DwYCountChars;
        public int DwFillAttribute;
        public uint DwFlags;
        public short WShowWindow;
        public short CbReserved2;
        public nint LpReserved2;
        public nint HStdInput;
        public nint HStdOutput;
        public nint HStdError;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct StartupInfoExW
    {
        public StartupInfoW StartupInfo;
        public nint LpAttributeList;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct ProcessInformation
    {
        public nint HProcess;
        public nint HThread;
        public uint DwProcessId;
        public uint DwThreadId;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct JobObjectBasicLimitInfo
    {
        public long PerProcessUserTimeLimit;
        public long PerJobUserTimeLimit;
        public uint LimitFlags;
        public nuint MinimumWorkingSetSize;
        public nuint MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public nuint Affinity;
        public uint PriorityClass;
        public uint SchedulingClass;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct IoCounters
    {
        public ulong ReadOperationCount;
        public ulong WriteOperationCount;
        public ulong OtherOperationCount;
        public ulong ReadTransferCount;
        public ulong WriteTransferCount;
        public ulong OtherTransferCount;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct JobObjectExtendedLimitInfo
    {
        public JobObjectBasicLimitInfo BasicLimitInformation;
        public IoCounters IoInfo;
        public nuint ProcessMemoryLimit;
        public nuint JobMemoryLimit;
        public nuint PeakProcessMemoryUsed;
        public nuint PeakJobMemoryUsed;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct JobObjectBasicUiRestrictions
    {
        public uint UiRestrictionsClass;
    }

    private static class NativeMethods
    {
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern SafeJobHandle CreateJobObjectW(nint lpJobAttributes, string? lpName);

        [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool SetInformationJobObject(
            SafeJobHandle hJob,
            int jobObjectInfoClass,
            ref JobObjectExtendedLimitInfo lpJobObjectInfo,
            uint cbJobObjectInfoLength);

        [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool SetInformationJobObject(
            SafeJobHandle hJob,
            int jobObjectInfoClass,
            ref JobObjectBasicUiRestrictions lpJobObjectInfo,
            uint cbJobObjectInfoLength);

        [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool AssignProcessToJobObject(SafeJobHandle hJob, SafeProcessHandle hProcess);

        [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool TerminateJobObject(SafeJobHandle hJob, uint uExitCode);

        [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool CreatePipe(
            out SafeFileHandle hReadPipe,
            out SafeFileHandle hWritePipe,
            ref SecurityAttributes lpPipeAttributes,
            uint nSize);

        [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool SetHandleInformation(SafeFileHandle hObject, uint dwMask, uint dwFlags);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern SafeFileHandle CreateFileW(
            string lpFileName,
            uint dwDesiredAccess,
            uint dwShareMode,
            nint lpSecurityAttributes,
            uint dwCreationDisposition,
            uint dwFlagsAndAttributes,
            nint hTemplateFile);

        [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool GetFileInformationByHandle(
            SafeFileHandle hFile,
            out ByHandleFileInformation lpFileInformation);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern uint GetFinalPathNameByHandleW(
            SafeFileHandle hFile,
            [Out] char[] lpszFilePath,
            uint cchFilePath,
            uint dwFlags);

        [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool InitializeProcThreadAttributeList(
            nint lpAttributeList,
            uint dwAttributeCount,
            uint dwFlags,
            ref nuint lpSize);

        [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool UpdateProcThreadAttribute(
            nint lpAttributeList,
            uint dwFlags,
            nuint attribute,
            nint lpValue,
            nuint cbSize,
            nint lpPreviousValue,
            nint lpReturnSize);

        [DllImport("kernel32.dll", ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern void DeleteProcThreadAttributeList(nint lpAttributeList);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool CreateProcessW(
            string? lpApplicationName,
            StringBuilder lpCommandLine,
            nint lpProcessAttributes,
            nint lpThreadAttributes,
            [MarshalAs(UnmanagedType.Bool)] bool inheritHandles,
            uint dwCreationFlags,
            nint lpEnvironment,
            string? lpCurrentDirectory,
            ref StartupInfoExW lpStartupInfo,
            out ProcessInformation lpProcessInformation);

        [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern uint ResumeThread(SafeFileHandle hThread);

        [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern uint WaitForSingleObject(SafeProcessHandle hHandle, uint dwMilliseconds);

        [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool GetExitCodeProcess(SafeProcessHandle hProcess, out uint lpExitCode);

        [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool TerminateProcess(SafeProcessHandle hProcess, uint uExitCode);

        [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool CloseHandle(nint hObject);
    }
}
