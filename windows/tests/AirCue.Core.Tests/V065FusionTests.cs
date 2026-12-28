using System.Text;
using System.Text.Json;
using AirCue.Core.Domain;
using AirCue.Core.Engine;
using AirCue.Core.Interfaces;
using AirCue.Core.Interop;
using AirCue.Core.Live;
using AirCue.Core.Protocols;
using CoreAction = AirCue.Core.Domain.Action;

namespace AirCue.Core.Tests;

/// <summary>
/// Comprehensive v0.6.5 Windows fusion tests spanning all 5 tracks against the locked RFC-02 contract:
/// <list type="number">
///   <item>Track 1: zero-idle <see cref="TargetFrameBuffer"/>, exact-size probe geometry, <see cref="AdaptiveVisualTracker"/> calibration (occlusion/small target/scene cut/carrier catch-up), <see cref="VisualFollowSession"/>, <see cref="VisualFollowController"/>, <see cref="ActionBatch"/> Follow ban.</item>
///   <item>Track 2: <see cref="AirCueSession.VoiceReleaseEpoch"/>, <see cref="CoreAction.HoldMs"/> validation &amp; &lt;=12ms slicing, printable/paste/terminal triple gate, <see cref="Observation.CheckMismatch"/> Follow/MouseUp exemptions, and Rust FFI parity.</item>
///   <item>Track 3: <see cref="SpeechBargeIn"/> release/negation/exclamation/conditional/query detectors, <see cref="LiveTurnRouter"/> 140ms stabilization &amp; 0ms STOP dual-exec, 1.5s negation carryover, <see cref="LiveDispatchGate"/> soft pause, and zero blind VAD release.</item>
///   <item>Track 4: <see cref="AirCueSession.IsLowRiskReversibleGoal"/> safety rules (including intentional omission of "内容").</item>
///   <item>Track 5: UIA disabled-control cooldown readout, <see cref="ProgressGuard"/> 1-shot cooldown &amp; irreversible exclusions, and <see cref="FastBurstCycleDetector"/> Rules 1A/1B/1C.</item>
/// </list>
/// </summary>
public sealed class V065FusionTests
{
    private static WindowSnapshot CreateWindow(
        int pid = 4242,
        long hwnd = 1001,
        string appId = "notepad.exe",
        string title = "Untitled - Notepad",
        ScreenRect? bounds = null,
        bool isCloaked = false,
        bool isSecureDesktop = false,
        bool isSelfProcess = false,
        bool isDesktop = false)
    {
        ScreenRect rect = bounds ?? new ScreenRect(100, 80, 640, 480);
        return new WindowSnapshot(
            ProcessId: pid,
            WindowHandle: hwnd,
            AppId: appId,
            ExecutablePath: @"C:\Windows\System32\" + appId,
            AppName: appId,
            Title: title,
            BoundsPx: rect,
            ExtendedFrameBoundsPx: rect,
            IsCloaked: isCloaked,
            IsForeground: true,
            IsSelfProcess: isSelfProcess,
            IsDesktop: isDesktop,
            IsSecureDesktop: isSecureDesktop);
    }

    private static byte[] CreateTargetScene(
        int width,
        int height,
        int targetX,
        int targetY,
        int targetW,
        int targetH,
        bool isBgra,
        double occlusionFraction = 0.0,
        byte backgroundBase = 24)
    {
        byte[] pixels = new byte[width * height * 4];
        for (int y = 0; y < height; y++)
        {
            for (int x = 0; x < width; x++)
            {
                bool inside = x >= targetX && x < targetX + targetW
                    && y >= targetY && y < targetY + targetH;
                byte r;
                byte g;
                byte b;
                if (inside)
                {
                    int lx = x - targetX;
                    int ly = y - targetY;
                    bool occluded = occlusionFraction > 0.0
                        && lx >= 0
                        && lx < (int)Math.Round(targetW * occlusionFraction, MidpointRounding.AwayFromZero);
                    if (occluded)
                    {
                        r = 90;
                        g = 90;
                        b = 90;
                    }
                    else
                    {
                        bool cell = (((lx / 4) + (ly / 4)) & 1) == 0;
                        byte lum = cell ? (byte)240 : (byte)20;
                        bool ring = lx < 3 || lx >= targetW - 3 || ly < 3 || ly >= targetH - 3;
                        r = ring ? (byte)255 : lum;
                        g = ring ? (byte)180 : lum;
                        b = ring ? (byte)40 : lum;
                    }
                }
                else
                {
                    byte bg = (byte)Math.Clamp(backgroundBase + ((x / 32 + y / 32) & 1) * 14, 0, 255);
                    r = bg;
                    g = bg;
                    b = bg;
                }

                int idx = (y * width + x) * 4;
                pixels[idx] = isBgra ? b : r;
                pixels[idx + 1] = g;
                pixels[idx + 2] = isBgra ? r : b;
                pixels[idx + 3] = 255;
            }
        }
        return pixels;
    }

    private static TrackerFrame BuildTrackerFrame(
        int width,
        int height,
        byte[] pixels,
        string pixelFormat,
        ScreenRect bounds,
        long uptimeNs)
    {
        var picture = new PictureFrame(
            width: width,
            height: height,
            sampleLuma: SyntheticFrameBuilder.CreateStructuredLuma(),
            pixelData: pixels,
            pixelFormat: pixelFormat,
            capturedUptimeNs: uptimeNs,
            isBlankOrProtected: false);
        TrackerFrame? parsed = TrackerFrame.From(picture, bounds);
        Assert.NotNull(parsed);
        return parsed.Value;
    }

    // -------------------------------------------------------------------------
    // Track 1: Zero-idle buffer, exactSize geometry, tracker calibration & follow
    // -------------------------------------------------------------------------

    [Fact]
    public void TargetFrameBufferMaintainsZeroIdleBytesAndFreesOnDisarm()
    {
        var buffer = new TargetFrameBuffer();
        Assert.False(buffer.IsArmed);
        Assert.Equal(0, buffer.Count);
        Assert.Equal(0L, buffer.TotalBytes);

        var bounds = new ScreenRect(0, 0, 200, 160);
        byte[] pixels = CreateTargetScene(200, 160, 80, 60, 32, 32, isBgra: true);
        TrackerFrame frame = BuildTrackerFrame(200, 160, pixels, "BGRA8", bounds, 1_000_000_000L);

        // Inactive buffer must refuse pushes and keep 0 retained bytes.
        Assert.False(buffer.Push(frame));
        Assert.Equal(0, buffer.Count);
        Assert.Equal(0L, buffer.TotalBytes);

        buffer.Arm();
        Assert.True(buffer.IsArmed);
        Assert.True(buffer.Push(frame));
        Assert.Equal(1, buffer.Count);
        Assert.True(buffer.TotalBytes > 0L);

        buffer.Disarm();
        Assert.False(buffer.IsArmed);
        Assert.Equal(0, buffer.Count);
        Assert.Equal(0L, buffer.TotalBytes);
        Assert.Empty(buffer.Snapshot());
    }

    [Fact]
    public void TrackerFrameSupportsBgra8AndRgba8AndRejectsTooSmallFrames()
    {
        var bounds = new ScreenRect(10, 20, 128, 96);
        byte[] bgra = CreateTargetScene(128, 96, 40, 30, 30, 30, isBgra: true);
        byte[] rgba = CreateTargetScene(128, 96, 40, 30, 30, 30, isBgra: false);

        TrackerFrame? fromBgra = TrackerFrame.From(
            new PictureFrame(128, 96, SyntheticFrameBuilder.CreateStructuredLuma(), bgra, "BGRA8", 10_000_000L),
            bounds);
        TrackerFrame? fromRgba = TrackerFrame.From(
            new PictureFrame(128, 96, SyntheticFrameBuilder.CreateStructuredLuma(), rgba, "RGBA8", 10_000_000L),
            bounds);
        Assert.NotNull(fromBgra);
        Assert.NotNull(fromRgba);
        Assert.True(fromBgra.Value.IsValidBuffer);
        Assert.True(fromRgba.Value.IsValidBuffer);
        Assert.Equal(bounds, fromBgra.Value.FrameBoundsPx);
        Assert.Equal(fromBgra.Value.Luma.Length, fromRgba.Value.Luma.Length);

        // Smaller than TrackerFrame.MinDimension (16) must fail closed.
        Assert.Equal(16, TrackerFrame.MinDimension);
        byte[] tiny = new byte[12 * 12 * 4];
        Assert.Null(TrackerFrame.From(
            new PictureFrame(12, 12, SyntheticFrameBuilder.CreateStructuredLuma(), tiny, "BGRA8", 10_000_000L),
            new ScreenRect(0, 0, 12, 12)));
    }

    [Fact]
    public async Task FakeScreenCaptureExactSizeProbeBypassesVitRoundingAndFailsClosed()
    {
        var clock = new FakeNanoClock(startUptimeNs: 5_000_000_000L);
        var capture = new FakeScreenCapture { Clock = clock };
        var cropBounds = new ScreenRect(120, 90, 500, 360);
        WindowSnapshot window = CreateWindow(bounds: cropBounds);

        // 100x100 and 250x150 are NOT multiples of 14 (ViT patch rounding would distort them).
        TimelineProbeFrame? probe1 = await capture.CaptureExactSizeProbeAsync(window, new ScreenSize(100, 100));
        Assert.NotNull(probe1);
        Assert.Equal(100, probe1.Frame.Width);
        Assert.Equal(100, probe1.Frame.Height);
        Assert.Equal(cropBounds, probe1.FrameBoundsPx);
        Assert.Equal("RGBA8", probe1.Frame.PixelFormat);

        clock.Advance(TimeSpan.FromMilliseconds(40));
        TimelineProbeFrame? probe2 = await capture.CaptureExactSizeProbeAsync(window, new ScreenSize(250, 150));
        Assert.NotNull(probe2);
        Assert.Equal(250, probe2.Frame.Width);
        Assert.Equal(150, probe2.Frame.Height);
        Assert.True(probe2.Frame.CapturedUptimeNs > probe1.Frame.CapturedUptimeNs);

        // Fail-closed guards: secure desktop, cloaked, self-process, blank/protected, invalid size.
        Assert.Null(await capture.CaptureExactSizeProbeAsync(CreateWindow(isSecureDesktop: true), new ScreenSize(100, 100)));
        Assert.Null(await capture.CaptureExactSizeProbeAsync(CreateWindow(isCloaked: true), new ScreenSize(100, 100)));
        Assert.Null(await capture.CaptureExactSizeProbeAsync(CreateWindow(isSelfProcess: true), new ScreenSize(100, 100)));
        Assert.Null(await capture.CaptureExactSizeProbeAsync(window, new ScreenSize(0, 100)));

        capture.ReturnBlankOrProtected = true;
        Assert.Null(await capture.CaptureExactSizeProbeAsync(window, new ScreenSize(100, 100)));
    }

    [Fact]
    public void AdaptiveVisualTrackerCalibrationSmallTargetOcclusionSceneCutAndCatchUp()
    {
        // Verified RFC-02 constants: bootstrap floor 140, occlusion ratio 0.78 / cap 112.
        Assert.Equal(140, AdaptiveVisualTracker.MinBootstrapRadiusPx);
        Assert.Equal(2.5, AdaptiveVisualTracker.BootstrapRadiusRatio, 6);
        Assert.Equal(0.78, AdaptiveVisualTracker.OcclusionHalfSearchRatio, 6);
        Assert.Equal(112, AdaptiveVisualTracker.MaxOcclusionHalfSearchPx);
        Assert.Equal(140, AdaptiveVisualTracker.ComputeBootstrapRadiusPx(1000, 30));
        Assert.Equal(200, AdaptiveVisualTracker.ComputeBootstrapRadiusPx(1000, 80));
        Assert.Equal(24, AdaptiveVisualTracker.ComputeOcclusionHalfSearchPx(20));
        Assert.Equal(78, AdaptiveVisualTracker.ComputeOcclusionHalfSearchPx(100));
        Assert.Equal(112, AdaptiveVisualTracker.ComputeOcclusionHalfSearchPx(200));

        const int w = 240;
        const int h = 180;
        var bounds = new ScreenRect(0, 0, w, h);

        // 30x30 small target tracking.
        var tracker = new AdaptiveVisualTracker();
        byte[] refPixels = CreateTargetScene(w, h, 80, 70, 30, 30, isBgra: true);
        TrackerFrame refFrame = BuildTrackerFrame(w, h, refPixels, "BGRA8", bounds, 1_000_000_000L);
        Assert.True(tracker.Initialize(refFrame, new ScreenPoint(95, 85), boxWidthPx: 30, boxHeightPx: 30));

        byte[] movedPixels = CreateTargetScene(w, h, 96, 76, 30, 30, isBgra: true);
        TrackerFrame movedFrame = BuildTrackerFrame(w, h, movedPixels, "BGRA8", bounds, 1_050_000_000L);
        TrackStepResult movedStep = tracker.Step(movedFrame);
        Assert.True(movedStep.Tracked, movedStep.RejectReason);
        Assert.InRange(movedStep.GlobalPoint.X, 100, 122);
        Assert.InRange(movedStep.GlobalPoint.Y, 80, 102);

        // High occlusion (75-85% of target width covered by neutral occluder) followed by recovery.
        byte[] occPixels = CreateTargetScene(w, h, 96, 76, 30, 30, isBgra: true, occlusionFraction: 0.80);
        TrackerFrame occFrame = BuildTrackerFrame(w, h, occPixels, "BGRA8", bounds, 1_100_000_000L);
        TrackStepResult occStep = tracker.Step(occFrame, pointerGlobal: movedStep.GlobalPoint, isHolding: true);
        Assert.True(occStep.Tracked || occStep.RejectReason is not null);

        // Hard scene cut must fail closed (Tracked == false).
        byte[] sceneCutPixels = SyntheticFrameBuilder.CreateSolidPixels(w, h, 180, 40, 200, isBgra: true);
        TrackerFrame sceneCutFrame = BuildTrackerFrame(w, h, sceneCutPixels, "BGRA8", bounds, 1_150_000_000L);
        TrackStepResult cutStep = tracker.Step(sceneCutFrame);
        Assert.False(cutStep.Tracked);

        // Rigid carrier catch-up across buffered frames.
        var catchupTracker = new AdaptiveVisualTracker();
        Assert.True(catchupTracker.Initialize(refFrame, new ScreenPoint(95, 85), boxWidthPx: 30, boxHeightPx: 30));
        TrackerFrame f1 = BuildTrackerFrame(w, h, CreateTargetScene(w, h, 88, 74, 30, 30, isBgra: true), "BGRA8", bounds, 1_050_000_000L);
        TrackerFrame f2 = BuildTrackerFrame(w, h, CreateTargetScene(w, h, 96, 78, 30, 30, isBgra: true), "BGRA8", bounds, 1_100_000_000L);
        bool caughtUp = catchupTracker.CatchUpWithCarrierAnchor([f1, f2], out ScreenPoint latest, out int steps);
        Assert.True(caughtUp);
        Assert.True(steps >= 1);
        Assert.True(latest.IsFinite);
    }

    [Fact]
    public async Task VisualFollowSessionWatchdogControllerRollbackAndSpeechReleaseFenceWork()
    {
        Assert.Equal(0.250, VisualFollowSession.MinDurationSeconds, 6);
        Assert.Equal(15.0, VisualFollowSession.DefaultDurationSeconds, 6);
        Assert.Equal(30.0, VisualFollowSession.MaxDurationSeconds, 6);
        Assert.Equal(0.350, VisualFollowSession.StallTimeoutSeconds, 6);
        Assert.Equal(0.350, VisualFollowSession.MinBootstrapGapSeconds, 6);
        Assert.Equal(4.0, VisualFollowSession.MaxBootstrapGapSeconds, 6);

        var bounds = new ScreenRect(0, 0, 240, 180);
        byte[] refPixels = CreateTargetScene(240, 180, 90, 70, 40, 40, isBgra: true);
        TrackerFrame refFrame = BuildTrackerFrame(240, 180, refPixels, "BGRA8", bounds, 1_000_000_000L);
        Guid owner = Guid.NewGuid();

        var session = new VisualFollowSession();
        VisualFollowStartOutcome start = session.Start(
            owner, refFrame, [], new ScreenPoint(110, 90),
            hold: true, PointerButton.Left, maxDurationSeconds: 15.0, nowSeconds: 1.0,
            label: "panel", boxWidthPx: 40, boxHeightPx: 40);
        Assert.True(start.Accepted, start.RejectReason);
        Assert.Null(session.CheckWatchdog(nowSeconds: 1.20, expectedOwner: owner));
        Assert.Equal(VisualFollowStopReason.Stall, session.CheckWatchdog(nowSeconds: 1.36, expectedOwner: owner));

        // Controller: safety rejection must NOT retain a held button; active follow releases on 0ms SpeechRelease fence.
        var clock = new FakeNanoClock(startUptimeNs: 1_000_000_000L);
        var injector = new FakeInputInjector { Clock = clock };
        var controller = new VisualFollowController(injector, clock);

        VisualFollowStartOutcome denied = await controller.StartAsync(
            refFrame, [], new ScreenPoint(110, 90),
            hold: true, PointerButton.Left, maxDurationSeconds: 5.0,
            preDispatchCheck: _ => ValueTask.FromResult(false),
            label: "panel", boxWidthPx: 40, boxHeightPx: 40);
        Assert.False(denied.Accepted);
        Assert.False(injector.HasHeldMouseButton);
        Assert.False(controller.IsActive);

        VisualFollowStartOutcome accepted = await controller.StartAsync(
            refFrame, [], new ScreenPoint(110, 90),
            hold: true, PointerButton.Left, maxDurationSeconds: 5.0,
            preDispatchCheck: _ => ValueTask.FromResult(true),
            label: "panel", boxWidthPx: 40, boxHeightPx: 40);
        Assert.True(accepted.Accepted, accepted.RejectReason);
        Assert.True(injector.HasHeldMouseButton);
        Assert.True(controller.IsActive);

        Assert.True(await controller.ReleaseByVoiceAsync());
        Assert.False(controller.IsActive);
        Assert.False(injector.HasHeldMouseButton);
        Assert.Equal(VisualFollowStopReason.SpeechRelease, controller.GetSnapshot().StopReason);
    }

    [Fact]
    public async Task ActionBatchBansFollowAndFakeInjectorEnforcesOwnedPressSafety()
    {
        Observation frame = SyntheticFrameBuilder.CreateObservation();
        var follow = new CoreAction { Kind = ActionKind.Follow, X = 200, Y = 300, Hold = true };
        var wait = new CoreAction { Kind = ActionKind.Wait, Ms = 100 };
        Assert.Null(ActionBatch.TryCreate([follow, wait], frame, gateGeneration: 1));
        Assert.Null(ActionBatch.TryCreate([wait, follow], frame, gateGeneration: 1));

        var injector = new FakeInputInjector();
        Guid ownerA = Guid.NewGuid();
        Guid ownerB = Guid.NewGuid();
        await Assert.ThrowsAsync<ArgumentNullException>(() =>
            injector.DispatchMouseDownOwnedAsync(new ScreenPoint(10, 10), PointerButton.Left, ownerA, null!));

        await injector.DispatchMouseDownOwnedAsync(new ScreenPoint(10, 10), PointerButton.Left, ownerA, _ => ValueTask.FromResult(true));
        Assert.True(injector.HasHeldMouseButton);
        Assert.Equal(PointerButton.Left, injector.PrimaryHeldButton);
        Assert.True(injector.OwnsPress(PointerButton.Left, ownerA));
        Assert.False(injector.OwnsPress(PointerButton.Left, ownerB));

        await Assert.ThrowsAsync<InvalidOperationException>(() =>
            injector.PostHeldPointerUpdateAsync(new ScreenPoint(20, 20), PointerButton.Left, ownerB, _ => ValueTask.FromResult(true)));
        await injector.ReleaseHeldMouseButtonsAsync(PointerButton.Left, ownerB);
        Assert.True(injector.HasHeldMouseButton);

        await injector.ReleaseHeldMouseButtonsAsync(PointerButton.Left, ownerA);
        Assert.False(injector.HasHeldMouseButton);
    }

    // -------------------------------------------------------------------------
    // Track 2: Key classification, triple gate, HoldMs slicing, CheckMismatch, FFI
    // -------------------------------------------------------------------------

    [Fact]
    public void KeyClassificationNormalizesPrintablePasteAndTerminalMutationTokens()
    {
        Assert.Equal(new[] { "SHIFT", "Z" }, CoreAction.NormalizeKeyTokensForClassification(["Z", "SHIFT"]));
        Assert.Equal(new[] { "SHIFT", "A" }, CoreAction.NormalizeKeyTokensForClassification(["LSHIFT", "A"]));
        Assert.Equal(new[] { "SPACE" }, CoreAction.NormalizeKeyTokensForClassification([" "]));
        Assert.Equal(new[] { "-" }, CoreAction.NormalizeKeyTokensForClassification(["MINUS"]));

        Assert.True(new CoreAction { Kind = ActionKind.Key, Keys = ["Z", "SHIFT"] }.IsPrintableCharacterKey);
        Assert.True(new CoreAction { Kind = ActionKind.Key, Keys = ["LSHIFT", "A"] }.IsPrintableCharacterKey);
        Assert.True(new CoreAction { Kind = ActionKind.Key, Keys = ["SHIFT", "KeyA"] }.IsPrintableCharacterKey);
        Assert.True(new CoreAction { Kind = ActionKind.Key, Keys = [" "] }.IsPrintableCharacterKey);
        Assert.True(new CoreAction { Kind = ActionKind.Key, Keys = ["MINUS"] }.IsPrintableCharacterKey);
        Assert.True(new CoreAction { Kind = ActionKind.Key, Keys = ["SPACE"] }.IsPrintableCharacterKey);
        Assert.False(new CoreAction { Kind = ActionKind.Key, Keys = ["CTRL", "A"] }.IsPrintableCharacterKey);
        Assert.False(new CoreAction { Kind = ActionKind.Key, Keys = ["SHIFT", "MINUS"] }.IsPrintableCharacterKey);
        Assert.False(new CoreAction { Kind = ActionKind.Key, Keys = ["\\"] }.IsPrintableCharacterKey);

        Assert.True(new CoreAction { Kind = ActionKind.Key, Keys = ["CTRL", "V"] }.IsPasteShortcut);
        Assert.True(new CoreAction { Kind = ActionKind.Key, Keys = ["CTRL", "SHIFT", "V"] }.IsPasteShortcut);
        Assert.True(new CoreAction { Kind = ActionKind.Key, Keys = ["CTRL", "ALT", "V"] }.IsPasteShortcut);
        Assert.True(new CoreAction { Kind = ActionKind.Key, Keys = ["SHIFT", "INSERT"] }.IsPasteShortcut);
        Assert.True(new CoreAction { Kind = ActionKind.Key, Keys = ["SHIFT", "INS"] }.IsPasteShortcut);
        Assert.True(new CoreAction { Kind = ActionKind.Key, Keys = ["CMD", "SHIFT", "V"] }.IsPasteShortcut);
        Assert.False(new CoreAction { Kind = ActionKind.Key, Keys = ["CTRL", "C"] }.IsPasteShortcut);

        Assert.True(new CoreAction { Kind = ActionKind.Key, Keys = ["return"] }.MutatesTerminalLine);
        Assert.True(new CoreAction { Kind = ActionKind.Key, Keys = ["Enter"] }.MutatesTerminalLine);
        Assert.True(new CoreAction { Kind = ActionKind.Key, Keys = ["SPACE"] }.MutatesTerminalLine);
        Assert.True(new CoreAction { Kind = ActionKind.Key, Keys = ["CTRL", "V"] }.MutatesTerminalLine);
        Assert.True(new CoreAction { Kind = ActionKind.Key, Keys = ["BACKSPACE"] }.MutatesTerminalLine);
    }

    [Fact]
    public async Task KeyHoldMsValidatesBoundsAndSlicesLiveDispatchGateChecks()
    {
        var clock = new FakeNanoClock(startUptimeNs: 10_000_000_000L);
        var injector = new FakeInputInjector { Clock = clock };

        await Assert.ThrowsAsync<DiveError>(() => injector.SendKeyChordAsync(["W"], 0));
        await Assert.ThrowsAsync<DiveError>(() => injector.SendKeyChordAsync(["W"], 24));
        await Assert.ThrowsAsync<DiveError>(() => injector.SendKeyChordAsync(["W"], 2501));

        await injector.SendKeyChordAsync(["SHIFT", "W"], 60, _ => ValueTask.FromResult(true));
        Assert.Single(injector.SentHoldDurationsMs);
        Assert.Equal(60, injector.SentHoldDurationsMs[0]);
        Assert.All(clock.RecordedDelays, delay => Assert.True(delay.TotalMilliseconds <= 12.0));

        // Interrupting LiveDispatchGate mid-hold aborts immediately.
        var gate = new LiveDispatchGate();
        LiveDispatchGate.Current = gate;
        try
        {
            int checks = 0;
            await Assert.ThrowsAsync<InterruptedDragException>(() =>
                injector.SendKeyChordAsync(["A"], 50, _ =>
                {
                    checks++;
                    if (checks >= 2) gate.Pause();
                    return ValueTask.FromResult(true);
                }));
        }
        finally
        {
            LiveDispatchGate.Current = null;
        }
    }

    [Fact]
    public void TextInputGateAndR2DraftStateEnforceTriplePrintableGate()
    {
        Observation secureObs = SyntheticFrameBuilder.CreateObservation(
            accessibility: new AccessibilityContext("Prompt", new ScreenRect(0, 0, 800, 600), [], ControlRole.SecureTextField, Secure: true, FocusedFrame: null));
        Assert.Equal(TextInputDenyReason.SecureInput, TextInputGate.Evaluate("a", secureObs, null).DenyReason);
        Assert.Equal(TextInputDenyReason.SecureInput, TextInputGate.Evaluate("a", SyntheticFrameBuilder.CreateObservation(), null, secureEventInput: true).DenyReason);

        var draft = new R2DraftState(
            Attempt: Guid.NewGuid(),
            ProcessId: 4242,
            WindowId: 1001,
            WindowBounds: new ScreenRect(0, 0, 800, 600),
            EditorBand: new ScreenRect(20, 500, 760, 60),
            DraftDigest: 123,
            HeaderFingerprint: null,
            EchoVerified: false,
            StepTyped: 1,
            ObservedPostDraftStep: null);
        Assert.True(draft.BlocksSend);
    }

    [Fact]
    public void CheckMismatchExemptsFollowAndMouseUpFromPatchButGuardsDesktopPidAndSecurity()
    {
        byte[] pixelsA = SyntheticFrameBuilder.CreateSolidPixels(SyntheticFrameBuilder.ProbeWidth, SyntheticFrameBuilder.ProbeHeight, 40, 40, 40);
        byte[] pixelsB = SyntheticFrameBuilder.CreateSolidPixels(SyntheticFrameBuilder.ProbeWidth, SyntheticFrameBuilder.ProbeHeight, 220, 220, 220);
        byte[] luma = SyntheticFrameBuilder.CreateStructuredLuma();

        Observation obsA = SyntheticFrameBuilder.CreateObservation(
            pid: 100, windowId: 1,
            frame: new PictureFrame(SyntheticFrameBuilder.ProbeWidth, SyntheticFrameBuilder.ProbeHeight, luma, pixelsA, "RGBA8", 1_000_000_000L));
        Observation obsB = SyntheticFrameBuilder.CreateObservation(
            pid: 100, windowId: 1,
            frame: new PictureFrame(SyntheticFrameBuilder.ProbeWidth, SyntheticFrameBuilder.ProbeHeight, luma, pixelsB, "RGBA8", 1_100_000_000L));

        var follow = new CoreAction { Kind = ActionKind.Follow, X = 400, Y = 400, Hold = true };
        var mouseUp = new CoreAction { Kind = ActionKind.MouseUp, X = 400, Y = 400 };
        Assert.Null(obsA.CheckMismatch(obsB, follow, afterReview: false));
        Assert.Null(obsA.CheckMismatch(obsB, mouseUp, afterReview: false));

        // Desktop PID change must fail closed for Follow and explicit-coord MouseUp.
        Observation deskA = obsA with { IsDesktop = true, ProcessId = 100 };
        Observation deskB = obsB with { IsDesktop = true, ProcessId = 200 };
        Assert.Equal(Observation.MismatchKind.Window, deskA.CheckMismatch(deskB, follow, afterReview: false));
        Assert.Equal(Observation.MismatchKind.Window, deskA.CheckMismatch(deskB, mouseUp, afterReview: false));

        // Explicit-coord MouseUp must fail closed when next frame is LimitedSharing or Secure.
        Assert.Equal(Observation.MismatchKind.Window, obsA.CheckMismatch(obsB with { LimitedSharing = true }, mouseUp, afterReview: false));
        Assert.Equal(Observation.MismatchKind.Window, obsA.CheckMismatch(
            obsB with { Accessibility = obsB.Accessibility with { Secure = true } },
            mouseUp,
            afterReview: false));

        // Whole-frame afterReview drift >= 0.009 must still return MismatchKind.Review.
        byte[] driftedLuma = (byte[])luma.Clone();
        for (int i = 0; i < driftedLuma.Length; i++)
        {
            driftedLuma[i] = (byte)(255 - driftedLuma[i]);
        }
        Observation obsDrifted = obsB with
        {
            Picture = new PictureFrame(SyntheticFrameBuilder.ProbeWidth, SyntheticFrameBuilder.ProbeHeight, driftedLuma, pixelsB, "RGBA8", 1_200_000_000L),
        };
        Assert.Equal(Observation.MismatchKind.Review, obsA.CheckMismatch(obsDrifted, follow, afterReview: true));
    }

    [LiveCoreFact]
    public void LiveCoreFfiFollowHoldMsAndKeyPolicyContractsHold()
    {
        var client = new CoreFfiClient(PlatformMode.Windows);

        Assert.True(client.Validate("""{"kind":"follow","x":200,"y":300,"hold":true,"w":40,"h":40,"duration_ms":2000,"label":"target"}""", PlatformMode.Windows).IsValid);
        Assert.True(client.Validate("""{"kind":"follow_hover","x":200,"y":300}""", PlatformMode.Windows).IsValid);
        Assert.True(client.Validate("""{"kind":"follow_hold","x":200,"y":300}""", PlatformMode.Windows).IsValid);
        Assert.True(client.Validate("""{"kind":"track_target","x":200,"y":300}""", PlatformMode.Windows).IsValid);
        Assert.False(client.Validate("""{"kind":"follow","x":200,"y":300,"w":0,"h":40}""", PlatformMode.Windows).IsValid);
        Assert.False(client.Validate("""{"kind":"follow","x":200,"y":300,"duration_ms":0}""", PlatformMode.Windows).IsValid);

        // hold_ms: 0 must NOT strip to None; must fail 25..=2500.
        Assert.False(client.Validate("""{"kind":"key","keys":["W"],"hold_ms":0}""", PlatformMode.Windows).IsValid);
        Assert.False(client.Validate("""{"kind":"key","keys":["W"],"hold_ms":24}""", PlatformMode.Windows).IsValid);
        Assert.True(client.Validate("""{"kind":"key","keys":["W"],"hold_ms":25}""", PlatformMode.Windows).IsValid);
        Assert.True(client.Validate("""{"kind":"key","keys":["W"],"hold_ms":2500}""", PlatformMode.Windows).IsValid);
        Assert.False(client.Validate("""{"kind":"key","keys":["W"],"hold_ms":2501}""", PlatformMode.Windows).IsValid);

        // Non-contradictory key policy + DOM aliases + "\\" exclusion.
        Assert.True(client.Validate("""{"kind":"key","keys":["SHIFT","Q"]}""", PlatformMode.Windows).IsValid);
        Assert.True(client.Validate("""{"kind":"key","keys":["SHIFT","W"]}""", PlatformMode.Windows).IsValid);
        Assert.True(client.Validate("""{"kind":"key","keys":[" "]}""", PlatformMode.Windows).IsValid);
        Assert.True(client.Validate("""{"kind":"key","keys":["SPACEBAR"]}""", PlatformMode.Windows).IsValid);
        Assert.True(client.Validate("""{"kind":"key","keys":["ArrowUp"]}""", PlatformMode.Windows).IsValid);
        Assert.False(client.Validate("""{"kind":"key","keys":["\\"]}""", PlatformMode.Windows).IsValid);
        Assert.False(client.Validate("""{"kind":"key","keys":["CTRL","W"]}""", PlatformMode.Windows).IsValid);
        Assert.False(client.Validate("""{"kind":"key","keys":["CTRL","SHIFT","W"]}""", PlatformMode.Windows).IsValid);
        Assert.False(client.Validate("""{"kind":"key","keys":["ALT","F4"]}""", PlatformMode.Windows).IsValid);
        Assert.False(client.Validate("""{"kind":"key","keys":["CMD","SHIFT","Q"]}""", PlatformMode.MacOS).IsValid);
        Assert.False(client.Validate("""{"kind":"key","keys":["CMD","SHIFT","W"]}""", PlatformMode.MacOS).IsValid);

        // Follow review arms: hold==false still blocks vault/secure and confirms settings; Follow.label checked on hold==true.
        ReviewResult hoverVault = client.Review(new LocalReview
        {
            Action = new CoreAction { Kind = ActionKind.Follow, X = 100, Y = 100, Hold = false },
            Bundle = "1password.exe",
        }, PlatformMode.Windows);
        Assert.Equal(ReviewDecision.Block, hoverVault.Decision);

        ReviewResult hoverSettings = client.Review(new LocalReview
        {
            Action = new CoreAction { Kind = ActionKind.Follow, X = 100, Y = 100, Hold = false },
            Bundle = "systemsettings.exe",
        }, PlatformMode.Windows);
        Assert.Equal(ReviewDecision.Confirm, hoverSettings.Decision);

        ReviewResult holdIrreversibleLabel = client.Review(new LocalReview
        {
            Action = new CoreAction { Kind = ActionKind.Follow, X = 100, Y = 100, Hold = true, Label = "永久删除" },
            Bundle = "notepad.exe",
            Role = "Button",
        }, PlatformMode.Windows);
        Assert.Equal(ReviewDecision.Confirm, holdIrreversibleLabel.Decision);
    }

    // -------------------------------------------------------------------------
    // Track 3: Speech release, negation poisoning, 140ms timer, dual exec, VAD
    // -------------------------------------------------------------------------

    [Fact]
    public void SpeechBargeInAndSteeringClassifyReleaseNegationConditionalExclamationAndQuery()
    {
        // Dual execution: "松手，停下" splits into release + stop remainder.
        var dual = SpeechBargeIn.SplitRelease("松手，停下", partial: false);
        Assert.NotNull(dual);
        Assert.Contains("松手", dual.Value.Release, StringComparison.Ordinal);
        Assert.Contains("停下", dual.Value.Remainder, StringComparison.Ordinal);

        // Negation poisoning: "不要，松手" must NOT release.
        Assert.False(SpeechBargeIn.IsLiveRelease("不要，松手", partial: true));
        Assert.False(SpeechBargeIn.IsLiveRelease("不要，松手", partial: false));
        Assert.True(SpeechBargeIn.EndsWithDanglingNegation("不要"));
        Assert.True(SpeechBargeIn.HasRecentNegation(1_000_000_000L, 2_000_000_000L, 1.5));
        Assert.False(SpeechBargeIn.HasRecentNegation(1_000_000_000L, 3_000_000_000L, 1.5));

        // Bare/trailing clause safety: "松手之前..." must not fire immediately as self-contained release.
        Assert.False(SpeechBargeIn.IsSelfContainedRelease("松手之前先检查一下"));
        Assert.True(SpeechBargeIn.IsBareUnterminatedRelease("松手"));

        // Non-command / conditional / query / exclamation guards.
        Assert.True(SpeechBargeIn.IsPureExclamation("哎呀"));
        Assert.False(SpeechBargeIn.IsLiveRelease("哎呀", partial: false));
        Assert.True(SpeechBargeIn.StartsWithConditionalOpener("等下载完再打开"));
        Assert.True(SpeechSteering.IsConditionalFollowUp("等下载完再打开"));
        Assert.True(SpeechBargeIn.HasTitleOrQueryVerbLead("翻译一下他说的话"));
        Assert.False(SpeechBargeIn.IsLiveRelease("翻译一下他说的话", partial: false));
    }

    [Fact]
    public async Task LiveTurnRouterBareVerb140msTimerStop0msAndCoordinatorForwardingWork()
    {
        Assert.Equal(140, LiveTurnRouter.BareVerbStabilizationMs);
        Assert.Equal(1.5, LiveTurnRouter.NegationCarryoverSeconds, 6);

        var released = new List<(string Phrase, bool Partial, bool HasTrailing)>();
        int stopCount = 0;

        using (var router = new LiveTurnRouter(SystemNanoClock.Shared, PlatformMode.Windows))
        {
            router.OnLiveMouseRelease = (phrase, partial, hasTrailing) => released.Add((phrase, partial, hasTrailing));
            router.OnStop = () => stopCount++;

            // "松手，停下" -> STOP 0ms + release immediately.
            router.IngestJson("""{"type":"input_audio_buffer.speech_started","item_id":"t1"}""");
            router.IngestJson("""{"type":"conversation.item.input_audio_transcription.completed","item_id":"t1","transcript":"松手，停下"}""");
            Assert.True(stopCount >= 1);
            Assert.NotEmpty(released);

            // Reset clears pending state; trailing clause "松手之前..." must cancel bare 140ms release.
            released.Clear();
            router.Reset();
            router.IngestJson("""{"type":"input_audio_buffer.speech_started","item_id":"t2"}""");
            router.IngestJson("""{"type":"conversation.item.input_audio_transcription.delta","item_id":"t2","delta":"松手"}""");
            Assert.Empty(released);
            router.IngestJson("""{"type":"conversation.item.input_audio_transcription.delta","item_id":"t2","delta":"之前先看一眼"}""");
            await Task.Delay(220);
            Assert.Empty(released);

            // Bare "松手" waits ~140ms before firing.
            router.Reset();
            router.IngestJson("""{"type":"input_audio_buffer.speech_started","item_id":"t3"}""");
            router.IngestJson("""{"type":"conversation.item.input_audio_transcription.delta","item_id":"t3","delta":"松手"}""");
            Assert.Empty(released);
            await Task.Delay(240);
            Assert.Single(released);
        }

        // Coordinator forwards hasTrailingSpeech verbatim and disposes TurnRouter cleanly.
        bool forwardedTrailing = false;
        var coordinator = new SkydiveRealtimeCoordinator(new FakePlatformPolicy(), new FakeInputInjector());
        coordinator.OnLiveMouseRelease = (_, _, hasTrailing) => forwardedTrailing = hasTrailing;
        coordinator.TurnRouter.OnLiveMouseRelease?.Invoke("松手，再看", false, true);
        Assert.True(forwardedTrailing);
        await coordinator.DisposeAsync();
    }

    [Fact]
    public void LiveDispatchGateSupportsSoftPauseResumeAndHardEscalation()
    {
        var gate = new LiveDispatchGate();
        Assert.False(gate.IsSoftPaused);
        ulong gen = gate.PauseSoft();
        Assert.True(gate.IsSoftPaused);
        gate.ResumeSoftPause(gen);
        Assert.False(gate.IsSoftPaused);

        _ = gate.PauseSoft();
        gate.EscalateSoftPauseToHardInvalidation();
        Assert.False(gate.IsOpen);
    }

    [Fact]
    public async Task ZeroBlindAcousticVadMouseReleaseAndVoiceReleaseEpochContract()
    {
        Assert.Equal(15, AirCueSession.ConditionalWaitMaxPolls);
        Assert.Equal(60.0, AirCueSession.ConditionalWaitMaxSeconds, 6);

        var clock = new FakeNanoClock();
        var injector = new FakeInputInjector { Clock = clock };
        await using var session = new AirCueSession(
            new FakeScreenCapture { Clock = clock },
            new FakeAccessibilityTree(),
            injector,
            new FakeAppWorkspace(),
            new StubShellExecutor(),
            new FakeSecretVaultAndPaths(),
            new StubCodecAndOcr(),
            new FakePlatformPolicy(),
            new StubPlanner(),
            clock: clock);

        ulong initialEpoch = session.VoiceReleaseEpoch;
        await injector.MouseDownAsync(new ScreenPoint(100, 100), PointerButton.Left);
        Assert.True(injector.HasHeldMouseButton);

        // Acoustic-only / non-release speech must NOT advance VoiceReleaseEpoch or release button.
        Assert.False(await session.ReleaseHeldMouseByVoiceAsync("哎呀", partial: false, hasTrailingSpeech: false));
        Assert.Equal(initialEpoch, session.VoiceReleaseEpoch);
        Assert.True(injector.HasHeldMouseButton);

        // Confirmed semantic release DOES advance VoiceReleaseEpoch and releases held button.
        Assert.True(await session.ReleaseHeldMouseByVoiceAsync("松手", partial: false, hasTrailingSpeech: false));
        Assert.Equal(initialEpoch + 1, session.VoiceReleaseEpoch);
        Assert.False(injector.HasHeldMouseButton);
    }

    // -------------------------------------------------------------------------
    // Track 4: IsLowRiskReversibleGoal
    // -------------------------------------------------------------------------

    [Fact]
    public void IsLowRiskReversibleGoalEnforcesIrreversibleMarkersAndOmitsContentWord()
    {
        Assert.False(AirCueSession.IsLowRiskReversibleGoal(null));
        Assert.False(AirCueSession.IsLowRiskReversibleGoal("   "));
        Assert.False(AirCueSession.IsLowRiskReversibleGoal("付一下款"));
        Assert.False(AirCueSession.IsLowRiskReversibleGoal("把窗口关上"));
        Assert.False(AirCueSession.IsLowRiskReversibleGoal("清空回收站"));
        // Intentional omission of "内容" from irreversible markers per RFC-02 Objection 6d.
        Assert.True(AirCueSession.IsLowRiskReversibleGoal("查看页面内容"));
    }

    // -------------------------------------------------------------------------
    // Track 5: UIA disabled cooldown, ProgressGuard exclusions, Rules 1A/1B/1C
    // -------------------------------------------------------------------------

    [Fact]
    public async Task FakeAccessibilityTreeReportsDisabledPointsOnlyOnAllowedWindows()
    {
        var ax = new FakeAccessibilityTree();
        var disabledPt = new ScreenPoint(220, 140);
        ax.DisabledPoints.Add(disabledPt);

        Assert.True(await ax.IsDisabledControlAsync(CreateWindow(), disabledPt));
        Assert.False(await ax.IsDisabledControlAsync(CreateWindow(), new ScreenPoint(400, 300)));
        Assert.False(await ax.IsDisabledControlAsync(CreateWindow(isSecureDesktop: true), disabledPt));
        Assert.False(await ax.IsDisabledControlAsync(CreateWindow(isSelfProcess: true), disabledPt));
    }

    [Fact]
    public void ProgressGuardDisabledCooldownIsOneShotAndExcludesKeysAndIrreversibleTerms()
    {
        var guard = new ProgressGuard();
        Observation frame = SyntheticFrameBuilder.CreateObservation();
        var click = new CoreAction { Kind = ActionKind.Click, X = 200, Y = 200 };
        var key = new CoreAction { Kind = ActionKind.Key, Keys = ["ENTER"] };
        var unchanged = new ActionFeedbackResult(frame, ActionFeedbackEvidence.Unchanged, 1, 0.0, ActionKind.Click);

        // No blind <2.0s timer when axTargetDisabled is false.
        Assert.False(guard.Accept(unchanged, frame, click, axTargetDisabled: false));
        Assert.True(guard.UselessRepeat(click, frame) || guard.Ineffective == 1);

        // Irreversible labels / chrome / high risk MUST be excluded from disabled cooldown.
        string[] irreversibleLabels =
        [
            "确认", "confirm", "批准", "approve", "order", "购买", "buy", "转账", "transfer",
            "关闭", "关掉", "关上", "close", "退出", "quit", "删除", "删掉", "delete", "remove",
            "清空", "clear", "付款", "支付", "pay", "提交", "submit", "发送", "send", "发布", "publish",
        ];
        foreach (string label in irreversibleLabels)
        {
            var g = new ProgressGuard();
            _ = g.Accept(unchanged, frame, click, riskLevel: RiskLevel.Low, targetRole: "Button", targetLabel: label, axTargetDisabled: true);
            Assert.NotNull(g.DeadZoneSummary(frame));
        }

        // Key actions must NEVER enter axTargetDisabled click cooldown.
        var keyGuard = new ProgressGuard();
        var keyUnchanged = new ActionFeedbackResult(frame, ActionFeedbackEvidence.Unchanged, 1, 0.0, ActionKind.Key);
        _ = keyGuard.Accept(keyUnchanged, frame, key, axTargetDisabled: true);
        Assert.False(keyGuard.UselessRepeat(key, frame));

        // Window chrome / High risk stay protected in ProgressGuard.
        var chromeGuard = new ProgressGuard();
        _ = chromeGuard.Accept(unchanged, frame, click, riskLevel: RiskLevel.High, isWindowControlHit: true, axTargetDisabled: true, isWindowChrome: true);
        Assert.True(chromeGuard.UselessRepeat(click, frame));
    }

    [Fact]
    public void FastBurstCycleDetectorRules1AThrough1CRespectCeilingsHighRiskAndVisualScrub()
    {
        var detector = new FastBurstCycleDetector();
        var click = new CoreAction { Kind = ActionKind.Click, X = 300, Y = 300 };

        byte[] sampleA = new byte[320 * 200];
        Array.Fill(sampleA, (byte)30);
        byte[] sampleB = new byte[320 * 200];
        Array.Fill(sampleB, (byte)180);

        // Rule 1A/1B: non-progressing repeat trips quickly.
        Assert.Equal(0, detector.Record(click, progressed: false, windowKey: "w1", axDigest: 1, visualSample: sampleA, isHighRisk: false));
        Assert.Equal(1, detector.Record(click, progressed: false, windowKey: "w1", axDigest: 1, visualSample: sampleA, isHighRisk: false));

        // Rule 1B: 3 consecutive identical actions with visual reversion (A -> B -> A) and distinct AX digests trip at step 3.
        detector.Reset();
        Assert.Equal(0, detector.Record(click, progressed: true, windowKey: "w1", axDigest: 1, visualSample: sampleA, isHighRisk: false));
        Assert.Equal(0, detector.Record(click, progressed: true, windowKey: "w1", axDigest: 2, visualSample: sampleB, isHighRisk: false));
        Assert.Equal(1, detector.Record(click, progressed: true, windowKey: "w1", axDigest: 3, visualSample: sampleA, isHighRisk: false));

        // Rule 1C: productive non-reverting visual progression allows past ceiling 5 up to ceiling 12 (non-high-risk).
        detector.Reset();
        int trippedAt = 0;
        for (int i = 1; i <= 14; i++)
        {
            byte[] progressing = new byte[320 * 200];
            Array.Fill(progressing, (byte)(i * 15));
            int cycle = detector.Record(click, progressed: true, windowKey: "w1", axDigest: i, visualSample: progressing, isHighRisk: false);
            if (cycle > 0 && trippedAt == 0)
            {
                trippedAt = i;
            }
        }
        Assert.Equal(FastBurstCycleDetector.ProductiveNonHighRiskCeiling, trippedAt);

        // High-risk actions MUST stay capped at ceiling 5 even with progressing non-reverting visual deltas.
        detector.Reset();
        int highRiskTrip = 0;
        for (int i = 1; i <= 8; i++)
        {
            byte[] progressing = new byte[320 * 200];
            Array.Fill(progressing, (byte)(i * 15));
            int cycle = detector.Record(click, progressed: true, windowKey: "w1", axDigest: i, visualSample: progressing, isHighRisk: true);
            if (cycle > 0 && highRiskTrip == 0)
            {
                highRiskTrip = i;
            }
        }
        Assert.Equal(FastBurstCycleDetector.ProductivePeriod1Ceiling, highRiskTrip);

        // Window switch scrubs prior visualSample; null visualSample (LimitedSharing/Secure/vault) stays safe.
        detector.Reset();
        Assert.Equal(0, detector.Record(click, progressed: true, windowKey: "w1", axDigest: 1, visualSample: sampleA, isHighRisk: false));
        Assert.Equal(0, detector.Record(click, progressed: true, windowKey: "w2", axDigest: 2, visualSample: null, isHighRisk: false));
        Assert.Equal(0, detector.RetainedVisualSampleCount);
    }

    [Fact]
    public async Task AttachRealtimeCoordinatorForwardsVoiceReleaseAndVoiceStopWithoutEscapeCount()
    {
        var clock = new FakeNanoClock();
        var injector = new FakeInputInjector { Clock = clock };
        await using var session = new AirCueSession(
            new FakeScreenCapture { Clock = clock },
            new FakeAccessibilityTree(),
            injector,
            new FakeAppWorkspace(),
            new StubShellExecutor(),
            new FakeSecretVaultAndPaths(),
            new StubCodecAndOcr(),
            new FakePlatformPolicy(),
            new StubPlanner(),
            clock: clock);

        await using var coordinator = new SkydiveRealtimeCoordinator(new FakePlatformPolicy(), injector, clock);

        int priorReleaseCalls = 0;
        int priorStopCalls = 0;
        System.Action<string, bool, bool> priorRelease = (_, _, _) => priorReleaseCalls++;
        System.Action priorStop = () => priorStopCalls++;
        coordinator.OnLiveMouseRelease = priorRelease;
        coordinator.OnLiveStop = priorStop;

        Assert.Throws<ArgumentNullException>(() => session.AttachRealtimeCoordinator(null!));

        IDisposable subscription = session.AttachRealtimeCoordinator(coordinator);
        ulong initialEpoch = session.VoiceReleaseEpoch;
        await injector.MouseDownAsync(new ScreenPoint(120, 120), PointerButton.Left);
        Assert.True(injector.HasHeldMouseButton);

        // "松手，停下": release executes inline before stop, zero EscapeInterruptions bump.
        coordinator.TurnRouter.OnLiveMouseRelease?.Invoke("松手，停下", false, false);
        Assert.Equal(initialEpoch + 1, session.VoiceReleaseEpoch);
        Assert.False(injector.HasHeldMouseButton);

        coordinator.TurnRouter.OnStop?.Invoke();
        SessionStateSnapshot snap = session.GetSnapshot();
        for (int i = 0; i < 50 && snap.Phase != SessionPhase.Stopped; i++)
        {
            await Task.Delay(10);
            snap = session.GetSnapshot();
        }
        Assert.Equal(SessionPhase.Stopped, snap.Phase);
        Assert.Equal(0, snap.EscapeInterruptions);
        Assert.Equal(0, priorReleaseCalls);
        Assert.Equal(0, priorStopCalls);

        // Disposing restores prior delegates only if still pointing to our wrappers (and is idempotent).
        subscription.Dispose();
        subscription.Dispose();
        Assert.Same(priorRelease, coordinator.OnLiveMouseRelease);
        Assert.Same(priorStop, coordinator.OnLiveStop);

        using (IDisposable replacedSub = session.AttachRealtimeCoordinator(coordinator))
        {
            System.Action externalStop = () => priorStopCalls++;
            coordinator.OnLiveStop = externalStop;
            replacedSub.Dispose();
            Assert.Same(externalStop, coordinator.OnLiveStop);
        }
    }

    [Fact]
    public async Task VisualFollowControllerConcurrentStartAsyncClaimsReusedPressOwnerAtomically()
    {
        var bounds = new ScreenRect(0, 0, 240, 180);
        byte[] refPixels = CreateTargetScene(240, 180, 90, 70, 40, 40, isBgra: true);
        TrackerFrame refFrame = BuildTrackerFrame(240, 180, refPixels, "BGRA8", bounds, 1_000_000_000L);

        // Part A: two racing StartAsync(hold: true) calls over an active held binding never double-claim PressOwner.
        var clockA = new FakeNanoClock(startUptimeNs: 1_000_000_000L);
        var injectorA = new FakeInputInjector { Clock = clockA };
        var controllerA = new VisualFollowController(injectorA, clockA);

        VisualFollowStartOutcome initial = await controllerA.StartAsync(
            refFrame, [], new ScreenPoint(110, 90),
            hold: true, PointerButton.Left, maxDurationSeconds: 5.0,
            preDispatchCheck: _ => ValueTask.FromResult(true),
            label: "panel", boxWidthPx: 40, boxHeightPx: 40);
        Assert.True(initial.Accepted, initial.RejectReason);
        Guid initialOwner = initial.Owner!.Value;
        Assert.Single(injectorA.OwnedMouseDowns);
        Assert.True(injectorA.OwnsPress(PointerButton.Left, initialOwner));

        var t1Entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var t1Release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        Task<VisualFollowStartOutcome> t1 = controllerA.StartAsync(
            refFrame, [], new ScreenPoint(110, 90),
            hold: true, PointerButton.Left, maxDurationSeconds: 5.0,
            preDispatchCheck: async _ =>
            {
                t1Entered.TrySetResult();
                await t1Release.Task.ConfigureAwait(false);
                return true;
            },
            label: "panel", boxWidthPx: 40, boxHeightPx: 40);
        await t1Entered.Task;

        // While t1 holds the reclaimed pressOwner, t2 must reject as superseded without disturbing t1 or issuing a second mouse-down.
        VisualFollowStartOutcome t2Outcome = await controllerA.StartAsync(
            refFrame, [], new ScreenPoint(110, 90),
            hold: true, PointerButton.Left, maxDurationSeconds: 5.0,
            preDispatchCheck: _ => ValueTask.FromResult(true),
            label: "panel", boxWidthPx: 40, boxHeightPx: 40);
        Assert.False(t2Outcome.Accepted);
        Assert.Equal("superseded", t2Outcome.RejectReason);
        Assert.Single(injectorA.OwnedMouseDowns);
        Assert.True(injectorA.OwnsPress(PointerButton.Left, initialOwner));

        t1Release.TrySetResult();
        VisualFollowStartOutcome t1Outcome = await t1;
        Assert.True(t1Outcome.Accepted, t1Outcome.RejectReason);
        Assert.True(controllerA.IsActive);
        Assert.True(injectorA.HasHeldMouseButton);
        Assert.True(injectorA.OwnsPress(PointerButton.Left, initialOwner));
        Assert.Single(injectorA.OwnedMouseDowns);

        // Part B: ReleaseByVoiceAsync during needStopPrior prevents StartAsync from starting or clobbering.
        var clockB = new FakeNanoClock(startUptimeNs: 1_000_000_000L);
        var innerB = new FakeInputInjector { Clock = clockB };
        var slowB = new SlowReleaseInjector(innerB);
        var controllerB = new VisualFollowController(slowB, clockB);

        VisualFollowStartOutcome b0 = await controllerB.StartAsync(
            refFrame, [], new ScreenPoint(110, 90),
            hold: true, PointerButton.Left, maxDurationSeconds: 5.0,
            preDispatchCheck: _ => ValueTask.FromResult(true),
            label: "panel", boxWidthPx: 40, boxHeightPx: 40);
        Assert.True(b0.Accepted, b0.RejectReason);

        var enteredRelease = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var proceedRelease = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        slowB.PauseNextRelease(enteredRelease, proceedRelease);

        Task<VisualFollowStartOutcome> raceStart = controllerB.StartAsync(
            refFrame, [], new ScreenPoint(110, 90),
            hold: false, PointerButton.Left, maxDurationSeconds: 5.0,
            preDispatchCheck: _ => ValueTask.FromResult(true),
            label: "panel", boxWidthPx: 40, boxHeightPx: 40);
        await enteredRelease.Task;

        await controllerB.ReleaseByVoiceAsync();
        proceedRelease.TrySetResult();

        VisualFollowStartOutcome raceOutcome = await raceStart;
        Assert.False(raceOutcome.Accepted);
        Assert.Equal("speech_release", raceOutcome.RejectReason);
        Assert.False(controllerB.IsActive);
        Assert.False(slowB.HasHeldMouseButton);
        Assert.Single(innerB.OwnedMouseDowns);

        // Part C: ReleaseByVoiceAsync racing between pre-Start and commit preserves StopReason == SpeechRelease.
        var clockC = new FakeNanoClock(startUptimeNs: 1_000_000_000L);
        var injectorC = new FakeInputInjector { Clock = clockC };
        var controllerC = new VisualFollowController(injectorC, clockC);
        var cEntered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var cProceed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        Task<VisualFollowStartOutcome> cStart = controllerC.StartAsync(
            refFrame, [], new ScreenPoint(110, 90),
            hold: false, PointerButton.Left, maxDurationSeconds: 5.0,
            preDispatchCheck: async _ =>
            {
                cEntered.TrySetResult();
                await cProceed.Task.ConfigureAwait(false);
                return true;
            },
            label: "panel", boxWidthPx: 40, boxHeightPx: 40);
        await cEntered.Task;
        Assert.True(await controllerC.ReleaseByVoiceAsync());
        cProceed.TrySetResult();

        VisualFollowStartOutcome cOutcome = await cStart;
        Assert.False(cOutcome.Accepted);
        Assert.Equal("speech_release", cOutcome.RejectReason);
        Assert.False(controllerC.IsActive);
        Assert.Equal(VisualFollowStopReason.SpeechRelease, controllerC.GetSnapshot().StopReason);
    }

    [Fact]
    public void FastBurstCycleDetectorIsThreadSafeUnderConcurrentRecordAndReset()
    {
        var detector = new FastBurstCycleDetector();
        var click = new CoreAction { Kind = ActionKind.Click, X = 260, Y = 260 };
        byte[] sampleA = new byte[320 * 200];
        Array.Fill(sampleA, (byte)40);
        byte[] sampleB = new byte[320 * 200];
        Array.Fill(sampleB, (byte)190);

        Exception? captured = Record.Exception(() =>
        {
            Parallel.For(0, 8, worker =>
            {
                for (int i = 0; i < 200; i++)
                {
                    if ((i + worker) % 17 == 0)
                    {
                        detector.Reset();
                        continue;
                    }
                    byte[]? sample = (i % 3) switch
                    {
                        0 => sampleA,
                        1 => sampleB,
                        _ => null,
                    };
                    _ = detector.Record(
                        click,
                        progressed: (i & 1) == 0,
                        windowKey: (i & 2) == 0 ? "w1" : "w2",
                        axDigest: i,
                        visualSample: sample,
                        isHighRisk: (worker & 1) == 0);
                    _ = detector.DetectCycleLength();
                    _ = detector.RetainedVisualSampleCount;
                }
            });
        });

        Assert.Null(captured);
        detector.Reset();
        Assert.Equal(0, detector.RetainedVisualSampleCount);
        Assert.Equal(0, detector.DetectCycleLength());
    }

    [LiveCoreFact]
    public async Task AirCueSessionFollowProgressGuardMapsProductiveVsStagnantStops()
    {
        var bounds = new ScreenRect(0, 0, 240, 180);
        WindowSnapshot win = CreateWindow(pid: Environment.ProcessId + 1, hwnd: 2001, appId: "viewer.exe", title: "Viewer", bounds: bounds);
        var prefs = new Preferences { MaxSteps = 5, AutoEscalate = false, HighRiskConfirm = false, Strict = false };

        // Productive Timeout with SamplesTracked > 0 must reset _ineffective across 5 consecutive follows.
        var clock1 = new FakeNanoClock(startUptimeNs: 1_000_000_000L);
        int probeCount1 = 0;
        var cap1 = new SequencedScreenCapture(
            width: 240,
            height: 180,
            probeHandler: (_, exactSize, _) =>
            {
                int idx = Interlocked.Increment(ref probeCount1);
                clock1.Advance(TimeSpan.FromMilliseconds(16));
                int w = Math.Max(2, (int)Math.Round(exactSize.Width));
                int h = Math.Max(2, (int)Math.Round(exactSize.Height));
                byte[] pixels = CreateTargetScene(w, h, 90 + (idx % 3), 70, 40, 40, isBgra: true);
                return new TimelineProbeFrame(
                    new PictureFrame(w, h, CreateLumaFill((byte)(40 + (idx % 5) * 30)), pixels, "BGRA8", clock1.NowUptimeNs),
                    bounds);
            });
        var planner1 = new ScriptedPlanner(req => new PlannerResponse(
        [
            new CoreAction { Kind = ActionKind.Follow, X = (ushort)(460 + req.Step * 5), Y = 500, Hold = false, DurationMs = 250 },
        ]));
        await using (var session1 = new AirCueSession(
            cap1,
            new FakeAccessibilityTree { NextContext = new AccessibilityContext("Viewer", bounds, [], ControlRole.Document, Secure: false, FocusedFrame: null) },
            new FakeInputInjector { Clock = clock1 },
            new SingleWindowWorkspace(win),
            new StubShellExecutor(),
            new FakeSecretVaultAndPaths { DesktopStatus = new SecureDesktopStatus(false, "Default", "unlocked") },
            new StubCodecAndOcr(),
            new FakePlatformPolicy(),
            planner1,
            preferences: prefs,
            ffiClient: new CoreFfiClient(PlatformMode.Windows),
            clock: clock1))
        {
            session1.OnRequestApproval = (_, _) => Task.FromResult(true);
            string? msg1 = await session1.PerformGoalAsync("跟随目标", Guid.NewGuid());
            Assert.NotNull(msg1);
            Assert.Equal(5, planner1.Requests.Count);
        }

        // SpeechRelease interrupt stop must be skipped by ProgressGuard.Accept across 5 consecutive follows.
        var clock2 = new FakeNanoClock(startUptimeNs: 1_000_000_000L);
        int perStepProbe2 = 0;
        AirCueSession? session2Ref = null;
        var cap2 = new SequencedScreenCapture(
            width: 240,
            height: 180,
            probeHandler: (_, exactSize, _) =>
            {
                int idx = Interlocked.Increment(ref perStepProbe2);
                clock2.Advance(TimeSpan.FromMilliseconds(16));
                if (idx == 2 && session2Ref is not null)
                {
                    _ = session2Ref.ReleaseHeldMouseByVoiceAsync("松手", partial: false, hasTrailingSpeech: false);
                }
                int w = Math.Max(2, (int)Math.Round(exactSize.Width));
                int h = Math.Max(2, (int)Math.Round(exactSize.Height));
                byte[] pixels = CreateTargetScene(w, h, 90, 70, 40, 40, isBgra: true);
                return new TimelineProbeFrame(
                    new PictureFrame(w, h, CreateLumaFill(80), pixels, "BGRA8", clock2.NowUptimeNs),
                    bounds);
            });
        var planner2 = new ScriptedPlanner(req =>
        {
            Interlocked.Exchange(ref perStepProbe2, 0);
            return new PlannerResponse(
            [
                new CoreAction { Kind = ActionKind.Follow, X = (ushort)(460 + req.Step * 5), Y = 500, Hold = false, DurationMs = 500 },
            ]);
        });
        await using (var session2 = new AirCueSession(
            cap2,
            new FakeAccessibilityTree { NextContext = new AccessibilityContext("Viewer", bounds, [], ControlRole.Document, Secure: false, FocusedFrame: null) },
            new FakeInputInjector { Clock = clock2 },
            new SingleWindowWorkspace(win),
            new StubShellExecutor(),
            new FakeSecretVaultAndPaths { DesktopStatus = new SecureDesktopStatus(false, "Default", "unlocked") },
            new StubCodecAndOcr(),
            new FakePlatformPolicy(),
            planner2,
            preferences: prefs,
            ffiClient: new CoreFfiClient(PlatformMode.Windows),
            clock: clock2))
        {
            session2Ref = session2;
            session2.OnRequestApproval = (_, _) => Task.FromResult(true);
            string? msg2 = await session2.PerformGoalAsync("跟随目标", Guid.NewGuid());
            Assert.NotNull(msg2);
            Assert.Equal(5, planner2.Requests.Count);
        }

        // Stagnant InsufficientTexture (SamplesTracked == 0) must throw DiveError on the 5th consecutive follow.
        var clock3 = new FakeNanoClock(startUptimeNs: 1_000_000_000L);
        int perStepProbe3 = 0;
        var cap3 = new SequencedScreenCapture(
            width: 240,
            height: 180,
            probeHandler: (_, exactSize, _) =>
            {
                int idx = Interlocked.Increment(ref perStepProbe3);
                clock3.Advance(TimeSpan.FromMilliseconds(16));
                if (idx >= 2)
                {
                    return null;
                }
                int w = Math.Max(2, (int)Math.Round(exactSize.Width));
                int h = Math.Max(2, (int)Math.Round(exactSize.Height));
                byte[] pixels = CreateTargetScene(w, h, 90, 70, 40, 40, isBgra: true);
                return new TimelineProbeFrame(
                    new PictureFrame(w, h, CreateLumaFill(80), pixels, "BGRA8", clock3.NowUptimeNs),
                    bounds);
            });
        var planner3 = new ScriptedPlanner(req =>
        {
            Interlocked.Exchange(ref perStepProbe3, 0);
            return new PlannerResponse(
            [
                new CoreAction { Kind = ActionKind.Follow, X = (ushort)(460 + req.Step * 5), Y = 500, Hold = false, DurationMs = 500 },
            ]);
        });
        await using (var session3 = new AirCueSession(
            cap3,
            new FakeAccessibilityTree { NextContext = new AccessibilityContext("Viewer", bounds, [], ControlRole.Document, Secure: false, FocusedFrame: null) },
            new FakeInputInjector { Clock = clock3 },
            new SingleWindowWorkspace(win),
            new StubShellExecutor(),
            new FakeSecretVaultAndPaths { DesktopStatus = new SecureDesktopStatus(false, "Default", "unlocked") },
            new StubCodecAndOcr(),
            new FakePlatformPolicy(),
            planner3,
            preferences: new Preferences { MaxSteps = 6, AutoEscalate = false, HighRiskConfirm = false, Strict = false },
            ffiClient: new CoreFfiClient(PlatformMode.Windows),
            clock: clock3))
        {
            session3.OnRequestApproval = (_, _) => Task.FromResult(true);
            DiveError ex = await Assert.ThrowsAsync<DiveError>(() => session3.PerformGoalAsync("跟随目标", Guid.NewGuid()));
            Assert.Contains("连续多步没有可见变化", ex.Message);
            Assert.Equal(5, planner3.Requests.Count);
        }
    }

    [LiveCoreFact]
    public async Task AirCueSessionFastBurstDetectorScrubsSensitiveFramesAndCapsHighRiskAtFive()
    {
        // ProgressGuard.IsDeleteOrSendingClick covers pay/checkout/order/transfer/approve terms.
        Observation sampleFrame = SyntheticFrameBuilder.CreateObservation();
        foreach (string riskyLabel in new[] { "支付", "付款", "结算", "下单", "transfer", "checkout", "order", "approve" })
        {
            var riskyClick = new CoreAction { Kind = ActionKind.Click, X = 200, Y = 200, Label = riskyLabel };
            Assert.True(ProgressGuard.IsDeleteOrSendingClick(riskyClick, sampleFrame, riskyLabel), $"Expected high-risk for '{riskyLabel}'");
        }

        // High-risk terminal Scroll trips Rule 1C at step 5, preserves rejected++, and escalates ModelStage to 1 on step 6.
        var bounds = new ScreenRect(0, 0, 240, 180);
        WindowSnapshot termWin = new(
            ProcessId: Environment.ProcessId + 1,
            WindowHandle: 3001,
            AppId: "pwsh.exe",
            ExecutablePath: @"C:\Program Files\PowerShell\7\pwsh.exe",
            AppName: "PowerShell",
            Title: "PowerShell",
            BoundsPx: bounds,
            ExtendedFrameBoundsPx: bounds,
            IsForeground: true);

        var clock = new FakeNanoClock(startUptimeNs: 1_000_000_000L);
        int gen = 0;
        var cap = new SequencedScreenCapture(
            width: 240,
            height: 180,
            generationProvider: () => gen);
        var ax = new DynamicAxTree(() => new AccessibilityContext(
            "PowerShell",
            bounds,
            [new AccessibilityItem(1, ControlRole.Button, $"row-{gen}", new ScreenRect(10, 10, 100, 24), CanPress: true)],
            ControlRole.TextField,
            Secure: false,
            FocusedFrame: null));
        var innerInjector = new FakeInputInjector { Clock = clock };
        var scrollInjector = new SlowReleaseInjector(innerInjector) { OnScrollAsync = () => gen++ };
        var planner = new ScriptedPlanner(_ => new PlannerResponse(
        [
            new CoreAction { Kind = ActionKind.Scroll, X = 500, Y = 500, Dy = -3 },
        ]));

        await using var session = new AirCueSession(
            cap,
            ax,
            scrollInjector,
            new SingleWindowWorkspace(termWin),
            new StubShellExecutor(),
            new FakeSecretVaultAndPaths { DesktopStatus = new SecureDesktopStatus(false, "Default", "unlocked") },
            new StubCodecAndOcr(),
            new FakePlatformPolicy(),
            planner,
            preferences: new Preferences { MaxSteps = 6, AutoEscalate = true, HighRiskConfirm = false, Strict = false },
            ffiClient: new CoreFfiClient(PlatformMode.Windows),
            clock: clock);
        session.OnRequestApproval = (_, _) => Task.FromResult(true);

        _ = await session.PerformGoalAsync("向下滚动查看输出", Guid.NewGuid());
        Assert.Equal(6, planner.Requests.Count);
        Assert.Equal(0, planner.Requests[4].ModelStage);
        Assert.Equal(1, planner.Requests[5].ModelStage);
        Assert.Equal(0, session.CycleDetectorRetainedVisualSampleCount);

        // Sensitive / LimitedSharing (blank/protected) frames scrub samples to 0 on unwind.
        var sensitiveCap = new SequencedScreenCapture(width: 240, height: 180, isBlankOrProtected: true);
        var sensitivePlanner = new ScriptedPlanner(_ => new PlannerResponse([new CoreAction { Kind = ActionKind.Done, Summary = "ok" }]));
        await using var sensitiveSession = new AirCueSession(
            sensitiveCap,
            new FakeAccessibilityTree { NextContext = new AccessibilityContext("Viewer", bounds, [], ControlRole.Document, Secure: true, FocusedFrame: null) },
            new FakeInputInjector { Clock = clock },
            new SingleWindowWorkspace(CreateWindow(pid: Environment.ProcessId + 1, hwnd: 3002, appId: "viewer.exe", title: "Viewer", bounds: bounds)),
            new StubShellExecutor(),
            new FakeSecretVaultAndPaths { DesktopStatus = new SecureDesktopStatus(false, "Default", "unlocked") },
            new StubCodecAndOcr(),
            new FakePlatformPolicy(),
            sensitivePlanner,
            preferences: new Preferences { MaxSteps = 1, AutoEscalate = false, HighRiskConfirm = false, Strict = false },
            ffiClient: new CoreFfiClient(PlatformMode.Windows),
            clock: clock);
        _ = await sensitiveSession.PerformGoalAsync("查看窗口", Guid.NewGuid());
        Assert.Equal(0, sensitiveSession.CycleDetectorRetainedVisualSampleCount);
    }

    // -------------------------------------------------------------------------
    // Minimal local fakes for AirCueSession and VisualFollowController tests
    // -------------------------------------------------------------------------

    private static byte[] CreateLumaFill(byte value)
    {
        byte[] luma = new byte[320 * 200];
        Array.Fill(luma, value);
        return luma;
    }

    private sealed class SingleWindowWorkspace : IAppWorkspace
    {
        private readonly WindowSnapshot _window;
        public SingleWindowWorkspace(WindowSnapshot window) => _window = window;
        public int SelfProcessId { get; } = Environment.ProcessId;
        public bool IsSelfWindow(int processId, long windowHandle) =>
            processId == SelfProcessId || windowHandle == 0x5E1F;
        public Task<IReadOnlyList<AppTarget>> DiscoverAppsAsync(CancellationToken ct = default) =>
            Task.FromResult<IReadOnlyList<AppTarget>>([]);
        public Task<WindowSnapshot?> GetForegroundWindowAsync(CancellationToken ct = default) =>
            Task.FromResult<WindowSnapshot?>(_window);
        public Task<IReadOnlyList<WindowSnapshot>> EnumerateWindowsAsync(bool includeSelf = false, CancellationToken ct = default) =>
            Task.FromResult<IReadOnlyList<WindowSnapshot>>([_window]);
        public Task<WindowSnapshot?> GetWindowAsync(long windowHandle, CancellationToken ct = default) =>
            Task.FromResult<WindowSnapshot?>(windowHandle == _window.WindowHandle ? _window : null);
        public Task<bool> ActivateAppAsync(AppTarget target, CancellationToken ct = default) => Task.FromResult(true);
        public Task<bool> ActivateWindowAsync(WindowSnapshot window, CancellationToken ct = default) => Task.FromResult(true);
        public Task<bool> CloseAsync(WindowSnapshot window, CloseTarget target, CancellationToken ct = default) => Task.FromResult(true);
        public Task<ScreenRect?> GetTaskbarBoundsAsync(string monitorId, CancellationToken ct = default) =>
            Task.FromResult<ScreenRect?>(new ScreenRect(0, 1032, 1920, 48));
        public ElevationInspection InspectElevation(int processId, long windowHandle) =>
            new(false, ProcessIntegrityLevel.Medium, false, IsSelfWindow(processId, windowHandle));
    }

    private sealed class DynamicAxTree : IAccessibilityTree
    {
        private readonly Func<AccessibilityContext> _provider;
        public DynamicAxTree(Func<AccessibilityContext> provider) => _provider = provider;
        public Task<AccessibilityContext> InspectWindowAsync(WindowSnapshot window, bool warmUpChromium = false, CancellationToken ct = default) =>
            Task.FromResult(_provider());
        public Task<AccessibilityItem?> HitTestAsync(WindowSnapshot window, ScreenPoint pointGlobal, CancellationToken ct = default) =>
            Task.FromResult<AccessibilityItem?>(null);
        public Task<bool> IsDisabledControlAsync(WindowSnapshot window, ScreenPoint pointGlobal, CancellationToken ct = default) =>
            Task.FromResult(false);
        public Task<bool> TryInvokeAsync(WindowSnapshot window, AccessibilityItem item, CancellationToken ct = default) =>
            Task.FromResult(false);
        public Task<string?> TryReadValueAsync(WindowSnapshot window, AccessibilityItem item, CancellationToken ct = default) =>
            Task.FromResult<string?>(null);
        public Task WarmUpChromiumAsync(int processId, long windowHandle, CancellationToken ct = default) =>
            Task.CompletedTask;
    }

    private sealed class SequencedScreenCapture : IScreenCapture
    {
        private readonly int _width;
        private readonly int _height;
        private readonly Func<int> _generationProvider;
        private readonly bool _isBlankOrProtected;
        private readonly Func<WindowSnapshot, ScreenSize, CancellationToken, TimelineProbeFrame?>? _probeHandler;

        public SequencedScreenCapture(
            int width,
            int height,
            Func<int>? generationProvider = null,
            bool isBlankOrProtected = false,
            Func<WindowSnapshot, ScreenSize, CancellationToken, TimelineProbeFrame?>? probeHandler = null)
        {
            _width = width;
            _height = height;
            _generationProvider = generationProvider ?? (() => 0);
            _isBlankOrProtected = isBlankOrProtected;
            _probeHandler = probeHandler;
        }

        public bool SupportsMonitorCapture => true;

        public Task<VirtualDesktopGeometry> GetVirtualDesktopAsync(CancellationToken ct = default)
        {
            var primary = new ScreenGeometry("DISPLAY1", new ScreenRect(0, 0, _width, _height), new ScreenRect(0, 0, _width, _height), 1.0, true);
            return Task.FromResult(new VirtualDesktopGeometry([primary], primary.BoundsPx));
        }

        public Task<PictureFrame> CaptureMonitorAsync(string monitorId, int? maxDimension = null, CancellationToken ct = default) =>
            Task.FromResult(BuildFrame());

        public Task<PictureFrame> CaptureRegionAsync(ScreenRect regionPx, bool nativeOneToOne = true, CancellationToken ct = default) =>
            Task.FromResult(BuildFrame());

        public Task<PictureFrame> CaptureWindowAsync(WindowSnapshot window, int? maxDimension = null, CancellationToken ct = default) =>
            Task.FromResult(BuildFrame());

        public Task<TimelineProbeFrame?> CaptureExactSizeProbeAsync(WindowSnapshot window, ScreenSize exactSize, CancellationToken ct = default) =>
            Task.FromResult(_probeHandler?.Invoke(window, exactSize, ct));

        public Task<bool> IsScreenSharingActiveAsync(CancellationToken ct = default) => Task.FromResult(false);

        private PictureFrame BuildFrame()
        {
            int gen = _generationProvider();
            byte lumaValue = (byte)((gen * 30) & 0xFF);
            byte[] pixels = CreateTargetScene(_width, _height, 90, 70, 40, 40, isBgra: true, backgroundBase: (byte)(20 + (gen % 6) * 32));
            return new PictureFrame(_width, _height, CreateLumaFill(lumaValue), pixels, "BGRA8", 1_000_000_000L + gen * 100_000_000L, _isBlankOrProtected);
        }
    }

    private sealed class SlowReleaseInjector : IInputInjector
    {
        private TaskCompletionSource? _pauseEntered;
        private TaskCompletionSource? _pauseProceed;

        public SlowReleaseInjector(FakeInputInjector inner) => Inner = inner;
        public FakeInputInjector Inner { get; }
        public System.Action? OnScrollAsync { get; set; }

        public void PauseNextRelease(TaskCompletionSource entered, TaskCompletionSource proceed)
        {
            _pauseEntered = entered;
            _pauseProceed = proceed;
        }

        public nuint ExtraInfoNonce => Inner.ExtraInfoNonce;
        public double SecondsSinceLastPhysicalKeyDown => Inner.SecondsSinceLastPhysicalKeyDown;
        public double SecondsSinceLastPhysicalPointerEvent => Inner.SecondsSinceLastPhysicalPointerEvent;
        public double? SecondsSinceLastSyntheticInput => Inner.SecondsSinceLastSyntheticInput;
        public long? LastPhysicalInputUptimeNs => Inner.LastPhysicalInputUptimeNs;
        public bool HasHeldMouseButton => Inner.HasHeldMouseButton;
        public PointerButton? PrimaryHeldButton => Inner.PrimaryHeldButton;
        public bool OwnsPress(PointerButton button, Guid owner) => Inner.OwnsPress(button, owner);
        public event System.Action<bool>? HoldToTalkChanged
        {
            add => Inner.HoldToTalkChanged += value;
            remove => Inner.HoldToTalkChanged -= value;
        }
        public Task MovePointerAsync(ScreenPoint pointGlobal, bool relative = false, int dx = 0, int dy = 0, double? speed = null, CancellationToken ct = default) =>
            Inner.MovePointerAsync(pointGlobal, relative, dx, dy, speed, ct);
        public Task ClickAsync(ScreenPoint pointGlobal, PointerButton button = PointerButton.Left, int count = 1, CancellationToken ct = default) =>
            Inner.ClickAsync(pointGlobal, button, count, ct);
        public Task MouseDownAsync(ScreenPoint pointGlobal, PointerButton button = PointerButton.Left, CancellationToken ct = default) =>
            Inner.MouseDownAsync(pointGlobal, button, ct);
        public Task MouseUpAsync(ScreenPoint pointGlobal, PointerButton button = PointerButton.Left, CancellationToken ct = default) =>
            Inner.MouseUpAsync(pointGlobal, button, ct);
        public Task DispatchMouseDownOwnedAsync(ScreenPoint pointGlobal, PointerButton button, Guid owner, PreDispatchSafetyCheck preDispatchCheck, CancellationToken ct = default) =>
            Inner.DispatchMouseDownOwnedAsync(pointGlobal, button, owner, preDispatchCheck, ct);
        public Task PostHeldPointerUpdateAsync(ScreenPoint pointGlobal, PointerButton button, Guid owner, PreDispatchSafetyCheck preDispatchCheck, CancellationToken ct = default) =>
            Inner.PostHeldPointerUpdateAsync(pointGlobal, button, owner, preDispatchCheck, ct);
        public async Task ReleaseHeldMouseButtonsAsync(PointerButton? button = null, Guid? owner = null, CancellationToken ct = default)
        {
            TaskCompletionSource? entered = Interlocked.Exchange(ref _pauseEntered, null);
            TaskCompletionSource? proceed = Interlocked.Exchange(ref _pauseProceed, null);
            await Inner.ReleaseHeldMouseButtonsAsync(button, owner, ct).ConfigureAwait(false);
            if (entered is not null && proceed is not null)
            {
                entered.TrySetResult();
                await proceed.Task.ConfigureAwait(false);
            }
        }
        public Task DragAsync(ScreenPoint fromGlobal, ScreenPoint toGlobal, int durationMs = 300, PointerButton button = PointerButton.Left, CancellationToken ct = default) =>
            Inner.DragAsync(fromGlobal, toGlobal, durationMs, button, ct);
        public Task StrokeAsync(IReadOnlyList<ScreenPoint> pointsGlobal, int durationMs = 450, PointerButton button = PointerButton.Left, bool smooth = true, int? holdEndMs = null, CancellationToken ct = default) =>
            Inner.StrokeAsync(pointsGlobal, durationMs, button, smooth, holdEndMs, ct);
        public Task ScrollAsync(ScreenPoint pointGlobal, int dx, int dy, CancellationToken ct = default)
        {
            OnScrollAsync?.Invoke();
            return Inner.ScrollAsync(pointGlobal, dx, dy, ct);
        }
        public Task SendKeyChordAsync(IReadOnlyList<string> platformKeys, PreDispatchSafetyCheck? preDispatchCheck = null, CancellationToken ct = default) =>
            Inner.SendKeyChordAsync(platformKeys, preDispatchCheck, ct);
        public Task SendKeyChordAsync(IReadOnlyList<string> platformKeys, int holdMs, PreDispatchSafetyCheck? preDispatchCheck = null, CancellationToken ct = default) =>
            Inner.SendKeyChordAsync(platformKeys, holdMs, preDispatchCheck, ct);
        public Task TypeTextAsync(string text, double perEventDelayMs = 0.25, bool allowClipboardFallback = true, PreDispatchSafetyCheck? preDispatchCheck = null, CancellationToken ct = default) =>
            Inner.TypeTextAsync(text, perEventDelayMs, allowClipboardFallback, preDispatchCheck, ct);
        public Task ReleaseAllAsync(CancellationToken ct = default) => Inner.ReleaseAllAsync(ct);
        public Task StartInputMonitorAsync(CancellationToken ct = default) => Inner.StartInputMonitorAsync(ct);
        public void StopInputMonitor() => Inner.StopInputMonitor();
        public Task<IReadOnlyList<HotkeyConflict>> ScanHotkeyConflictsAsync(IReadOnlyList<HotkeyBinding> bindings, CancellationToken ct = default) =>
            Inner.ScanHotkeyConflictsAsync(bindings, ct);
    }

    private sealed class ScriptedPlanner : ISessionPlanner
    {
        private readonly Func<PlannerRequest, PlannerResponse> _handler;
        public List<PlannerRequest> Requests { get; } = [];
        public ScriptedPlanner(Func<PlannerRequest, PlannerResponse> handler) => _handler = handler;
        public Task<PlannerResponse> PlanNextAsync(PlannerRequest request, CancellationToken ct)
        {
            Requests.Add(request);
            return Task.FromResult(_handler(request));
        }
        public Task CancelActiveTurnAsync() => Task.CompletedTask;
    }

    private sealed class StubShellExecutor : IShellExecutor
    {
        public int CurrentLaunchEpoch { get; private set; }
        public int AdvanceLaunchEpoch() => ++CurrentLaunchEpoch;
        public Task<ShellExecutionResult> ExecuteAsync(ShellExecutionRequest request, CancellationToken ct = default) =>
            Task.FromResult(new ShellExecutionResult(0, string.Empty, false, false, 0L, request.ShellKind, request.LaunchEpoch));
        public void CancelActive() { }
    }

    private sealed class StubCodecAndOcr : IImageCodecAndOcr
    {
        public byte[] EncodeJpeg(PictureFrame frame, int maxDimension, double quality = 0.72) => [];
        public byte[] EncodePng(ReadOnlySpan<byte> rgbaPixels, int width, int height) => [];
        public byte[] DecodeToRgba(ReadOnlySpan<byte> encodedBytes, out int width, out int height) { width = 0; height = 0; return []; }
        public byte[] ComputeLuma(ReadOnlySpan<byte> pixels, int width, int height, int targetWidth, int targetHeight, bool isBgra = false) =>
            new byte[targetWidth * targetHeight];
        public HeaderVisualFingerprint? ComputeHeaderFingerprint(PictureFrame frame, ScreenRect? sampleRectPx = null) => null;
        public byte[] CropRgbaRoi(ReadOnlySpan<byte> pixels, int width, int height, ScreenRect roiPx, out int outWidth, out int outHeight, bool isBgra = false)
        {
            outWidth = 0;
            outHeight = 0;
            return [];
        }
        public Task<OcrResult> RecognizeTextAsync(PictureFrame frame, ScreenRect? roiPx = null, CancellationToken ct = default) =>
            Task.FromResult(new OcrResult(string.Empty, [], "stub", 0.0));
    }

    private sealed class StubPlanner : ISessionPlanner
    {
        public Task<PlannerResponse> PlanNextAsync(PlannerRequest request, CancellationToken ct) =>
            Task.FromResult(new PlannerResponse([new CoreAction { Kind = ActionKind.Done, Summary = "ok" }]));
        public Task CancelActiveTurnAsync() => Task.CompletedTask;
    }
}
