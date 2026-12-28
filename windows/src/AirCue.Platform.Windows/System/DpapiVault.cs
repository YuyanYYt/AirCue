using System.ComponentModel;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using Microsoft.Win32.SafeHandles;

namespace AirCue.Platform.Windows.OsSystem;

/// <summary>
/// Windows DPAPI (<c>DataProtectionScope.CurrentUser</c>) vault and hardened path/IPC manager
/// implementing <see cref="ISecretVaultAndPaths"/>.
/// Stores secrets under <c>%LOCALAPPDATA%\AirCue\vault\</c> (or <c>AirCue Dev\vault\</c>) with
/// AirCue domain entropy plus per-install random salt, user-only protected DACLs, handle-based
/// reparse-point and single-hardlink validation, <c>ZeroMemory</c> cleanup, and zero plaintext fallback.
/// </summary>
/// <remarks>
/// On .NET 9 for Windows, <c>ProtectedData.Protect</c>/<c>Unprotect</c> invokes DPAPI with
/// <c>CRYPTPROTECT_UI_FORBIDDEN</c> semantics.
/// </remarks>
public sealed class DpapiVault : ISecretVaultAndPaths, IDisposable
{
    private const uint FileReadAttributes = 0x0080;
    private const uint FileShareAll = 0x00000007;
    private const uint OpenExisting = 3;
    private const uint FileFlagOpenReparsePoint = 0x00200000;
    private const uint FileFlagBackupSemantics = 0x02000000;
    private const uint FileAttributeReparsePoint = 0x00000400;
    private const uint CfUnicodeText = 13;
    private const uint GmemMoveable = 0x0002;
    private const uint GmemZeroInit = 0x0040;
    private const uint PipeAccessDuplex = 0x00000003;
    private const uint FileFlagOverlapped = 0x40000000;
    private const uint FileFlagFirstPipeInstance = 0x00080000;
    private const uint PipeTypeByte = 0x00000000;
    private const uint PipeReadModeByte = 0x00000000;
    private const uint PipeWait = 0x00000000;
    private const uint PipeRejectRemoteClients = 0x00000008;
    private const long MaxEncryptedBlobBytes = 64 * 1024;
    private const int MaxSavedClipboardBytes = 8 * 1024 * 1024;
    private const int MaxPendingClipboardSnapshots = 4;

    private static readonly HashSet<string> ReservedDosDeviceNames = new(StringComparer.OrdinalIgnoreCase)
    {
        "CON", "PRN", "AUX", "NUL", "CLOCK$", "CONIN$", "CONOUT$",
        "COM0", "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
        "LPT0", "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
    };

    // Domain-separated AirCue entropy combined with a DPAPI-protected per-install random salt.
    private static readonly byte[] AirCueDomainEntropy =
        Encoding.UTF8.GetBytes("AirCue.Windows.DPAPI.Vault.v1\0Entropy");

    private static readonly string[] PrivacyClipboardFormats =
    [
        "ExcludeClipboardContentFromMonitorProcessing",
        "CanIncludeInHistory",
        "CanUploadToCloudClipboard",
        "Clipboard Viewer Ignore",
    ];

    private readonly WtsSessionMonitor _sessionMonitor;
    private readonly bool _ownsSessionMonitor;
    private readonly SecurityIdentifier _currentUserSid;
    private readonly Lock _vaultLock = new();
    private readonly Lock _clipboardLock = new();
    private readonly Dictionary<uint, ClipboardBackup> _clipboardSnapshots = [];
    private readonly SemaphoreSlim _ioLock = new(1, 1);
    private byte[]? _combinedEntropy;
    private bool _disposed;

    /// <inheritdoc />
    public string DataDirectory { get; }

    /// <summary>Directory holding DPAPI-encrypted secret blobs (<c>%LOCALAPPDATA%\AirCue\vault\</c>).</summary>
    public string VaultDirectory { get; }

    /// <inheritdoc />
    public string CredentialsPath { get; }

    /// <inheritdoc />
    public string PreferencesPath { get; }

    /// <inheritdoc />
    public string HistoryDatabasePath { get; }

    /// <inheritdoc />
    public string LogsDirectory { get; }

    /// <inheritdoc />
    public event Action<SecureDesktopStatus>? SecureDesktopChanged
    {
        add => _sessionMonitor.SecureDesktopChanged += value;
        remove => _sessionMonitor.SecureDesktopChanged -= value;
    }

    /// <summary>Initializes a new DPAPI vault scoped to <c>%LOCALAPPDATA%\AirCue</c> (or <c>AirCue Dev</c>).</summary>
    public DpapiVault(
        bool isDevProfile = false,
        string? dataDirectoryOverride = null,
        WtsSessionMonitor? sessionMonitor = null)
    {
        string localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        DataDirectory = !string.IsNullOrWhiteSpace(dataDirectoryOverride)
            ? Path.GetFullPath(dataDirectoryOverride)
            : Path.Combine(localAppData, isDevProfile ? "AirCue Dev" : "AirCue");

        VaultDirectory = Path.Combine(DataDirectory, "vault");
        CredentialsPath = Path.Combine(DataDirectory, "credentials.json");
        PreferencesPath = Path.Combine(DataDirectory, "preferences.json");
        HistoryDatabasePath = Path.Combine(DataDirectory, "history.sqlite3");
        LogsDirectory = Path.Combine(DataDirectory, "Logs");

        using WindowsIdentity identity = WindowsIdentity.GetCurrent();
        _currentUserSid = identity.User
            ?? throw new InvalidOperationException("Unable to resolve current Windows user SID for vault ACLs.");

        if (sessionMonitor is null)
        {
            _sessionMonitor = new WtsSessionMonitor();
            _ownsSessionMonitor = true;
            if (OperatingSystem.IsWindows())
            {
                _sessionMonitor.Start();
            }
        }
        else
        {
            _sessionMonitor = sessionMonitor;
        }

        EnsureDirectoryHardened(DataDirectory);
        EnsureDirectoryHardened(VaultDirectory);
        EnsureDirectoryHardened(LogsDirectory);
    }

    /// <inheritdoc />
    public string NormalizeCredentialKey(string rawScopeKey, bool isSpeech = false)
    {
        string trimmed = TextRedaction.Trimmed(rawScopeKey);
        if (trimmed.Length == 0)
        {
            return isSpeech ? "speech|" : string.Empty;
        }

        if (trimmed.StartsWith("speech|", StringComparison.OrdinalIgnoreCase))
        {
            isSpeech = true;
            trimmed = trimmed[7..];
        }

        string normalized = NormalizeEndpoint(trimmed);
        return isSpeech ? $"speech|{normalized}" : normalized;
    }

    /// <inheritdoc />
    public async Task<string?> GetSecretAsync(string scopeKey, CancellationToken ct = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        string path = GetSecretBlobPath(scopeKey);
        await _ioLock.WaitAsync(ct).ConfigureAwait(false);
        byte[]? cipherBytes = null;
        byte[]? plainBytes = null;
        try
        {
            if (!File.Exists(path))
            {
                return null;
            }

            EnsureSafeStoragePath(path, isDirectory: false);
            cipherBytes = await ReadBoundedBytesAsync(path, MaxEncryptedBlobBytes, ct).ConfigureAwait(false);
            if (cipherBytes.Length == 0)
            {
                return null;
            }

            byte[] entropy = GetOrCreateCombinedEntropy();
            plainBytes = ProtectedData.Unprotect(cipherBytes, entropy, DataProtectionScope.CurrentUser);
            return Encoding.UTF8.GetString(plainBytes);
        }
        catch (CryptographicException ex)
        {
            throw new DiveError("DPAPI 凭据解密失败，已拒绝回退至明文。", ex);
        }
        finally
        {
            if (plainBytes is not null)
            {
                CryptographicOperations.ZeroMemory(plainBytes);
            }
            if (cipherBytes is not null)
            {
                CryptographicOperations.ZeroMemory(cipherBytes);
            }
            _ioLock.Release();
        }
    }

    /// <inheritdoc />
    public async Task SetSecretAsync(string scopeKey, ReadOnlyMemory<char> secret, CancellationToken ct = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        if (secret.IsEmpty)
        {
            await DeleteSecretAsync(scopeKey, ct).ConfigureAwait(false);
            return;
        }

        string path = GetSecretBlobPath(scopeKey);
        char[] tempChars = secret.ToArray();
        byte[]? plainBytes = null;
        byte[]? cipherBytes = null;

        await _ioLock.WaitAsync(ct).ConfigureAwait(false);
        try
        {
            plainBytes = Encoding.UTF8.GetBytes(tempChars);
            byte[] entropy = GetOrCreateCombinedEntropy();
            cipherBytes = ProtectedData.Protect(plainBytes, entropy, DataProtectionScope.CurrentUser);
            await WriteAllBytesAtomicSafeInternalAsync(path, cipherBytes, ct).ConfigureAwait(false);
        }
        catch (CryptographicException ex)
        {
            throw new DiveError("DPAPI 凭据加密失败，未写入任何明文数据。", ex);
        }
        finally
        {
            CryptographicOperations.ZeroMemory(MemoryMarshal.AsBytes(tempChars.AsSpan()));
            if (plainBytes is not null)
            {
                CryptographicOperations.ZeroMemory(plainBytes);
            }
            if (cipherBytes is not null)
            {
                CryptographicOperations.ZeroMemory(cipherBytes);
            }
            _ioLock.Release();
        }
    }

    /// <inheritdoc />
    public async Task DeleteSecretAsync(string scopeKey, CancellationToken ct = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        string path = GetSecretBlobPath(scopeKey);
        await _ioLock.WaitAsync(ct).ConfigureAwait(false);
        try
        {
            if (File.Exists(path))
            {
                EnsureSafeStoragePath(path, isDirectory: false);
                File.Delete(path);
            }
        }
        finally
        {
            _ioLock.Release();
        }
    }

    /// <inheritdoc />
    public void EnsureSafeStoragePath(string path, bool isDirectory)
    {
        if (string.IsNullOrWhiteSpace(path))
        {
            throw new ArgumentException("Path must not be empty.", nameof(path));
        }

        ValidateRawStoragePath(path);
        string fullPath = Path.GetFullPath(path);
        ValidateRawStoragePath(fullPath);

        // Validate every existing ancestor directory against reparse points (symlinks/junctions).
        string? current = fullPath;
        while (!string.IsNullOrEmpty(current))
        {
            bool expectDir = !string.Equals(current, fullPath, StringComparison.OrdinalIgnoreCase) || isDirectory;
            if ((expectDir && Directory.Exists(current)) || (!expectDir && File.Exists(current)))
            {
                ValidateHandleNoReparseOrHardlink(current, expectDir);
            }

            string? parent = Path.GetDirectoryName(current);
            if (string.Equals(parent, current, StringComparison.OrdinalIgnoreCase))
            {
                break;
            }
            current = parent;
        }
    }

    /// <inheritdoc />
    public async Task WriteAllBytesAtomicSafeAsync(string path, ReadOnlyMemory<byte> bytes, CancellationToken ct = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        await _ioLock.WaitAsync(ct).ConfigureAwait(false);
        try
        {
            await WriteAllBytesAtomicSafeInternalAsync(path, bytes, ct).ConfigureAwait(false);
        }
        finally
        {
            _ioLock.Release();
        }
    }

    /// <inheritdoc />
    public SecureDesktopStatus QuerySecureDesktopStatus() => _sessionMonitor.QuerySecureDesktopStatus();

    /// <inheritdoc />
    public uint GetClipboardSequenceNumber() => NativeMethods.GetClipboardSequenceNumber();

    /// <inheritdoc />
    public Task<ClipboardLease> SetPrivateClipboardTextAsync(string text, CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        if (!NativeMethods.OpenClipboard(nint.Zero))
        {
            throw new DiveError("无法打开系统剪贴板。");
        }

        ClipboardBackup? snapshot = null;
        bool storedSnapshot = false;
        try
        {
            bool hadData = NativeMethods.EnumClipboardFormats(0) != 0;
            snapshot = CaptureClipboardSnapshot();
            if (hadData && snapshot is null)
            {
                throw new DiveError("剪贴板包含无法安全备份的格式（如位图、图元文件或超大对象），已中止覆盖以防数据丢失。");
            }

            if (!NativeMethods.EmptyClipboard())
            {
                throw new DiveError("无法清空系统剪贴板。");
            }

            byte[] utf16 = Encoding.Unicode.GetBytes((text ?? string.Empty) + "\0");
            try
            {
                if (!SetClipboardBytes(CfUnicodeText, utf16))
                {
                    RestoreSnapshotUnderOpenClipboard(snapshot, hadData);
                    throw new DiveError("无法写入受保护剪贴板文本。");
                }
            }
            finally
            {
                CryptographicOperations.ZeroMemory(utf16);
            }

            byte[] zeroDword = [0, 0, 0, 0];
            foreach (string formatName in PrivacyClipboardFormats)
            {
                uint fmt = NativeMethods.RegisterClipboardFormatW(formatName);
                if (fmt == 0 || !SetClipboardBytes(fmt, zeroDword))
                {
                    // Clear partial/unflagged plaintext immediately and restore prior clipboard.
                    RestoreSnapshotUnderOpenClipboard(snapshot, hadData);
                    throw new DiveError($"无法写入剪贴板隐私保护格式：{formatName}");
                }
            }

            uint seq = NativeMethods.GetClipboardSequenceNumber();
            StorePendingSnapshot(seq, snapshot ?? new ClipboardBackup([], false));
            storedSnapshot = true;
            return Task.FromResult(new ClipboardLease(seq, hadData));
        }
        finally
        {
            if (!storedSnapshot && snapshot is not null)
            {
                snapshot.ZeroAndClear();
            }
            _ = NativeMethods.CloseClipboard();
        }
    }

    /// <inheritdoc />
    public Task RestoreClipboardAsync(ClipboardLease lease, CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(lease);
        ct.ThrowIfCancellationRequested();

        ClipboardBackup? snapshot = TakePendingSnapshot(lease.InitialSequenceNumber);
        try
        {
            if (NativeMethods.GetClipboardSequenceNumber() != lease.InitialSequenceNumber)
            {
                return Task.CompletedTask;
            }

            if (!NativeMethods.OpenClipboard(nint.Zero))
            {
                return Task.CompletedTask;
            }

            try
            {
                if (!lease.HadOriginalData)
                {
                    _ = NativeMethods.EmptyClipboard();
                }
                else if (snapshot is { Entries.Count: > 0 })
                {
                    RestoreSnapshotUnderOpenClipboard(snapshot, hadOriginalData: true);
                }
                // If HadOriginalData is true but no snapshot is available, do not wipe the user's clipboard blindly.
            }
            finally
            {
                _ = NativeMethods.CloseClipboard();
            }

            return Task.CompletedTask;
        }
        finally
        {
            snapshot?.ZeroAndClear();
        }
    }

    /// <inheritdoc />
    public bool TryAcquireSingleInstance(out IDisposable? instanceLease)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        string sidHash = ComputeHexSha256(_currentUserSid.Value)[..16];
        string mutexName = $@"Local\AirCue.SingleInstance.{sidHash}";
        string pipePath = $@"\\.\pipe\AirCue.IPC.{sidHash}";

        var mutex = new Mutex(initiallyOwned: true, mutexName, out bool createdNew);
        if (!createdNew)
        {
            mutex.Dispose();
            instanceLease = null;
            return false;
        }

        NamedPipeServerStream? pipe = null;
        try
        {
            var pipeSecurity = new PipeSecurity();
            pipeSecurity.SetAccessRuleProtection(isProtected: true, preserveInheritance: false);
            pipeSecurity.SetOwner(_currentUserSid);
            pipeSecurity.AddAccessRule(new PipeAccessRule(
                _currentUserSid,
                PipeAccessRights.FullControl,
                AccessControlType.Allow));

            byte[] sdBytes = pipeSecurity.GetSecurityDescriptorBinaryForm();
            SafePipeHandle pipeHandle;
            unsafe
            {
                fixed (byte* pSd = sdBytes)
                {
                    var secAttr = new SecurityAttributes
                    {
                        NLength = Marshal.SizeOf<SecurityAttributes>(),
                        LpSecurityDescriptor = (nint)pSd,
                        BInheritHandle = false,
                    };

                    // Create directly via CreateNamedPipeW so PIPE_REJECT_REMOTE_CLIENTS and
                    // FILE_FLAG_FIRST_PIPE_INSTANCE take effect atomically at creation time.
                    pipeHandle = NativeMethods.CreateNamedPipeW(
                        pipePath,
                        PipeAccessDuplex | FileFlagOverlapped | FileFlagFirstPipeInstance,
                        PipeTypeByte | PipeReadModeByte | PipeWait | PipeRejectRemoteClients,
                        nMaxInstances: 1,
                        nOutBufferSize: 4096,
                        nInBufferSize: 4096,
                        nDefaultTimeOut: 0,
                        ref secAttr);
                }
            }

            if (pipeHandle.IsInvalid)
            {
                int err = Marshal.GetLastWin32Error();
                pipeHandle.Dispose();
                throw new Win32Exception(err, "CreateNamedPipeW failed.");
            }

            try
            {
                pipe = new NamedPipeServerStream(PipeDirection.InOut, isAsync: true, isConnected: false, pipeHandle);
            }
            catch
            {
                pipeHandle.Dispose();
                throw;
            }

            instanceLease = new SingleInstanceLease(mutex, pipe);
            return true;
        }
        catch
        {
            pipe?.Dispose();
            mutex.ReleaseMutex();
            mutex.Dispose();
            throw;
        }
    }

    /// <inheritdoc />
    public TimeSpan GetAdvisoryLastInputIdleTime()
    {
        var info = new LastInputInfo { CbSize = (uint)Marshal.SizeOf<LastInputInfo>() };
        if (!NativeMethods.GetLastInputInfo(ref info))
        {
            return TimeSpan.Zero;
        }

        uint elapsedMs = unchecked((uint)Environment.TickCount - info.DwTime);
        return TimeSpan.FromMilliseconds(elapsedMs);
    }

    /// <inheritdoc />
    public void Dispose()
    {
        if (_disposed)
        {
            return;
        }

        lock (_vaultLock)
        {
            if (_combinedEntropy is not null)
            {
                CryptographicOperations.ZeroMemory(_combinedEntropy);
                _combinedEntropy = null;
            }
        }

        lock (_clipboardLock)
        {
            foreach (ClipboardBackup backup in _clipboardSnapshots.Values)
            {
                backup.ZeroAndClear();
            }
            _clipboardSnapshots.Clear();
        }

        if (_ownsSessionMonitor)
        {
            _sessionMonitor.Dispose();
        }

        _ioLock.Dispose();
        _disposed = true;
    }

    private string GetSecretBlobPath(string scopeKey)
    {
        string normalized = NormalizeCredentialKey(scopeKey);
        if (normalized.Length == 0)
        {
            throw new ArgumentException("Credential scope key must not be empty.", nameof(scopeKey));
        }

        string hash = ComputeHexSha256(normalized);
        return Path.Combine(VaultDirectory, $"{hash}.bin");
    }

    private byte[] GetOrCreateCombinedEntropy()
    {
        lock (_vaultLock)
        {
            if (_combinedEntropy is not null)
            {
                return _combinedEntropy;
            }

            string saltPath = Path.Combine(VaultDirectory, "install.entropy.bin");
            byte[] salt;
            if (File.Exists(saltPath))
            {
                EnsureSafeStoragePath(saltPath, isDirectory: false);
                byte[] wrapped = ReadBoundedBytesSync(saltPath, MaxEncryptedBlobBytes);
                try
                {
                    salt = ProtectedData.Unprotect(wrapped, AirCueDomainEntropy, DataProtectionScope.CurrentUser);
                }
                finally
                {
                    CryptographicOperations.ZeroMemory(wrapped);
                }
            }
            else
            {
                salt = RandomNumberGenerator.GetBytes(32);
                byte[] wrapped = ProtectedData.Protect(salt, AirCueDomainEntropy, DataProtectionScope.CurrentUser);
                try
                {
                    WriteAllBytesAtomicSafeSync(saltPath, wrapped);
                }
                finally
                {
                    CryptographicOperations.ZeroMemory(wrapped);
                }
            }

            byte[] combined = new byte[AirCueDomainEntropy.Length + salt.Length];
            Buffer.BlockCopy(AirCueDomainEntropy, 0, combined, 0, AirCueDomainEntropy.Length);
            Buffer.BlockCopy(salt, 0, combined, AirCueDomainEntropy.Length, salt.Length);
            CryptographicOperations.ZeroMemory(salt);
            _combinedEntropy = combined;
            return combined;
        }
    }

    private async Task WriteAllBytesAtomicSafeInternalAsync(string path, ReadOnlyMemory<byte> bytes, CancellationToken ct)
    {
        string fullPath = Path.GetFullPath(path);
        string? parentDir = Path.GetDirectoryName(fullPath);
        if (string.IsNullOrEmpty(parentDir))
        {
            throw new ArgumentException("Target file must have a valid parent directory.", nameof(path));
        }

        EnsureDirectoryHardened(parentDir);
        if (File.Exists(fullPath))
        {
            EnsureSafeStoragePath(fullPath, isDirectory: false);
        }

        string tempPath = Path.Combine(parentDir, $".{Path.GetFileName(fullPath)}.{Guid.NewGuid():N}.tmp");
        try
        {
            FileSecurity fileSecurity = CreateOwnerOnlyFileSecurity();
            await using (FileStream fs = FileSystemAclExtensions.Create(
                new FileInfo(tempPath),
                FileMode.CreateNew,
                FileSystemRights.Write,
                FileShare.None,
                4096,
                FileOptions.Asynchronous | FileOptions.WriteThrough,
                fileSecurity))
            {
                ValidateHandleNoReparseOrHardlink(tempPath, isDirectory: false);
                await fs.WriteAsync(bytes, ct).ConfigureAwait(false);
                await fs.FlushAsync(ct).ConfigureAwait(false);
            }

            File.Move(tempPath, fullPath, overwrite: true);
            ValidateHandleNoReparseOrHardlink(fullPath, isDirectory: false);
        }
        catch
        {
            TryDeleteTempFile(tempPath);
            throw;
        }
    }

    private void WriteAllBytesAtomicSafeSync(string path, ReadOnlySpan<byte> bytes)
    {
        string fullPath = Path.GetFullPath(path);
        string? parentDir = Path.GetDirectoryName(fullPath);
        if (string.IsNullOrEmpty(parentDir))
        {
            throw new ArgumentException("Target file must have a valid parent directory.", nameof(path));
        }

        EnsureDirectoryHardened(parentDir);
        string tempPath = Path.Combine(parentDir, $".{Path.GetFileName(fullPath)}.{Guid.NewGuid():N}.tmp");
        try
        {
            FileSecurity fileSecurity = CreateOwnerOnlyFileSecurity();
            using (FileStream fs = FileSystemAclExtensions.Create(
                new FileInfo(tempPath),
                FileMode.CreateNew,
                FileSystemRights.Write,
                FileShare.None,
                4096,
                FileOptions.WriteThrough,
                fileSecurity))
            {
                ValidateHandleNoReparseOrHardlink(tempPath, isDirectory: false);
                fs.Write(bytes);
                fs.Flush(flushToDisk: true);
            }

            File.Move(tempPath, fullPath, overwrite: true);
            ValidateHandleNoReparseOrHardlink(fullPath, isDirectory: false);
        }
        catch
        {
            TryDeleteTempFile(tempPath);
            throw;
        }
    }

    private void EnsureDirectoryHardened(string dirPath)
    {
        string fullPath = Path.GetFullPath(dirPath);
        if (!Directory.Exists(fullPath))
        {
            Directory.CreateDirectory(fullPath);
        }

        ValidateHandleNoReparseOrHardlink(fullPath, isDirectory: true);

        var security = new DirectorySecurity();
        security.SetAccessRuleProtection(isProtected: true, preserveInheritance: false);
        security.SetOwner(_currentUserSid);
        security.AddAccessRule(new FileSystemAccessRule(
            _currentUserSid,
            FileSystemRights.FullControl,
            InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit,
            PropagationFlags.None,
            AccessControlType.Allow));
        new DirectoryInfo(fullPath).SetAccessControl(security);
    }

    private FileSecurity CreateOwnerOnlyFileSecurity()
    {
        var security = new FileSecurity();
        security.SetAccessRuleProtection(isProtected: true, preserveInheritance: false);
        security.SetOwner(_currentUserSid);
        security.AddAccessRule(new FileSystemAccessRule(
            _currentUserSid,
            FileSystemRights.FullControl,
            AccessControlType.Allow));
        return security;
    }

    private static void ValidateRawStoragePath(string path)
    {
        if (string.IsNullOrWhiteSpace(path))
        {
            throw new DiveError("拒绝访问空白存储路径。");
        }

        foreach (char ch in path)
        {
            if (ch < 0x20)
            {
                throw new DiveError("拒绝访问包含控制字符的存储路径。");
            }
        }

        string trimmed = path.TrimStart();
        if (trimmed.StartsWith(@"\\?\", StringComparison.Ordinal)
            || trimmed.StartsWith(@"\\.\", StringComparison.Ordinal)
            || trimmed.StartsWith(@"\??\", StringComparison.Ordinal)
            || trimmed.StartsWith("//?/", StringComparison.Ordinal)
            || trimmed.StartsWith("//./", StringComparison.Ordinal)
            || trimmed.StartsWith("/??/", StringComparison.Ordinal)
            || trimmed.StartsWith(@"\\", StringComparison.Ordinal)
            || trimmed.StartsWith("//", StringComparison.Ordinal))
        {
            throw new DiveError("拒绝访问 UNC、设备或 NT 命名空间存储路径。");
        }

        int colonCheckStart = 0;
        if (trimmed.Length >= 2 && trimmed[1] == ':')
        {
            if (!char.IsAsciiLetter(trimmed[0]) || (trimmed.Length >= 3 && trimmed[2] != '\\' && trimmed[2] != '/'))
            {
                throw new DiveError("拒绝访问非标准盘符或盘符相对存储路径。");
            }
            colonCheckStart = 2;
        }

        if (trimmed.IndexOf(':', colonCheckStart) >= 0)
        {
            throw new DiveError("拒绝访问包含备用数据流（ADS）冒号的存储路径。");
        }

        string[] segments = trimmed[colonCheckStart..].Split(['\\', '/'], StringSplitOptions.RemoveEmptyEntries);
        foreach (string segment in segments)
        {
            string clean = segment.TrimEnd(' ', '.');
            int dot = clean.IndexOf('.');
            string baseName = (dot >= 0 ? clean[..dot] : clean).TrimEnd(' ', '.');
            if (baseName.Length > 0 && ReservedDosDeviceNames.Contains(baseName))
            {
                throw new DiveError($"拒绝访问保留 DOS 设备名路径：{baseName}");
            }
        }
    }

    private static async Task<byte[]> ReadBoundedBytesAsync(string path, long maxBytes, CancellationToken ct)
    {
        await using var fs = new FileStream(
            path,
            FileMode.Open,
            FileAccess.Read,
            FileShare.Read,
            4096,
            FileOptions.Asynchronous);

        if (fs.Length > maxBytes)
        {
            throw new DiveError($"拒绝读取超过上限（{maxBytes} bytes）的加密凭据文件。");
        }

        using var ms = new MemoryStream((int)Math.Min(fs.Length, maxBytes));
        byte[] buffer = new byte[4096];
        long total = 0;
        try
        {
            while (true)
            {
                int read = await fs.ReadAsync(buffer.AsMemory(0, buffer.Length), ct).ConfigureAwait(false);
                if (read == 0)
                {
                    break;
                }
                total += read;
                if (total > maxBytes)
                {
                    throw new DiveError($"拒绝读取超过上限（{maxBytes} bytes）的加密凭据文件。");
                }
                ms.Write(buffer, 0, read);
            }
            return ms.ToArray();
        }
        finally
        {
            CryptographicOperations.ZeroMemory(buffer);
            if (ms.TryGetBuffer(out ArraySegment<byte> seg) && seg.Array is not null)
            {
                CryptographicOperations.ZeroMemory(seg.Array.AsSpan(seg.Offset, seg.Count));
            }
        }
    }

    private static byte[] ReadBoundedBytesSync(string path, long maxBytes)
    {
        using var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 4096);
        if (fs.Length > maxBytes)
        {
            throw new DiveError($"拒绝读取超过上限（{maxBytes} bytes）的加密熵文件。");
        }

        using var ms = new MemoryStream((int)Math.Min(fs.Length, maxBytes));
        byte[] buffer = new byte[4096];
        long total = 0;
        try
        {
            int read;
            while ((read = fs.Read(buffer, 0, buffer.Length)) > 0)
            {
                total += read;
                if (total > maxBytes)
                {
                    throw new DiveError($"拒绝读取超过上限（{maxBytes} bytes）的加密熵文件。");
                }
                ms.Write(buffer, 0, read);
            }
            return ms.ToArray();
        }
        finally
        {
            CryptographicOperations.ZeroMemory(buffer);
            if (ms.TryGetBuffer(out ArraySegment<byte> seg) && seg.Array is not null)
            {
                CryptographicOperations.ZeroMemory(seg.Array.AsSpan(seg.Offset, seg.Count));
            }
        }
    }

    private static void ValidateHandleNoReparseOrHardlink(string path, bool isDirectory)
    {
        using SafeFileHandle handle = NativeMethods.CreateFileW(
            path,
            FileReadAttributes,
            FileShareAll,
            nint.Zero,
            OpenExisting,
            FileFlagOpenReparsePoint | FileFlagBackupSemantics,
            nint.Zero);

        if (handle.IsInvalid)
        {
            throw new Win32Exception(Marshal.GetLastWin32Error(), $"Unable to open handle for path safety check: {path}");
        }

        if (!NativeMethods.GetFileInformationByHandle(handle, out ByHandleFileInformation info))
        {
            throw new Win32Exception(Marshal.GetLastWin32Error(), $"GetFileInformationByHandle failed for: {path}");
        }

        if ((info.DwFileAttributes & FileAttributeReparsePoint) != 0)
        {
            throw new DiveError($"拒绝访问符号链接或重解析点路径：{path}");
        }

        if (!isDirectory && info.NNumberOfLinks != 1)
        {
            throw new DiveError($"拒绝访问多硬链接文件（links={info.NNumberOfLinks}）：{path}");
        }
    }

    private static string NormalizeEndpoint(string raw)
    {
        string value = raw.Trim().TrimEnd('/');
        if (value.EndsWith("/v1", StringComparison.OrdinalIgnoreCase))
        {
            value = value[..^3].TrimEnd('/');
        }
        return value.ToLowerInvariant();
    }

    private static string ComputeHexSha256(string text)
    {
        byte[] input = Encoding.UTF8.GetBytes(text);
        byte[] digest = SHA256.HashData(input);
        return Convert.ToHexStringLower(digest);
    }

    private static ClipboardBackup? CaptureClipboardSnapshot()
    {
        var entries = new List<SavedClipboardEntry>();
        bool hadMonitorExcluded = false;
        uint excludeFmt = NativeMethods.RegisterClipboardFormatW("ExcludeClipboardContentFromMonitorProcessing");
        uint format = 0;
        while ((format = NativeMethods.EnumClipboardFormats(format)) != 0)
        {
            // Abort overwrite rather than wiping non-memory handles (GDI bitmaps/metafiles/palettes, CF_OWNERDISPLAY, CF_DSP*).
            if (format is 2 or 3 or 9 or 14 or 0x80 or 0x81 or 0x82 or 0x83 or 0x8E)
            {
                return null;
            }

            nint hData = NativeMethods.GetClipboardData(format);
            if (hData == nint.Zero)
            {
                return null;
            }

            nuint size = NativeMethods.GlobalSize(hData);
            if (size == 0 || size > (nuint)MaxSavedClipboardBytes)
            {
                return null;
            }

            nint locked = NativeMethods.GlobalLock(hData);
            if (locked == nint.Zero)
            {
                return null;
            }

            try
            {
                byte[] copy = new byte[(int)size];
                Marshal.Copy(locked, copy, 0, copy.Length);
                entries.Add(new SavedClipboardEntry(format, copy));
                if (excludeFmt != 0 && format == excludeFmt)
                {
                    hadMonitorExcluded = true;
                }
            }
            finally
            {
                _ = NativeMethods.GlobalUnlock(hData);
            }
        }

        return new ClipboardBackup(entries, hadMonitorExcluded);
    }

    private static void RestoreSnapshotUnderOpenClipboard(ClipboardBackup? snapshot, bool hadOriginalData)
    {
        if (!NativeMethods.EmptyClipboard())
        {
            return;
        }

        if (!hadOriginalData || snapshot is null || snapshot.Entries.Count == 0)
        {
            return;
        }

        uint excludeFmt = NativeMethods.RegisterClipboardFormatW("ExcludeClipboardContentFromMonitorProcessing");
        bool restoredExcludeFlag = false;
        foreach (SavedClipboardEntry entry in snapshot.Entries)
        {
            if (SetClipboardBytes(entry.Format, entry.Data) && excludeFmt != 0 && entry.Format == excludeFmt)
            {
                restoredExcludeFlag = true;
            }
        }

        if (snapshot.HadMonitorExcludedFlag && !restoredExcludeFlag && excludeFmt != 0)
        {
            byte[] zeroDword = [0, 0, 0, 0];
            _ = SetClipboardBytes(excludeFmt, zeroDword);
        }
    }

    private void StorePendingSnapshot(uint sequenceNumber, ClipboardBackup snapshot)
    {
        lock (_clipboardLock)
        {
            if (_clipboardSnapshots.Remove(sequenceNumber, out ClipboardBackup? previous))
            {
                previous.ZeroAndClear();
            }

            if (_clipboardSnapshots.Count >= MaxPendingClipboardSnapshots)
            {
                foreach (ClipboardBackup stale in _clipboardSnapshots.Values)
                {
                    stale.ZeroAndClear();
                }
                _clipboardSnapshots.Clear();
            }

            _clipboardSnapshots[sequenceNumber] = snapshot;
        }
    }

    private ClipboardBackup? TakePendingSnapshot(uint sequenceNumber)
    {
        lock (_clipboardLock)
        {
            return _clipboardSnapshots.Remove(sequenceNumber, out ClipboardBackup? snapshot)
                ? snapshot
                : null;
        }
    }

    private static bool SetClipboardBytes(uint format, byte[] data)
    {
        nint hMem = NativeMethods.GlobalAlloc(GmemMoveable | GmemZeroInit, (nuint)data.Length);
        if (hMem == nint.Zero)
        {
            return false;
        }

        nint ptr = NativeMethods.GlobalLock(hMem);
        if (ptr == nint.Zero)
        {
            _ = NativeMethods.GlobalFree(hMem);
            return false;
        }

        try
        {
            Marshal.Copy(data, 0, ptr, data.Length);
        }
        finally
        {
            _ = NativeMethods.GlobalUnlock(hMem);
        }

        if (NativeMethods.SetClipboardData(format, hMem) == nint.Zero)
        {
            nint wipePtr = NativeMethods.GlobalLock(hMem);
            if (wipePtr != nint.Zero)
            {
                try
                {
                    ZeroUnmanagedMemory(wipePtr, data.Length);
                }
                finally
                {
                    _ = NativeMethods.GlobalUnlock(hMem);
                }
            }
            _ = NativeMethods.GlobalFree(hMem);
            return false;
        }
        return true;
    }

    private static unsafe void ZeroUnmanagedMemory(nint ptr, int length)
    {
        if (ptr == nint.Zero || length <= 0)
        {
            return;
        }
        CryptographicOperations.ZeroMemory(new Span<byte>((void*)ptr, length));
    }

    private static void TryDeleteTempFile(string path)
    {
        try
        {
            if (File.Exists(path))
            {
                File.Delete(path);
            }
        }
        catch (IOException)
        {
        }
        catch (UnauthorizedAccessException)
        {
        }
    }

    private sealed class SingleInstanceLease(Mutex mutex, NamedPipeServerStream pipe) : IDisposable
    {
        private bool _disposed;

        public void Dispose()
        {
            if (_disposed)
            {
                return;
            }
            _disposed = true;
            pipe.Dispose();
            try
            {
                mutex.ReleaseMutex();
            }
            catch (ApplicationException)
            {
            }
            mutex.Dispose();
        }
    }

    private sealed record SavedClipboardEntry(uint Format, byte[] Data);

    private sealed class ClipboardBackup(List<SavedClipboardEntry> entries, bool hadMonitorExcludedFlag)
    {
        public List<SavedClipboardEntry> Entries { get; } = entries;
        public bool HadMonitorExcludedFlag { get; } = hadMonitorExcludedFlag;

        public void ZeroAndClear()
        {
            foreach (SavedClipboardEntry entry in Entries)
            {
                CryptographicOperations.ZeroMemory(entry.Data);
            }
            Entries.Clear();
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct SecurityAttributes
    {
        public int NLength;
        public nint LpSecurityDescriptor;
        [MarshalAs(UnmanagedType.Bool)]
        public bool BInheritHandle;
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
    private struct LastInputInfo
    {
        public uint CbSize;
        public uint DwTime;
    }

    private static class NativeMethods
    {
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
        public static extern SafePipeHandle CreateNamedPipeW(
            string lpName,
            uint dwOpenMode,
            uint dwPipeMode,
            uint nMaxInstances,
            uint nOutBufferSize,
            uint nInBufferSize,
            uint nDefaultTimeOut,
            ref SecurityAttributes lpSecurityAttributes);

        [DllImport("user32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool GetLastInputInfo(ref LastInputInfo plii);

        [DllImport("user32.dll", ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern uint GetClipboardSequenceNumber();

        [DllImport("user32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool OpenClipboard(nint hWndNewOwner);

        [DllImport("user32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool CloseClipboard();

        [DllImport("user32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool EmptyClipboard();

        [DllImport("user32.dll", ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern uint EnumClipboardFormats(uint format);

        [DllImport("user32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern nint GetClipboardData(uint uFormat);

        [DllImport("user32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern nint SetClipboardData(uint uFormat, nint hMem);

        [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern uint RegisterClipboardFormatW(string lpszFormat);

        [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern nint GlobalAlloc(uint uFlags, nuint dwBytes);

        [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern nint GlobalFree(nint hMem);

        [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern nint GlobalLock(nint hMem);

        [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool GlobalUnlock(nint hMem);

        [DllImport("kernel32.dll", ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern nuint GlobalSize(nint hMem);
    }
}
