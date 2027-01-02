using System.Runtime.Versioning;
using AirCue.App.Services;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using AirCue.Core.Protocols;
using AirCue.Core.Storage;
using AirCue.Platform.Windows.Accessibility;
using AirCue.Platform.Windows.Audio;
using AirCue.Platform.Windows.Capture;
using AirCue.Platform.Windows.Input;
using AirCue.Platform.Windows.OsSystem;
using Microsoft.UI.Xaml;

namespace AirCue.App;

/// <summary>
/// WinUI 3 application entry point and composition bootstrapper for AirCue for Windows.
/// </summary>
public partial class App : Application
{
    private readonly List<IDisposable> _disposables = [];
    private AirCueAppHost? _host;
    private MainTrayController? _trayController;
    private bool _shutdownCompleted;

    /// <summary>Shared application composition root instance.</summary>
    public static AirCueAppHost? SharedHost => (Current as App)?._host;

    /// <summary>Initializes the application resources and exception redaction handler.</summary>
    public App()
    {
        InitializeComponent();
        UnhandledException += OnUnhandledException;
        AppDomain.CurrentDomain.ProcessExit += (_, _) => ShutdownServices();
    }

    /// <inheritdoc />
    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        if (OperatingSystem.IsWindowsVersionAtLeast(10, 0, 19041))
        {
            _host = CreateWindowsHost();
        }
        else
        {
            _host = new AirCueAppHost();
        }

        // Fail-closed Rust ABI startup self-test (never bypasses security gates if DLL missing).
        var selfTest = _host.RunCoreStartupSelfTest();
        if (!selfTest.Passed)
        {
            _host.Services.LogSink?.Write(
                LogLevel.Critical,
                "App",
                $"Core ABI self-test failed: {TextRedaction.Redact(selfTest.FailureReason)}");
        }

        _trayController = new MainTrayController(_host);
        _trayController.Initialize();
        var dispatcher = Microsoft.UI.Dispatching.DispatcherQueue.GetForCurrentThread();
        var model = Track(new ModelClient(clock: _host.Services.Clock));
        Track(new PromptSession(_host, model, action => dispatcher.TryEnqueue(() => action()),
            _trayController.RequestApprovalAsync));

        if (_host.RequiresOnboarding)
        {
            _trayController.ShowOnboardingWindow();
        }
        else
        {
            _trayController.ShowVoiceCapsule();
        }
    }

    /// <summary>Disposes tray UI and registered Windows platform services cleanly on exit.</summary>
    public void ShutdownServices()
    {
        if (_shutdownCompleted)
        {
            return;
        }
        _shutdownCompleted = true;

        _trayController?.Dispose();
        _trayController = null;

        for (int i = _disposables.Count - 1; i >= 0; i--)
        {
            try
            {
                _disposables[i].Dispose();
            }
            catch (Exception ex) when (ex is not OutOfMemoryException)
            {
                // Best-effort teardown during application exit.
            }
        }
        _disposables.Clear();
    }

    [SupportedOSPlatform("windows10.0.19041.0")]
    private AirCueAppHost CreateWindowsHost()
    {
        try
        {
            var clock = SystemNanoClock.Shared;
            var vault = Track(new DpapiVault());
            var logger = Track(new JsonlLogger(vault, clock: clock));
            var runStore = Track(new RunStore(vault, clock: clock));
            var persistenceAdapter = new RunStorePersistenceAdapter(runStore);

            var policy = new WindowsPlatformPolicy();
            var typingGate = new PhysicalTypingGate(clock: clock);
            var inputInjector = Track(new SendInputInjector(typingGate: typingGate, clock: clock, log: logger));
            var screenCapture = Track(new WgcScreenCapture(clock: clock, log: logger));
            var accessibilityTree = Track(new UiaAccessibilityService(log: logger));
            var ocrEngine = Track(new RapidOcrEngine(log: logger));
            var imageCodecAndOcr = new WicImageCodecAndOcr(ocrEngine, log: logger);
            var appCatalog = new WindowsAppCatalog(log: logger);
            var appWorkspace = new WindowsAppWorkspace(appCatalog, log: logger);
            var shellExecutor = Track(new JobObjectShellExecutor(log: logger));
            var audioCapture = Track(new WasapiAudioCapture(
                typingGate: typingGate,
                isSecureOrLocked: () => vault.QuerySecureDesktopStatus().IsSecure,
                clock: clock,
                log: logger));
            var webRtcPeer = new NullWebRTCPeer();

            var bundle = new PlatformServicesBundle(
                ScreenCapture: screenCapture,
                AccessibilityTree: accessibilityTree,
                InputInjector: inputInjector,
                AppWorkspace: appWorkspace,
                ShellExecutor: shellExecutor,
                SecretVaultAndPaths: vault,
                AudioCaptureAndGuard: audioCapture,
                WebRtcPeer: webRtcPeer,
                ImageCodecAndOcr: imageCodecAndOcr,
                PlatformPolicy: policy,
                LogSink: logger,
                Clock: clock);

            var host = new AirCueAppHost(bundle)
            {
                MemoryPersistence = persistenceAdapter,
                DualBrainPersistence = persistenceAdapter,
                LoadNotesAsync = ct => Task.Run(() => runStore.ListNotes(limit: 300), ct),
                SaveNoteAsync = (note, ct) => Task.Run(
                    () => runStore.UpsertNote(note with { Contents = SecretRedactor.Redact(note.Contents) }),
                    ct),
                DeleteNoteAsync = (id, ct) => Task.Run(() => runStore.DeleteNote(id), ct),
            };
            if (host.SettingsStore is { } settingsStore) Track(settingsStore);
            return host;
        }
        catch
        {
            for (int i = _disposables.Count - 1; i >= 0; i--)
            {
                try
                {
                    _disposables[i].Dispose();
                }
                catch (Exception ex) when (ex is not OutOfMemoryException)
                {
                }
            }
            _disposables.Clear();
            throw;
        }
    }

    private T Track<T>(T disposable) where T : IDisposable
    {
        _disposables.Add(disposable);
        return disposable;
    }

    private void OnUnhandledException(object sender, Microsoft.UI.Xaml.UnhandledExceptionEventArgs e)
    {
        string safeMessage = TextRedaction.Redact(e.Exception?.ToString() ?? e.Message);
        _host?.Services.LogSink?.Write(LogLevel.Critical, "UnhandledException", safeMessage);
        // Let fatal exceptions tear down safely instead of leaving partial automation state active.
        e.Handled = false;
    }
}
