using AirCue.Core.Domain;
using AirCue.Core.Engine;
using AirCue.Core.Interfaces;
using AirCue.Core.Interop;
using CoreAction = AirCue.Core.Domain.Action;

namespace AirCue.Core.Tests;

/// <summary>
/// Engine tests covering <see cref="ActionBatch"/> (pre-step re-verification &amp; Confirm ban),
/// <see cref="ProgressGuard"/> (L1-&gt;L2 escalation &amp; phase-boundary lock fallback),
/// <see cref="ActionFeedback"/>, <see cref="ClickTiming"/>, and workspace/accessibility fakes.
/// </summary>
public sealed class EngineAndActionBatchTests
{
    [Fact]
    public void ActionBatchForbidsConfirmBannedKindsAndOversizedBatches()
    {
        Observation frame = SyntheticFrameBuilder.CreateObservation();
        var click = new CoreAction { Kind = ActionKind.Click, X = 120, Y = 140 };
        var confirm = new CoreAction { Kind = ActionKind.Confirm, X = 120, Y = 140, Ms = 500 };
        var text = new CoreAction { Kind = ActionKind.Text, Text = "hello" };
        var wait = new CoreAction { Kind = ActionKind.Wait, Ms = 200 };
        var enter = new CoreAction { Kind = ActionKind.Key, Keys = ["RETURN"] };
        var closeKey = new CoreAction { Kind = ActionKind.Key, Keys = ["CTRL", "W"] };

        Assert.Null(ActionBatch.TryCreate([click], frame, gateGeneration: 1));
        Assert.Null(ActionBatch.TryCreate([click, confirm], frame, gateGeneration: 1));
        Assert.Null(ActionBatch.TryCreate([confirm, text], frame, gateGeneration: 1));
        Assert.Null(ActionBatch.TryCreate([click, closeKey], frame, gateGeneration: 1));
        Assert.Null(ActionBatch.TryCreate([click, wait, text, enter, enter], frame, gateGeneration: 1));

        ActionBatch? valid = ActionBatch.TryCreate([click, wait, text], frame, gateGeneration: 1);
        Assert.NotNull(valid);
        Assert.Equal(2, valid.RemainingCount);

        // Unchanged click without Wait immediately invalidates remaining batch steps.
        ActionBatch? singleTail = ActionBatch.TryCreate([click, text], frame, gateGeneration: 1);
        Assert.NotNull(singleTail);
        singleTail.Observed(new ActionFeedbackResult(frame, ActionFeedbackEvidence.Unchanged, 1, 0.0, ActionKind.Click), click);
        Assert.True(singleTail.IsEmpty);
    }

    [LiveCoreFact]
    public void LiveActionBatchNextVerifiedReRunsReviewAndChecksFreshWindow()
    {
        Observation frame = SyntheticFrameBuilder.CreateObservation();
        var freshWindow = new WindowSnapshot(
            ProcessId: frame.ProcessId,
            WindowHandle: frame.WindowId,
            AppId: frame.BundleOrAppId,
            ExecutablePath: @"C:\Windows\System32\notepad.exe",
            AppName: frame.AppName,
            Title: frame.Accessibility.WindowTitle,
            BoundsPx: frame.Bounds,
            ExtendedFrameBoundsPx: frame.Bounds,
            IsForeground: true);

        var click = new CoreAction { Kind = ActionKind.Click, X = 120, Y = 140 };
        var enter = new CoreAction { Kind = ActionKind.Key, Keys = ["CMD", "A"] };
        ActionBatch? batch = ActionBatch.TryCreate([click, enter], frame, gateGeneration: 7);
        Assert.NotNull(batch);

        batch.Observed(new ActionFeedbackResult(frame, ActionFeedbackEvidence.Focus, 1, 0.05, ActionKind.Click), click);

        var ffi = new CoreFfiClient(PlatformMode.Windows);
        var policy = new FakePlatformPolicy();

        // Gate generation mismatch aborts immediately.
        BatchStepResult badGen = batch.NextVerified(frame, freshWindow, ffi, policy, currentGateGeneration: 8);
        Assert.False(badGen.Approved);
        Assert.NotNull(badGen.AbortReason);

        // Matching gate generation translates CMD+A -> CTRL+A and passes Rust review.
        ActionBatch? batch2 = ActionBatch.TryCreate([click, enter], frame, gateGeneration: 7);
        Assert.NotNull(batch2);
        batch2.Observed(new ActionFeedbackResult(frame, ActionFeedbackEvidence.Focus, 1, 0.05, ActionKind.Click), click);

        BatchStepResult approved = batch2.NextVerified(frame, freshWindow, ffi, policy, currentGateGeneration: 7);
        Assert.True(approved.Approved, approved.AbortReason);
        Assert.Equal(new[] { "CTRL", "A" }, approved.Action!.Keys);
        Assert.Equal(ReviewDecision.Allow, approved.Review!.Decision);

        // Changed window handle invalidates batch before dispatch.
        ActionBatch? batch3 = ActionBatch.TryCreate([click, enter], frame, gateGeneration: 7);
        Assert.NotNull(batch3);
        batch3.Observed(new ActionFeedbackResult(frame, ActionFeedbackEvidence.Focus, 1, 0.05, ActionKind.Click), click);
        BatchStepResult moved = batch3.NextVerified(frame, freshWindow with { WindowHandle = 9999 }, ffi, policy, currentGateGeneration: 7);
        Assert.False(moved.Approved);
        Assert.True(batch3.IsEmpty);
    }

    [Fact]
    public void ProgressGuardEscalatesL1ToL2AndHonorsPhaseBoundaryFallbackLock()
    {
        var guard = new ProgressGuard();
        Observation frameA = SyntheticFrameBuilder.CreateObservation(windowId: 1001, windowTitle: "Page A");
        Observation frameB = SyntheticFrameBuilder.CreateObservation(windowId: 1002, windowTitle: "Page B");

        Assert.Equal(0, guard.CurrentModelStage);

        // Detail request escalates L1 -> L2.
        Assert.Equal(1, guard.EvaluateModelStage(maxStage: 1, autoEscalate: true, needsEvidence: false, needsDetail: true, rejectedCount: 0, practiceMode: false, groundingHasPlanned: true, out string detailReason));
        Assert.Equal("detail", detailReason);
        guard.ResetForModelEscalation(1);
        Assert.Equal(1, guard.CurrentModelStage);

        // Major phase boundary enables fallback ONLY when lock is off.
        Assert.True(guard.RecordPhaseBoundary(frameA, frameB, ActionFeedbackEvidence.Window));
        guard.SetPhaseBoundaryLock(true);
        Assert.Equal(1, guard.EvaluateModelStage(maxStage: 1, autoEscalate: true, needsEvidence: false, needsDetail: false, rejectedCount: 0, practiceMode: false, groundingHasPlanned: true, out string lockedReason));
        Assert.Equal("stay", lockedReason);

        Assert.True(guard.RecordPhaseBoundary(frameA, frameB, ActionFeedbackEvidence.Title));
        guard.SetPhaseBoundaryLock(false);
        Assert.Equal(0, guard.EvaluateModelStage(maxStage: 1, autoEscalate: true, needsEvidence: false, needsDetail: false, rejectedCount: 0, practiceMode: false, groundingHasPlanned: true, out string fallbackReason));
        Assert.Equal("progress", fallbackReason);

        // Duplicate text and delete actions fail fast in BeforeAction.
        var typeAct = new CoreAction { Kind = ActionKind.Text, Text = "hello" };
        guard.BeforeAction(typeAct, frameA);
        Assert.Throws<DiveError>(() => guard.BeforeAction(typeAct, frameA));

        // Shell exit code 0 resets ineffective count; 5 failures throw DiveError.
        for (int i = 0; i < 4; i++)
        {
            Assert.False(guard.RecordShell(1));
        }
        Assert.True(guard.RecordShell(0));
        Assert.Equal(0, guard.Ineffective);

        for (int i = 0; i < 4; i++)
        {
            Assert.False(guard.RecordShell(1));
        }
        Assert.Throws<DiveError>(() => guard.RecordShell(1));

        // Blocked repeat escalation tracks FirstIntercept -> RepeatedIntercept -> Exhausted.
        guard.Reset();
        var click = new CoreAction { Kind = ActionKind.Click, X = 100, Y = 100 };
        Assert.Equal(BlockedRepeatVerdictKind.FirstIntercept, guard.RecordBlockedRepeat(click, frameA, maxConsecutiveLimit: 3).Kind);
        Assert.Equal(BlockedRepeatVerdictKind.RepeatedIntercept, guard.RecordBlockedRepeat(click, frameA, maxConsecutiveLimit: 3).Kind);
        Assert.Equal(BlockedRepeatVerdictKind.Exhausted, guard.RecordBlockedRepeat(click, frameA, maxConsecutiveLimit: 3).Kind);
    }

    [Fact]
    public void ClickTimingAndActionFeedbackHelpersWorkAsExpected()
    {
        var timing = new ClickTiming();
        var click = new CoreAction { Kind = ActionKind.Click, X = 10, Y = 10 };
        timing.RecordReleaseWait(ActionKind.Click, 95);
        Assert.Equal(95, timing.TakeReleaseWaitMs(click));
        Assert.Equal(0, timing.TakeReleaseWaitMs(click));

        Assert.True(ActionFeedback.CanAdvanceImmediately(ActionFeedbackEvidence.Window, ActionKind.Click));
        Assert.False(ActionFeedback.CanAdvanceImmediately(ActionFeedbackEvidence.Controls, ActionKind.Scroll));
        Assert.False(string.IsNullOrWhiteSpace(ActionFeedback.GetSummary(ActionFeedbackEvidence.FocusReady)));

        Observation frame = SyntheticFrameBuilder.CreateObservation();
        var unchanged = new ActionFeedbackResult(frame, ActionFeedbackEvidence.Unchanged, 1, 0.0, ActionKind.Click);
        ActionFeedbackResult upgraded = ActionFeedback.UpgradeToFocusReady(unchanged);
        Assert.Equal(ActionFeedbackEvidence.FocusReady, upgraded.Evidence);
        Assert.Contains("text", ActionFeedback.GetPlannerHint(upgraded)!, StringComparison.Ordinal);

        ScreenRect viewport = ActionFeedback.GetViewport(frame);
        Assert.False(viewport.IsEmpty);
    }

    [Fact]
    public void TargetRefreshBudgetAllowsFourRetriesAndResetsOnlyOnMutatingActions()
    {
        var budget = new TargetRefreshBudget();
        Assert.True(budget.Retry());
        Assert.True(budget.Retry());
        Assert.True(budget.Retry());
        Assert.True(budget.Retry());
        Assert.Equal(4, budget.Misses);
        Assert.False(budget.Retry());
        Assert.Equal(5, budget.Misses);

        budget.Dispatched(new CoreAction { Kind = ActionKind.Wait, Ms = 100 });
        budget.Dispatched(new CoreAction { Kind = ActionKind.Inspect, X = 10, Y = 10 });
        budget.Dispatched(new CoreAction { Kind = ActionKind.Move, X = 20, Y = 20 });
        budget.Dispatched(new CoreAction { Kind = ActionKind.Annotate, X = 10, Y = 10 });
        Assert.Equal(5, budget.Misses);

        budget.Dispatched(new CoreAction { Kind = ActionKind.Click, X = 10, Y = 10 });
        Assert.Equal(0, budget.Misses);

        Assert.True(budget.Retry());
        budget.Reset();
        Assert.Equal(0, budget.Misses);
    }

    [Fact]
    public void ActionPropertiesClassifyPointsEffectsTapsAndSymbols()
    {
        var visualTap = new CoreAction { Kind = ActionKind.Click, X = 120, Y = 240 };
        Assert.True(visualTap.IsVisualTap);
        Assert.True(visualTap.HasEffect);
        Assert.Equal(new UnitPoint(120, 240), visualTap.Point);

        var rightClick = visualTap with { Button = "right" };
        Assert.False(rightClick.IsVisualTap);

        var relativeMove = new CoreAction { Kind = ActionKind.Move, Relative = true, Dx = 10, Dy = -5, X = 100, Y = 100 };
        Assert.Null(relativeMove.Point);
        Assert.False(relativeMove.HasEffect);

        var stroke = new CoreAction
        {
            Kind = ActionKind.Stroke,
            Points = [new UnitPoint(10, 20), new UnitPoint(50, 60), new UnitPoint(90, 100)],
        };
        Assert.Equal(new UnitPoint(10, 20), stroke.Point);
        Assert.Equal(new UnitPoint(90, 100), stroke.EndPoint);
        Assert.True(stroke.HasEffect);

        var closeTab = new CoreAction { Kind = ActionKind.Close, CloseTargetRaw = "  TAB  " };
        Assert.Equal(CloseTarget.Tab, closeTab.CloseTargetValue);
        Assert.Null((new CoreAction { Kind = ActionKind.Click, CloseTargetRaw = "tab" }).CloseTargetValue);

        Assert.True((new CoreAction { Kind = ActionKind.Annotate }).IsAnnotation);
        Assert.True((new CoreAction { Kind = ActionKind.ClearAnnotations }).IsAnnotation);

        foreach (ActionKind kind in Enum.GetValues<ActionKind>())
        {
            string symbol = new CoreAction { Kind = kind }.Symbol;
            Assert.NotEqual("circle", symbol);
            Assert.False(string.IsNullOrWhiteSpace(symbol));
        }
    }

    [Fact]
    public void ProgressStateStepKeyAndTargetMovedMaintainContracts()
    {
        ProgressState initial = ProgressState.Initial;
        Assert.Equal(ProgressPhase.Idle, initial.Phase);
        Assert.Equal(0, initial.Step);
        Assert.Equal(0, initial.ActualClickCount);
        Assert.Equal(0, initial.BlockedRepeatCount);
        Assert.Equal(0, initial.ConsecutiveBlockedRepeats);
        Assert.Null(initial.DeadZoneSummary);

        var verdict = new BlockedRepeatVerdict(BlockedRepeatVerdictKind.PingPongDetected, ActualClicks: 2, BlockedRepeats: 3);
        Assert.Equal(BlockedRepeatVerdictKind.PingPongDetected, verdict.Kind);
        Assert.Equal(2, verdict.ActualClicks);
        Assert.Equal(3, verdict.BlockedRepeats);

        Guid attempt = Guid.NewGuid();
        var now = new DateTimeOffset(2026, 12, 28, 9, 0, 0, TimeSpan.Zero);
        StepKey k1 = StepKey.Create(attempt, 1, now);
        StepKey k2 = StepKey.Create(attempt, 1, now);
        Assert.Equal(attempt, k1.Attempt);
        Assert.Equal(1, k1.Step);
        Assert.NotEqual(k1.Token, k2.Token);

        TargetMovedException before = TargetMovedException.BeforeDispatch();
        Assert.Equal(TargetMovedKind.BeforeDispatch, before.Kind);
        Assert.Equal("target", before.Diagnostic);

        TargetMovedException hit = TargetMovedException.HitChanged("AXButton→AXGroup rect");
        Assert.Equal(TargetMovedKind.HitChanged, hit.Kind);
        Assert.Equal("AXButton→AXGroup rect", hit.Diagnostic);
    }

    [Fact]
    public void ObservationWithoutElementNumbersClearsOnlyItems()
    {
        var item = new AccessibilityItem(1, ControlRole.Button, "OK", new ScreenRect(10, 10, 40, 24), CanPress: true);
        Observation obs = SyntheticFrameBuilder.CreateObservation(
            accessibility: new AccessibilityContext("Title", null, [item], ControlRole.Button, Secure: false, FocusedFrame: null));

        Observation stripped = obs.WithoutElementNumbers();
        Assert.Single(obs.Accessibility.Items);
        Assert.Empty(stripped.Accessibility.Items);
        Assert.Equal(obs.WindowId, stripped.WindowId);
        Assert.Equal(obs.Accessibility.WindowTitle, stripped.Accessibility.WindowTitle);
    }

    [Fact]
    public async Task WorkspaceAndAccessibilityFakesEnforceSelfWindowAndPasswordGuards()
    {
        var workspace = new FakeAppWorkspace();
        var selfWindow = new WindowSnapshot(
            ProcessId: workspace.SelfProcessId,
            WindowHandle: 123,
            AppId: "AirCue.App.exe",
            ExecutablePath: @"C:\AirCue\AirCue.App.exe",
            AppName: "AirCue",
            Title: "AirCue",
            BoundsPx: new ScreenRect(0, 0, 400, 300),
            ExtendedFrameBoundsPx: ScreenRect.Empty);

        Assert.True(workspace.IsSelfWindow(selfWindow.ProcessId, selfWindow.WindowHandle));
        Assert.False(await workspace.ActivateWindowAsync(selfWindow));
        Assert.False(await workspace.CloseAsync(selfWindow, CloseTarget.Window));
        Assert.True(workspace.InspectElevation(selfWindow.ProcessId, selfWindow.WindowHandle).IsSelfOrOwnedWindow);

        var ax = new FakeAccessibilityTree
        {
            NextHit = new AccessibilityItem(9, ControlRole.TextField, "Password", new ScreenRect(10, 10, 100, 24), CanPress: false, IsPassword: true),
        };
        AccessibilityItem? hit = await ax.HitTestAsync(selfWindow, new ScreenPoint(20, 20));
        Assert.NotNull(hit);
        Assert.True(hit.IsProtectedInput);
        Assert.Equal(string.Empty, hit.Label);
        Assert.Null(await ax.TryReadValueAsync(selfWindow, hit));
        Assert.False(await ax.TryInvokeAsync(selfWindow, hit));
    }

    [Fact]
    public async Task FakeNanoClockAdvancesDeterministically()
    {
        var clock = new FakeNanoClock(startUptimeNs: 5_000_000_000L);
        long startNs = clock.NowUptimeNs;
        DateTimeOffset startUtc = clock.UtcNow;

        await clock.DelayAsync(TimeSpan.FromMilliseconds(250));
        Assert.Equal(startNs + 250_000_000L, clock.NowUptimeNs);
        Assert.Equal(startUtc.AddMilliseconds(250), clock.UtcNow);
        Assert.Single(clock.RecordedDelays);
    }

    [Fact]
    public async Task AirCueSessionSteeringEscCancelProgressGuardAndActionBatchHitLookup()
    {
        // PAR-003: PhaseBoundaryPending must persist while PhaseBoundaryLocked blocks fallback.
        var pg = new ProgressGuard();
        pg.ResetForModelEscalation(newModelStage: 1);
        Observation beforeObs = SyntheticFrameBuilder.CreateObservation(
            accessibility: new AccessibilityContext("Doc A", new ScreenRect(0, 0, 1288, 728), [], ControlRole.TextField, Secure: false, FocusedFrame: null));
        Observation afterObs = SyntheticFrameBuilder.CreateObservation(
            accessibility: new AccessibilityContext("Doc B", new ScreenRect(0, 0, 1288, 728), [], ControlRole.TextField, Secure: false, FocusedFrame: null));
        Assert.True(pg.RecordPhaseBoundary(beforeObs, afterObs, ActionFeedbackEvidence.Title));
        pg.SetPhaseBoundaryLock(true);
        Assert.Equal(1, pg.EvaluateModelStage(1, true, false, false, 0, false, true, out string stayReason));
        Assert.Equal("stay", stayReason);
        Assert.True(pg.PhaseBoundaryPending);
        pg.SetPhaseBoundaryLock(false);
        Assert.Equal(0, pg.EvaluateModelStage(1, true, false, false, 0, false, true, out string fallbackReason));
        Assert.Equal("progress", fallbackReason);

        // PAR-005: ActionBatch resolves coordinate-only click role/label from frame items.
        var deleteBtn = new AccessibilityItem(5, ControlRole.Button, "永久删除", new ScreenRect(500, 300, 100, 40), CanPress: true);
        Observation batchFrame = SyntheticFrameBuilder.CreateObservation(
            accessibility: new AccessibilityContext("Files", new ScreenRect(0, 0, 1288, 728), [deleteBtn], ControlRole.List, Secure: false, FocusedFrame: null));
        var coordClick = new CoreAction { Kind = ActionKind.Click, X = 427, Y = 440 }; // ~ (550, 320)
        var wait = new CoreAction { Kind = ActionKind.Wait, Ms = 100 };
        Assert.Null(ActionBatch.TryCreate([coordClick, wait], batchFrame, gateGeneration: 1));

        // PAR-001: AirCueSession preserves CrossTurnLedger across non-discard stop/steer, resets on DisposeAsync.
        var clock = new FakeNanoClock();
        var workspace = new FakeAppWorkspace();
        var planner = new BlockingTestPlanner();
        await using (var session = new AirCueSession(
            new FakeScreenCapture(),
            new FakeAccessibilityTree(),
            new FakeInputInjector(),
            workspace,
            new FakeShellExecutor(),
            new FakeSecretVaultAndPaths(),
            new FakeImageCodecAndOcr(),
            new FakePlatformPolicy(),
            planner,
            preferences: new Preferences { MaxSteps = 1, AutoEscalate = false },
            ffiClient: new CoreFfiClient(PlatformMode.Windows),
            clock: clock))
        {
            Guid logicalId = Guid.NewGuid();
            string scope = CrossTurnLedger.BuildScopeKey(4242, "Chat", "draft-msg");
            session.Ledger.RecordSend(scope, logicalId, pid: 4242, windowId: 1001, summary: "sent");
            Assert.True(session.Ledger.HasDuplicateSend(scope, logicalId));

            await session.StopAsync("pause");
            await session.SteerFromLauncherAsync("继续发送");
            await session.HandleEscapeEmergencyStopAsync();
            Assert.True(session.Ledger.HasDuplicateSend(scope, logicalId));

            await session.DisposeAsync();
            Assert.False(session.Ledger.HasDuplicateSend(scope, logicalId));
        }
    }

    private sealed class FakeShellExecutor : IShellExecutor
    {
        public int CurrentLaunchEpoch => 0;
        public int AdvanceLaunchEpoch() => 1;
        public Task<ShellExecutionResult> ExecuteAsync(ShellExecutionRequest request, CancellationToken ct = default) =>
            Task.FromResult(new ShellExecutionResult(0, string.Empty, false, false, 0, request.ShellKind, request.LaunchEpoch));
        public void CancelActive() { }
    }

    private sealed class FakeImageCodecAndOcr : IImageCodecAndOcr
    {
        public byte[] EncodeJpeg(PictureFrame frame, int maxDimension, double quality = 0.72) => [0xFF, 0xD8, 0xFF, 0xD9];
        public byte[] EncodePng(ReadOnlySpan<byte> rgbaPixels, int width, int height) => [];
        public byte[] DecodeToRgba(ReadOnlySpan<byte> encodedBytes, out int width, out int height) { width = 0; height = 0; return []; }
        public byte[] ComputeLuma(ReadOnlySpan<byte> pixels, int width, int height, int targetWidth, int targetHeight, bool isBgra = false) => new byte[targetWidth * targetHeight];
        public HeaderVisualFingerprint? ComputeHeaderFingerprint(PictureFrame frame, ScreenRect? sampleRectPx = null) => null;
        public byte[] CropRgbaRoi(ReadOnlySpan<byte> pixels, int width, int height, ScreenRect roiPx, out int outWidth, out int outHeight, bool isBgra = false) { outWidth = 0; outHeight = 0; return []; }
        public Task<OcrResult> RecognizeTextAsync(PictureFrame frame, ScreenRect? roiPx = null, CancellationToken ct = default) => Task.FromResult(new OcrResult(string.Empty, [], "stub", 0.0));
    }

    private sealed class BlockingTestPlanner : ISessionPlanner
    {
        public Task<PlannerResponse> PlanNextAsync(PlannerRequest request, CancellationToken ct) =>
            Task.FromResult(new PlannerResponse([new CoreAction { Kind = ActionKind.Done, Summary = "ok" }], "stub"));
        public Task CancelActiveTurnAsync() => Task.CompletedTask;
    }
}
