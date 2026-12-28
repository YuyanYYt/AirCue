using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
using System.Text;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using Microsoft.Win32;

namespace AirCue.Platform.Windows.OsSystem;

/// <summary>
/// Discovers installed Windows desktop and packaged applications using:
/// <c>Shell:AppsFolder</c> enumeration, Start Menu <c>.lnk</c> resolution (<c>IShellLinkW</c>),
/// Registry <c>App Paths</c>, and <c>AssocQueryStringW</c> default browser/mail associations.
/// </summary>
public sealed class WindowsAppCatalog
{
    private const uint AssocFNone = 0;
    private const uint AssocStrExecutable = 2;
    private const uint SigdnNormalDisplay = 0x00000000;
    private const uint SigdnDesktopAbsoluteParsing = 0x80028000;
    private const uint CoinitApartmentThreaded = 0x2;
    private const int RpcEChangedMode = unchecked((int)0x80010106);

    private static readonly Guid ClsidShellLink = new("00021401-0000-0000-C000-000000000046");
    private static readonly Guid IidIShellItem = new("43826D1E-E718-42EE-BC55-A1E261C37BFE");
    private static readonly Guid IidIEnumShellItems = new("70629033-E363-4A28-A567-0DB78006E6D7");
    private static readonly Guid BhidEnumItems = new("94F60519-2850-4924-AA5A-D15E84868039");

    private readonly ILogSink _log;

    /// <summary>Initializes a new Windows application catalog.</summary>
    public WindowsAppCatalog(ILogSink? log = null)
    {
        _log = log ?? NullLogSink.Instance;
    }

    /// <summary>Discovers deduplicated installed desktop and AUMID applications.</summary>
    public Task<IReadOnlyList<AppTarget>> DiscoverAppsAsync(CancellationToken ct = default)
    {
        var tcs = new TaskCompletionSource<IReadOnlyList<AppTarget>>(TaskCreationOptions.RunContinuationsAsynchronously);
        var sta = new Thread(() =>
        {
            int coInit = NativeMethods.CoInitializeEx(nint.Zero, CoinitApartmentThreaded);
            bool uninit = coInit is 0 or 1;
            try
            {
                ct.ThrowIfCancellationRequested();
                tcs.TrySetResult(DiscoverAppsOnSta(ct));
            }
            catch (OperationCanceledException)
            {
                tcs.TrySetCanceled(ct);
            }
            catch (Exception ex) when (ex is not OutOfMemoryException)
            {
                _log.Write(LogLevel.Warning, nameof(WindowsAppCatalog), "Application discovery encountered an error.", ex);
                tcs.TrySetResult([]);
            }
            finally
            {
                if (uninit && coInit != RpcEChangedMode)
                {
                    NativeMethods.CoUninitialize();
                }
            }
        })
        {
            Name = "AirCue.AppCatalogSTA",
            IsBackground = true,
        };
        sta.SetApartmentState(ApartmentState.STA);
        sta.Start();
        return tcs.Task;
    }

    /// <summary>Queries <c>AssocQueryStringW</c> for the default HTTP(S) browser executable path.</summary>
    public static string? GetDefaultBrowserExecutable() =>
        QueryAssociatedExecutable("https") ?? QueryAssociatedExecutable("http");

    /// <summary>Queries <c>AssocQueryStringW</c> for the default mail client executable path.</summary>
    public static string? GetDefaultMailExecutable() =>
        QueryAssociatedExecutable("mailto");

    /// <summary>Queries <c>AssocQueryStringW</c> (<c>ASSOCSTR_EXECUTABLE</c>) for a URI scheme or file association.</summary>
    public static string? QueryAssociatedExecutable(string association)
    {
        if (string.IsNullOrWhiteSpace(association))
        {
            return null;
        }

        uint size = 512;
        var sb = new StringBuilder((int)size);
        int hr = NativeMethods.AssocQueryStringW(AssocFNone, AssocStrExecutable, association, null, sb, ref size);
        if (hr == unchecked((int)0x8007007A) && size > 0 && size <= 4096)
        {
            sb.Capacity = (int)size;
            hr = NativeMethods.AssocQueryStringW(AssocFNone, AssocStrExecutable, association, null, sb, ref size);
        }

        return hr == 0 && sb.Length > 0 ? sb.ToString() : null;
    }

    private IReadOnlyList<AppTarget> DiscoverAppsOnSta(CancellationToken ct)
    {
        string? defaultBrowserExe = NormalizePath(GetDefaultBrowserExecutable());
        string? defaultMailExe = NormalizePath(GetDefaultMailExecutable());
        var byKey = new Dictionary<string, AppTarget>(StringComparer.OrdinalIgnoreCase);

        foreach (AppTarget entry in EnumerateShellAppsFolder(ct))
        {
            MergeApp(byKey, entry, defaultBrowserExe, defaultMailExe);
        }

        foreach (AppTarget entry in EnumerateStartMenuShortcuts(ct))
        {
            MergeApp(byKey, entry, defaultBrowserExe, defaultMailExe);
        }

        foreach (AppTarget entry in EnumerateAppPathsRegistry(ct))
        {
            MergeApp(byKey, entry, defaultBrowserExe, defaultMailExe);
        }

        return byKey.Values
            .OrderByDescending(static a => a.DefaultBrowser)
            .ThenByDescending(static a => a.DefaultMail)
            .ThenBy(static a => a.Name, StringComparer.OrdinalIgnoreCase)
            .ToArray();
    }

    private IEnumerable<AppTarget> EnumerateShellAppsFolder(CancellationToken ct)
    {
        var results = new List<AppTarget>();
        Guid iidItem = IidIShellItem;
        int hr = NativeMethods.SHCreateItemFromParsingName("shell:AppsFolder", nint.Zero, ref iidItem, out object folderObj);
        if (hr != 0 || folderObj is not IShellItem folderItem)
        {
            return results;
        }

        try
        {
            Guid bhid = BhidEnumItems;
            Guid iidEnum = IidIEnumShellItems;
            if (folderItem.BindToHandler(nint.Zero, ref bhid, ref iidEnum, out object enumObj) != 0
                || enumObj is not IEnumShellItems enumerator)
            {
                return results;
            }

            try
            {
                var batch = new IShellItem[1];
                while (!ct.IsCancellationRequested)
                {
                    int nextHr = enumerator.Next(1, batch, out uint fetched);
                    if (nextHr != 0 || fetched == 0 || batch[0] is null)
                    {
                        break;
                    }

                    IShellItem item = batch[0];
                    batch[0] = null!;
                    try
                    {
                        item.GetDisplayName(SigdnNormalDisplay, out string? name);
                        item.GetDisplayName(SigdnDesktopAbsoluteParsing, out string? parsingName);
                        if (string.IsNullOrWhiteSpace(name) || string.IsNullOrWhiteSpace(parsingName))
                        {
                            continue;
                        }

                        bool isPath = File.Exists(parsingName);
                        results.Add(new AppTarget(
                            Id: parsingName,
                            Name: name.Trim(),
                            ExecutablePath: isPath ? parsingName : string.Empty,
                            Aumid: isPath ? null : parsingName));
                    }
                    finally
                    {
                        Marshal.ReleaseComObject(item);
                    }
                }
            }
            finally
            {
                Marshal.ReleaseComObject(enumerator);
            }
        }
        catch (COMException ex)
        {
            _log.Write(LogLevel.Debug, nameof(WindowsAppCatalog), $"Shell:AppsFolder enumeration stopped (0x{ex.HResult:X8}).");
        }
        finally
        {
            Marshal.ReleaseComObject(folderItem);
        }

        return results;
    }

    private static IEnumerable<AppTarget> EnumerateStartMenuShortcuts(CancellationToken ct)
    {
        var results = new List<AppTarget>();
        string[] roots =
        [
            Environment.GetFolderPath(Environment.SpecialFolder.Programs),
            Environment.GetFolderPath(Environment.SpecialFolder.CommonPrograms),
        ];

        foreach (string root in roots)
        {
            if (string.IsNullOrWhiteSpace(root) || !Directory.Exists(root))
            {
                continue;
            }

            IEnumerable<string> links;
            try
            {
                links = Directory.EnumerateFiles(root, "*.lnk", SearchOption.AllDirectories);
            }
            catch (Exception ex) when (ex is UnauthorizedAccessException or IOException)
            {
                continue;
            }

            foreach (string lnk in links)
            {
                ct.ThrowIfCancellationRequested();
                string? targetPath = ResolveShortcutTarget(lnk);
                if (string.IsNullOrWhiteSpace(targetPath) || !targetPath.EndsWith(".exe", StringComparison.OrdinalIgnoreCase))
                {
                    continue;
                }

                string name = Path.GetFileNameWithoutExtension(lnk).Trim();
                if (name.Length == 0 || name.Contains("uninstall", StringComparison.OrdinalIgnoreCase))
                {
                    continue;
                }

                results.Add(new AppTarget(
                    Id: targetPath,
                    Name: name,
                    ExecutablePath: targetPath));
            }
        }

        return results;
    }

    private static string? ResolveShortcutTarget(string lnkPath)
    {
        Type? linkType = Type.GetTypeFromCLSID(ClsidShellLink);
        if (linkType is null)
        {
            return null;
        }

        object? instance = Activator.CreateInstance(linkType);
        if (instance is not IShellLinkW shellLink || instance is not IPersistFile persistFile)
        {
            if (instance is not null)
            {
                Marshal.ReleaseComObject(instance);
            }
            return null;
        }

        try
        {
            persistFile.Load(lnkPath, 0); // STGM_READ
            var pathBuf = new StringBuilder(1024);
            int hr = shellLink.GetPath(pathBuf, pathBuf.Capacity, nint.Zero, 0);
            string resolved = hr == 0 ? pathBuf.ToString().Trim() : string.Empty;
            return resolved.Length > 0 ? resolved : null;
        }
        catch (COMException)
        {
            return null;
        }
        finally
        {
            Marshal.ReleaseComObject(instance);
        }
    }

    private static IEnumerable<AppTarget> EnumerateAppPathsRegistry(CancellationToken ct)
    {
        var results = new List<AppTarget>();
        const string subPath = @"SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths";

        foreach (RegistryKey hive in new[] { Registry.CurrentUser, Registry.LocalMachine })
        {
            try
            {
                using RegistryKey? baseKey = hive.OpenSubKey(subPath, writable: false);
                if (baseKey is null)
                {
                    continue;
                }

                foreach (string keyName in baseKey.GetSubKeyNames())
                {
                    ct.ThrowIfCancellationRequested();
                    using RegistryKey? appKey = baseKey.OpenSubKey(keyName, writable: false);
                    string? rawExe = appKey?.GetValue(null) as string;
                    if (string.IsNullOrWhiteSpace(rawExe))
                    {
                        continue;
                    }

                    string exe = Environment.ExpandEnvironmentVariables(rawExe.Trim().Trim('"'));
                    if (!File.Exists(exe))
                    {
                        continue;
                    }

                    string name = Path.GetFileNameWithoutExtension(keyName);
                    results.Add(new AppTarget(
                        Id: exe,
                        Name: name,
                        ExecutablePath: exe));
                }
            }
            catch (Exception ex) when (ex is UnauthorizedAccessException or global::System.Security.SecurityException or IOException)
            {
                // Ignore inaccessible registry hives.
            }
        }

        return results;
    }

    private static void MergeApp(
        Dictionary<string, AppTarget> byKey,
        AppTarget candidate,
        string? defaultBrowserExe,
        string? defaultMailExe)
    {
        string? normExe = NormalizePath(candidate.ExecutablePath);
        string key = !string.IsNullOrEmpty(normExe) ? normExe : candidate.Aumid ?? candidate.Id;
        if (string.IsNullOrWhiteSpace(key))
        {
            return;
        }

        bool isBrowser = !string.IsNullOrEmpty(normExe) && !string.IsNullOrEmpty(defaultBrowserExe)
            && string.Equals(normExe, defaultBrowserExe, StringComparison.OrdinalIgnoreCase);
        bool isMail = !string.IsNullOrEmpty(normExe) && !string.IsNullOrEmpty(defaultMailExe)
            && string.Equals(normExe, defaultMailExe, StringComparison.OrdinalIgnoreCase);

        bool handlesWeb = isBrowser || LooksLikeBrowser(candidate.Name, candidate.ExecutablePath);
        bool handlesMail = isMail || LooksLikeMail(candidate.Name, candidate.ExecutablePath);

        if (byKey.TryGetValue(key, out AppTarget? existing))
        {
            byKey[key] = existing with
            {
                Aumid = existing.Aumid ?? candidate.Aumid,
                ExecutablePath = !string.IsNullOrEmpty(existing.ExecutablePath) ? existing.ExecutablePath : candidate.ExecutablePath,
                DefaultBrowser = existing.DefaultBrowser || isBrowser,
                DefaultMail = existing.DefaultMail || isMail,
                HandlesWeb = existing.HandlesWeb || handlesWeb,
                HandlesMail = existing.HandlesMail || handlesMail,
            };
        }
        else
        {
            byKey[key] = candidate with
            {
                DefaultBrowser = isBrowser,
                DefaultMail = isMail,
                HandlesWeb = handlesWeb,
                HandlesMail = handlesMail,
            };
        }
    }

    private static string? NormalizePath(string? path)
    {
        if (string.IsNullOrWhiteSpace(path))
        {
            return null;
        }
        try
        {
            return Path.GetFullPath(Environment.ExpandEnvironmentVariables(path.Trim().Trim('"')));
        }
        catch (Exception ex) when (ex is ArgumentException or NotSupportedException or PathTooLongException)
        {
            return path.Trim().Trim('"');
        }
    }

    private static bool LooksLikeBrowser(string name, string exePath)
    {
        string text = $"{name} {exePath}";
        return text.Contains("chrome", StringComparison.OrdinalIgnoreCase)
            || text.Contains("msedge", StringComparison.OrdinalIgnoreCase)
            || text.Contains("edge", StringComparison.OrdinalIgnoreCase)
            || text.Contains("firefox", StringComparison.OrdinalIgnoreCase)
            || text.Contains("brave", StringComparison.OrdinalIgnoreCase)
            || text.Contains("arc", StringComparison.OrdinalIgnoreCase);
    }

    private static bool LooksLikeMail(string name, string exePath)
    {
        string text = $"{name} {exePath}";
        return text.Contains("outlook", StringComparison.OrdinalIgnoreCase)
            || text.Contains("thunderbird", StringComparison.OrdinalIgnoreCase)
            || text.Contains("hxoutlook", StringComparison.OrdinalIgnoreCase)
            || text.Contains("mail", StringComparison.OrdinalIgnoreCase);
    }

    [ComImport]
    [Guid("43826D1E-E718-42EE-BC55-A1E261C37BFE")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IShellItem
    {
        [PreserveSig]
        int BindToHandler(nint pbc, ref Guid bhid, ref Guid riid, [MarshalAs(UnmanagedType.IUnknown)] out object ppv);

        [PreserveSig]
        int GetParent(out IShellItem ppsi);

        [PreserveSig]
        int GetDisplayName(uint sigdnName, [MarshalAs(UnmanagedType.LPWStr)] out string? ppszName);

        [PreserveSig]
        int GetAttributes(uint sfgaoMask, out uint psfgaoAttribs);

        [PreserveSig]
        int Compare(IShellItem psi, uint hint, out int piOrder);
    }

    [ComImport]
    [Guid("70629033-E363-4A28-A567-0DB78006E6D7")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IEnumShellItems
    {
        [PreserveSig]
        int Next(uint celt, [MarshalAs(UnmanagedType.LPArray, SizeParamIndex = 0)] IShellItem[] rgelt, out uint pceltFetched);

        [PreserveSig]
        int Skip(uint celt);

        [PreserveSig]
        int Reset();

        [PreserveSig]
        int Clone(out IEnumShellItems ppenum);
    }

    [ComImport]
    [Guid("000214F9-0000-0000-C000-000000000046")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IShellLinkW
    {
        [PreserveSig]
        int GetPath([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder pszFile, int cch, nint pfd, uint fFlags);
    }

    private static class NativeMethods
    {
        [DllImport("shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern int SHCreateItemFromParsingName(
            string pszPath,
            nint pbc,
            ref Guid riid,
            [MarshalAs(UnmanagedType.IUnknown)] out object ppv);

        [DllImport("shlwapi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern int AssocQueryStringW(
            uint flags,
            uint str,
            string pszAssoc,
            string? pszExtra,
            [Out] StringBuilder? pszOut,
            ref uint pcchOut);

        [DllImport("ole32.dll", ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern int CoInitializeEx(nint pvReserved, uint dwCoInit);

        [DllImport("ole32.dll", ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern void CoUninitialize();
    }
}
