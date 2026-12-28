using System.Reflection;
using System.Runtime.InteropServices;

namespace AirCue.Core.Interop;

/// <summary>
/// Exact P/Invoke bindings for the approved cross-platform <c>cptdive_core</c> C ABI
/// (<c>Core/cpt_core_ffi.h</c>). All calls use <see cref="CallingConvention.Cdecl"/> and
/// exact symbol spelling.
/// </summary>
public static unsafe class CoreNative
{
    /// <summary>Logical DLL import name resolved via <see cref="NativeLibrary.SetDllImportResolver"/>.</summary>
    public const string LibraryName = "cptdive_core";

    /// <summary>Expected Windows native DLL file name.</summary>
    public const string WindowsDllFileName = "cptdive_core.dll";

    /// <summary>Matches <c>#define CPT_MAX_JSON_BYTES 65536u</c>.</summary>
    public const uint MaxJsonBytes = 65536u;

    /// <summary>Matches <c>#define CPT_PLATFORM_MACOS 1u</c>.</summary>
    public const uint PlatformMacOS = 1u;

    /// <summary>Matches <c>#define CPT_PLATFORM_WINDOWS 2u</c>.</summary>
    public const uint PlatformWindows = 2u;

    /// <summary>Maximum luminance buffer size accepted by Rust <c>cpt_delta</c> (16 MiB).</summary>
    public const int MaxDeltaBytes = 16 * 1024 * 1024;

    private static readonly object ResolverLock = new();
    private static nint _preloadedHandle;
    private static string? _configuredAbsolutePath;
    private static Func<string, nint>? _verifiedLoader;
    private static bool _resolverInstalled;

    static CoreNative()
    {
        EnsureResolverInstalled();
    }

    /// <summary>True when a handle has already been registered or resolved.</summary>
    public static bool IsHandleRegistered
    {
        get
        {
            lock (ResolverLock)
            {
                return _preloadedHandle != nint.Zero;
            }
        }
    }

    /// <summary>
    /// Installs the assembly-scoped <see cref="NativeLibrary"/> resolver (idempotent).
    /// </summary>
    public static void EnsureResolverInstalled()
    {
        lock (ResolverLock)
        {
            if (_resolverInstalled)
            {
                return;
            }
            NativeLibrary.SetDllImportResolver(typeof(CoreNative).Assembly, ResolveLibrary);
            _resolverInstalled = true;
        }
    }

    /// <summary>
    /// Registers a handle preloaded and verified by platform code (e.g. <c>NativeDllGuard</c>
    /// after Authenticode/SHA-256 verification).
    /// </summary>
    public static void RegisterPreloadedLibrary(nint handle)
    {
        if (handle == nint.Zero)
        {
            throw new ArgumentException("Library handle must be non-zero.", nameof(handle));
        }
        lock (ResolverLock)
        {
            _preloadedHandle = handle;
        }
    }

    /// <summary>
    /// Configures an explicit absolute path (and optional signature-verifying loader delegate)
    /// used when resolving <c>cptdive_core.dll</c>. Rejects relative paths to prevent DLL hijacking.
    /// </summary>
    public static void ConfigureLibraryPath(string absolutePath, Func<string, nint>? verifiedLoader = null)
    {
        if (string.IsNullOrWhiteSpace(absolutePath) || !Path.IsPathFullyQualified(absolutePath))
        {
            throw new ArgumentException("Native library path must be a fully qualified absolute path.", nameof(absolutePath));
        }

        lock (ResolverLock)
        {
            _configuredAbsolutePath = absolutePath;
            _verifiedLoader = verifiedLoader;
        }
    }

    /// <summary>
    /// Attempts to load and return the native library handle without executing any policy call.
    /// </summary>
    public static bool TryEnsureLoaded(out string? error)
    {
        try
        {
            nint handle = ResolveLibrary(LibraryName, typeof(CoreNative).Assembly, DllImportSearchPath.ApplicationDirectory);
            if (handle != nint.Zero)
            {
                error = null;
                return true;
            }
            error = $"Unable to locate {GetPlatformFileName()} in application directory.";
            return false;
        }
        catch (Exception ex) when (ex is DllNotFoundException or BadImageFormatException or UnauthorizedAccessException or InvalidOperationException)
        {
            error = ex.Message;
            return false;
        }
    }

    private static nint ResolveLibrary(string libraryName, Assembly assembly, DllImportSearchPath? searchPath)
    {
        _ = assembly;
        _ = searchPath;
        if (!string.Equals(libraryName, LibraryName, StringComparison.Ordinal))
        {
            return nint.Zero;
        }

        nint existing;
        string? configuredPath;
        Func<string, nint>? verifiedLoader;
        lock (ResolverLock)
        {
            existing = _preloadedHandle;
            configuredPath = _configuredAbsolutePath;
            verifiedLoader = _verifiedLoader;
        }

        if (existing != nint.Zero)
        {
            return existing;
        }

        if (!string.IsNullOrEmpty(configuredPath))
        {
            nint loaded = verifiedLoader is not null
                ? verifiedLoader(configuredPath)
                : NativeLibrary.Load(configuredPath);
            if (loaded == nint.Zero)
            {
                throw new DllNotFoundException($"Verified loader returned NULL for '{configuredPath}'.");
            }
            lock (ResolverLock)
            {
                _preloadedHandle = loaded;
            }
            return loaded;
        }

        // Strict application-directory probing only: NEVER search CWD or arbitrary PATH entries.
        string fileName = GetPlatformFileName();
        string baseDir = AppContext.BaseDirectory;
        string[] candidates =
        [
            Path.Combine(baseDir, fileName),
            Path.Combine(baseDir, "runtimes", GetRuntimeIdentifier(), "native", fileName),
        ];

        foreach (string candidate in candidates)
        {
            if (File.Exists(candidate) && NativeLibrary.TryLoad(candidate, out nint handle))
            {
                lock (ResolverLock)
                {
                    _preloadedHandle = handle;
                }
                return handle;
            }
        }

        return nint.Zero;
    }

    private static string GetPlatformFileName() =>
        OperatingSystem.IsWindows() ? WindowsDllFileName
        : OperatingSystem.IsMacOS() ? "libcptdive_core.dylib"
        : "libcptdive_core.so";

    private static string GetRuntimeIdentifier()
    {
        string os = OperatingSystem.IsWindows() ? "win"
            : OperatingSystem.IsMacOS() ? "osx"
            : "linux";
        string arch = RuntimeInformation.ProcessArchitecture switch
        {
            Architecture.Arm64 => "arm64",
            Architecture.X64 => "x64",
            Architecture.X86 => "x86",
            _ => "x64",
        };
        return $"{os}-{arch}";
    }

    // -------------------------------------------------------------------------
    // Approved C ABI signatures (MUST MATCH Core/cpt_core_ffi.h EXACTLY).
    // -------------------------------------------------------------------------

    /// <summary>C ABI: <c>char *CPT_CALL cpt_validate(const uint8_t *bytes, size_t len);</c></summary>
    [DllImport(LibraryName, EntryPoint = "cpt_validate", CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    internal static extern nint cpt_validate(byte* bytes, nuint len);

    /// <summary>C ABI: <c>char *CPT_CALL cpt_review(const uint8_t *bytes, size_t len);</c></summary>
    [DllImport(LibraryName, EntryPoint = "cpt_review", CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    internal static extern nint cpt_review(byte* bytes, nuint len);

    /// <summary>C ABI: <c>char *CPT_CALL cpt_parse_dsl(const uint8_t *bytes, size_t len);</c></summary>
    [DllImport(LibraryName, EntryPoint = "cpt_parse_dsl", CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    internal static extern nint cpt_parse_dsl(byte* bytes, nuint len);

    /// <summary>C ABI: <c>char *CPT_CALL cpt_validate_platform(const uint8_t *bytes, size_t len, uint32_t platform_id);</c></summary>
    [DllImport(LibraryName, EntryPoint = "cpt_validate_platform", CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    internal static extern nint cpt_validate_platform(byte* bytes, nuint len, uint platform_id);

    /// <summary>C ABI: <c>char *CPT_CALL cpt_review_platform(const uint8_t *bytes, size_t len, uint32_t platform_id);</c></summary>
    [DllImport(LibraryName, EntryPoint = "cpt_review_platform", CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    internal static extern nint cpt_review_platform(byte* bytes, nuint len, uint platform_id);

    /// <summary>C ABI: <c>char *CPT_CALL cpt_parse_dsl_platform(const uint8_t *bytes, size_t len, uint32_t platform_id);</c></summary>
    [DllImport(LibraryName, EntryPoint = "cpt_parse_dsl_platform", CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    internal static extern nint cpt_parse_dsl_platform(byte* bytes, nuint len, uint platform_id);

    /// <summary>C ABI: <c>void CPT_CALL cpt_free(char *value);</c></summary>
    [DllImport(LibraryName, EntryPoint = "cpt_free", CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    internal static extern void cpt_free(nint value);

    /// <summary>C ABI: <c>double CPT_CALL cpt_map(uint16_t unit, double origin, double span);</c></summary>
    [DllImport(LibraryName, EntryPoint = "cpt_map", CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    internal static extern double cpt_map(ushort unit, double origin, double span);

    /// <summary>C ABI: <c>double CPT_CALL cpt_delta(const uint8_t *before, const uint8_t *after, size_t len);</c></summary>
    [DllImport(LibraryName, EntryPoint = "cpt_delta", CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    internal static extern double cpt_delta(byte* before, byte* after, nuint len);
}
