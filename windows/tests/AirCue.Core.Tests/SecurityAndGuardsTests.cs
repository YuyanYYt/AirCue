using AirCue.Core.Domain;
using AirCue.Core.Engine;
using AirCue.Core.Interfaces;
using AirCue.Core.Interop;
using CoreAction = AirCue.Core.Domain.Action;

namespace AirCue.Core.Tests;

/// <summary>
/// Security and guard tests covering <see cref="DestructiveGuard"/> cascade &amp; immutable HardBlock,
/// <see cref="CrossTurnLedger"/> duplicate-send prevention &amp; R2 draft holds, <see cref="StepFence"/>,
/// password-control redaction, fail-closed states, and OS abstraction safety hooks.
/// </summary>
public sealed class SecurityAndGuardsTests
{
    [Fact]
    public void ReviewResultBlockedEnforcesHardBlockInvariant()
    {
        ReviewResult blocked = ReviewResult.Blocked("denied", reasonCode: "unit_block");
        Assert.Equal(ReviewDecision.Block, blocked.Decision);
        Assert.Equal(RiskLevel.High, blocked.Risk);
        Assert.Equal(RiskLevel.High, blocked.EffectiveRisk);
        Assert.True(blocked.HardBlock);
        Assert.True(blocked.IsHardBlocked);
        Assert.Equal("unit_block", blocked.ReasonCode);

        var contradictory = new ReviewResult { Decision = ReviewDecision.Allow, HardBlock = true };
        Assert.True(contradictory.IsHardBlocked);

        var blockWithoutFlag = new ReviewResult { Decision = ReviewDecision.Block, HardBlock = false };
        Assert.True(blockWithoutFlag.IsHardBlocked);
    }

    [Fact]
    public void DestructiveGuardUserConfirmedNeverOverridesHardBlockAndPreventsCascade()
    {
        var clock = new FakeNanoClock(startUptimeNs: 10_000_000_000L);
        var guard = new DestructiveGuard(clock);

        ReviewResult hardBlock = ReviewResult.Blocked("protected", reasonCode: "protected_process");
        Assert.Equal(ReviewDecision.Block, DestructiveGuard.EnforceImmutableHardBlock(hardBlock, userConfirmed: true));
        Assert.True(DestructiveGuard.EvaluateReviewVerdict(hardBlock, userConfirmed: true).IsHardBlocked);

        var confirmable = new ReviewResult { Decision = ReviewDecision.Confirm, Risk = RiskLevel.Medium, HardBlock = false };
        Assert.Equal(ReviewDecision.Confirm, DestructiveGuard.EnforceImmutableHardBlock(confirmable, userConfirmed: false));
        Assert.Equal(ReviewDecision.Allow, DestructiveGuard.EnforceImmutableHardBlock(confirmable, userConfirmed: true));

        var tab1 = new DestructiveSnapshot(4242, "msedge.exe", 1001, TabCount: 3, Title: "Tab 1", AppName: "Edge");
        var tab2 = new DestructiveSnapshot(4242, "msedge.exe", 1001, TabCount: 2, Title: "Tab 2", AppName: "Edge");

        // HardBlock close cannot be bypassed by userConfirmed=true.
        DestructiveDecision hbClose = guard.EvaluateClose(
            MenuIntent.CloseTab, tab1, named: false, utterance: "关闭全部标签页", voiceEpoch: 1,
            speechStartedUptimeNs: clock.NowUptimeNs, hardBlocked: true, userConfirmed: true);
        Assert.Equal(DestructiveDecisionKind.HardBlock, hbClose.Kind);

        // Verified close records receipt and blocks duplicate turn and 800ms causal cascade.
        guard.RecordClose(MenuIntent.CloseTab, tab1, verified: true, voiceEpoch: 1,
            speechStartedUptimeNs: clock.NowUptimeNs - 100_000_000L, completedUptimeNs: clock.NowUptimeNs);

        // Physical liveness first: same target still open permits retry.
        Assert.True(guard.EvaluateClose(MenuIntent.CloseTab, tab1, named: false, "关闭", voiceEpoch: 1,
            speechStartedUptimeNs: clock.NowUptimeNs + 100_000_000L).IsAllowed);

        // Same speech epoch with different newly exposed tab -> BlockDuplicateTurn.
        Assert.Equal(DestructiveDecisionKind.BlockDuplicateTurn,
            guard.EvaluateClose(MenuIntent.CloseTab, tab2, named: false, "关闭", voiceEpoch: 1,
                speechStartedUptimeNs: clock.NowUptimeNs + 1_000_000_000L).Kind);

        // New epoch inside 800ms causal reaction window -> BlockCausalCascade.
        Assert.Equal(DestructiveDecisionKind.BlockCausalCascade,
            guard.EvaluateClose(MenuIntent.CloseTab, tab2, named: false, "关闭", voiceEpoch: 2,
                speechStartedUptimeNs: clock.NowUptimeNs + 500_000_000L).Kind);

        // After 800ms reaction window -> Allow.
        Assert.True(guard.EvaluateClose(MenuIntent.CloseTab, tab2, named: false, "关闭", voiceEpoch: 2,
            speechStartedUptimeNs: clock.NowUptimeNs + DestructiveGuard.CausalReactionWindowNs + 1).IsAllowed);

        // Item delete non-override & cancel-button exclusion.
        var deleteKey = new CoreAction { Kind = ActionKind.Key, Keys = ["DELETE"] };
        Assert.True(DestructiveGuard.IsItemDeleteAction(deleteKey, "AXList"));
        Assert.False(DestructiveGuard.IsItemDeleteAction(deleteKey, "AXTextField"));
        Assert.False(DestructiveGuard.IsItemDeleteAction(new CoreAction { Kind = ActionKind.Click }, "AXList", "取消删除"));
        Assert.Equal(DestructiveDecisionKind.HardBlock,
            DestructiveGuard.EvaluateItemDelete(deleteKey, "AXList", "", itemDeletesCompleted: 0, "删除", hardBlocked: true, userConfirmed: true).Kind);
        Assert.Equal(DestructiveDecisionKind.BlockDuplicateTurn,
            DestructiveGuard.EvaluateItemDelete(deleteKey, "AXList", "", itemDeletesCompleted: 1, "删除", hardBlocked: false, userConfirmed: false).Kind);

        // Stutter folding ignores quoted segments.
        Assert.Equal("关掉", DestructiveGuard.CollapseStutteredVerbs("关掉，呃，关掉"));
        Assert.Equal("删除“删除”", DestructiveGuard.CollapseStutteredVerbs("删除“删除”"));

        Assert.NotNull(guard.SummaryForModel(clock.UtcNow.AddSeconds(10)));
        Assert.Null(guard.SummaryForModel(clock.UtcNow.AddSeconds(21)));
    }

    [Fact]
    public void CrossTurnLedgerPreventsDuplicateSendsAndEnforcesR2DraftHolds()
    {
        var clock = new FakeNanoClock();
        var ledger = new CrossTurnLedger(clock);
        Guid taskId = Guid.NewGuid();
        string scope = CrossTurnLedger.BuildScopeKey(4242, "Chat - Alice", "hello");

        byte[] luma = new byte[32 * 12];
        Array.Fill(luma, (byte)200);
        var headerA = new HeaderVisualFingerprint(32, 12, luma, new ScreenRect(0, 0, 320, 48));
        byte[] lumaDifferent = (byte[])luma.Clone();
        for (int i = 0; i < 12; i++) lumaDifferent[i + 5] = 30;
        var headerB = new HeaderVisualFingerprint(32, 12, lumaDifferent, new ScreenRect(0, 0, 320, 48));

        TurnLedgerEntry draft = ledger.RecordDraftTyped(
            taskId, 4242, 1001, "Chat - Alice", "password: synth-pw-value",
            echoVerified: true, stepTyped: 2, headerFingerprint: headerA, summary: "draft", now: clock.UtcNow);
        Assert.DoesNotContain("synth-pw-value", draft.PendingDraft, StringComparison.Ordinal);
        Assert.True(ledger.HasBlockingDraft(taskId, 4242, 1001, clock.UtcNow));

        // Same step or mismatched header must NOT lift the hold.
        Assert.False(ledger.MarkPostDraftObserved(taskId, 4242, 1001, currentStep: 2, headerA, clock.UtcNow));
        Assert.False(ledger.MarkPostDraftObserved(taskId, 4242, 1001, currentStep: 3, headerB, clock.UtcNow));
        Assert.True(ledger.HasBlockingDraft(taskId, 4242, 1001, clock.UtcNow));

        // Strictly later step with matching header lifts the hold.
        Assert.True(ledger.MarkPostDraftObserved(taskId, 4242, 1001, currentStep: 3, headerA, clock.UtcNow));
        Assert.False(ledger.HasBlockingDraft(taskId, 4242, 1001, clock.UtcNow));

        // Duplicate send blocked within 90s TTL and allowed afterwards.
        Assert.False(ledger.HasDuplicateSend(scope, taskId, clock.UtcNow));
        ledger.RecordSend(scope, taskId, pid: 4242, windowId: 1001, summary: "sent", headerFingerprint: headerA, now: clock.UtcNow);
        Assert.True(ledger.HasDuplicateSend(scope, taskId, clock.UtcNow.AddSeconds(30)));
        Assert.False(ledger.HasDuplicateSend(scope, Guid.NewGuid(), clock.UtcNow.AddSeconds(30)));
        Assert.False(ledger.HasDuplicateSend(scope, taskId, clock.UtcNow.AddSeconds(90)));

        // Action replay guard obeys 45s TTL.
        ledger.RecordActionReplayKey("click:100,200", taskId, 4242, 1001, clock.UtcNow);
        Assert.True(ledger.IsStaleActionReplay("click:100,200", 4242, 1001, clock.UtcNow.AddSeconds(44)));
        Assert.False(ledger.IsStaleActionReplay("click:100,200", 4242, 1001, clock.UtcNow.AddSeconds(45)));

        // Opaque continuation cues and recipient swaps.
        Assert.True(OpaqueTaskContext.ShouldDiscard("换成给 Bob 发消息"));
        Assert.True(OpaqueTaskContext.IsSameTargetContinuation("已经点好了，发吧"));
        Assert.False(OpaqueTaskContext.IsMessagingInputGoal("给 Alice 发消息", metadataTarget: "搜索框"));
        Assert.True(OpaqueTaskContext.IsMessagingInputGoal("给 Alice 发消息"));
        Assert.True(OpaqueTaskContext.UserInteractedViaHardwareHid(clock.UtcNow.AddSeconds(-5), clock.UtcNow, secondsSinceKeyDown: () => 2.0, secondsSincePointer: () => 99.0));
        Assert.False(OpaqueTaskContext.UserInteractedViaHardwareHid(clock.UtcNow.AddSeconds(-5), clock.UtcNow, secondsSinceKeyDown: () => 10.0, secondsSincePointer: () => 10.0));
    }

    [Fact]
    public void StepFenceRejectsReplayAndStaleAuthorizations()
    {
        var fence = new StepFence();
        Guid attempt = Guid.NewGuid();
        var action = new CoreAction { Kind = ActionKind.Click, X = 10, Y = 20 };
        var now = new DateTimeOffset(2026, 12, 28, 9, 0, 0, TimeSpan.Zero);

        StepKey key1 = fence.Observe(attempt, 1, now);
        Assert.Equal(StepFencePhase.Waiting, fence.CurrentPhase);

        fence.Authorize(action, key1);
        Assert.Equal(StepFencePhase.Proposed, fence.CurrentPhase);

        fence.Consume(key1, action);
        Assert.Equal(StepFencePhase.Executing, fence.CurrentPhase);
        Assert.Throws<OperationCanceledException>(() => fence.Consume(key1, action));

        fence.Finish(key1);
        Assert.Equal(StepFencePhase.Completed, fence.CurrentPhase);

        StepKey key2 = fence.Observe(attempt, 2, now.AddSeconds(1));
        Assert.Throws<OperationCanceledException>(() => fence.Authorize(action, key1));
        fence.Invalidate(Guid.NewGuid());
        Assert.Equal(key2, fence.ActiveKey);
        fence.Invalidate(attempt);
        Assert.Equal(StepFencePhase.Idle, fence.CurrentPhase);
    }

    [Fact]
    public void ControlRoleMappingNeverLeaksPasswordControls()
    {
        Assert.Equal(ControlRole.SecureTextField, ControlRoleExtensions.FromUiaControlTypeId(50004, isPassword: true));
        Assert.Equal(ControlRole.SecureTextField, ControlRoleExtensions.FromUiaControlTypeId(50000, isPassword: true));
        Assert.Equal("AXSecureTextField", ControlRole.SecureTextField.ToCanonicalAxName());
        Assert.True(ControlRole.SecureTextField.IsProtectedInput());
        Assert.False(ControlRole.SecureTextField.IsEditableInput());
        Assert.True(ControlRole.TextField.IsEditableInput());
        Assert.True(ControlRole.Pane.IsOpaqueShellRole());

        var marker = AccessibilityItem.ProtectedInput(new ScreenPoint(250, 180));
        Assert.Equal(0, marker.Id);
        Assert.Equal(string.Empty, marker.Label);
        Assert.Equal(1.0, marker.Frame.Width, 6);
        Assert.Equal(1.0, marker.Frame.Height, 6);
        Assert.False(marker.CanPress);
        Assert.True(marker.IsProtectedInput);
        Assert.False(marker.IsEditableInput);
        Assert.Equal("AXSecureTextField", marker.CanonicalRoleName);
        Assert.False(marker.CorrespondsTo(marker));
        Assert.False(AccessibilityItem.ControlHydrated(marker, null, new ScreenPoint(250, 180)));
    }

    [Fact]
    public void AccessibilityItemHitComparisonAndDiffAvoidLeakingLabels()
    {
        var row = new AccessibilityItem(1, ControlRole.Row, "Inbox", new ScreenRect(10, 10, 300, 40), CanPress: true);
        var innerText = new AccessibilityItem(2, ControlRole.StaticText, "Inbox", new ScreenRect(20, 15, 100, 20), CanPress: false);
        var moved = row with { Frame = new ScreenRect(50, 10, 300, 40), Label = "Secret Subject" };

        Assert.True(row.CorrespondsTo(row));
        Assert.True(row.ContainsChildHit(innerText));
        Assert.True(AccessibilityItem.SameHit(row, innerText));
        Assert.False(row.CorrespondsTo(moved));

        string diff = AccessibilityItem.DescribeDiff(row, moved);
        Assert.Contains("rect", diff, StringComparison.Ordinal);
        Assert.Contains("label", diff, StringComparison.Ordinal);
        Assert.DoesNotContain("Secret Subject", diff, StringComparison.Ordinal);
        Assert.DoesNotContain("Inbox", diff, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData("12:34", true)]
    [InlineData("01:02:03.45", true)]
    [InlineData("01:23 / 04:56", true)]
    [InlineData("下午 3:05", true)]
    [InlineData("1m30s", true)]
    [InlineData("45秒", true)]
    [InlineData("2 + 2 = 4", false)]
    [InlineData("Send message", false)]
    public void AccessibilityReadoutLooksLikeTimerMatchesOnlyClocksAndDurations(string sample, bool expected)
    {
        Assert.Equal(expected, AccessibilityReadout.LooksLikeTimer(sample));
    }

    [Fact]
    public void ObservationFailsClosedForBlankProtectedOrSecureFrames()
    {
        Observation limited = SyntheticFrameBuilder.CreateObservation(limitedSharing: true);
        Assert.Throws<DiveError>(() => limited.RequireVisualContent());

        Observation blank = SyntheticFrameBuilder.CreateObservation(
            frame: SyntheticFrameBuilder.CreateStructuredFrame(isBlank: true));
        Assert.Throws<DiveError>(() => blank.RequireVisualContent());

        Observation blankWithControls = SyntheticFrameBuilder.CreateObservation(
            accessibility: new AccessibilityContext(
                WindowTitle: "Form",
                WindowFrame: new ScreenRect(0, 0, 1288, 728),
                Items: [new AccessibilityItem(1, ControlRole.Button, "OK", new ScreenRect(20, 20, 80, 32), CanPress: true)],
                FocusedRole: ControlRole.Button,
                Secure: false,
                FocusedFrame: null),
            frame: new PictureFrame(1288, 728, SyntheticFrameBuilder.CreateFlatLuma(0)));
        blankWithControls.RequireVisualContent();

        Observation secureObs = SyntheticFrameBuilder.CreateObservation(
            accessibility: new AccessibilityContext("Sign In", null, [], ControlRole.SecureTextField, Secure: true, FocusedFrame: null));
        Assert.False(secureObs.SameWindow(secureObs));
    }

    [Fact]
    public void ObservationCheckMismatchDetectsWindowTitleFocusAndElementChanges()
    {
        var item = new AccessibilityItem(3, ControlRole.Button, "Save", new ScreenRect(40, 40, 80, 30), CanPress: true);
        Observation baseline = SyntheticFrameBuilder.CreateObservation(
            accessibility: new AccessibilityContext(
                WindowTitle: "Doc A",
                WindowFrame: new ScreenRect(0, 0, 1288, 728),
                Items: [item],
                FocusedRole: ControlRole.TextField,
                Secure: false,
                FocusedFrame: new ScreenRect(100, 100, 200, 30)));

        Observation diffWindow = baseline with { WindowId = 9999 };
        Assert.Equal(Observation.MismatchKind.Window, baseline.CheckMismatch(diffWindow, new CoreAction { Kind = ActionKind.Wait, Ms = 10 }, afterReview: false));

        Observation diffTitle = baseline with { Accessibility = baseline.Accessibility with { WindowTitle = "Doc B" } };
        Assert.Equal(Observation.MismatchKind.Title, baseline.CheckMismatch(diffTitle, new CoreAction { Kind = ActionKind.Wait, Ms = 10 }, afterReview: false));

        Observation diffFocus = baseline with { Accessibility = baseline.Accessibility with { FocusedRole = ControlRole.Button } };
        Assert.Equal(Observation.MismatchKind.Focus, baseline.CheckMismatch(diffFocus, new CoreAction { Kind = ActionKind.Text, Text = "hi" }, afterReview: false));

        Observation missingItem = baseline with { Accessibility = baseline.Accessibility with { Items = [] } };
        Assert.Equal(Observation.MismatchKind.Element, baseline.CheckMismatch(missingItem, new CoreAction { Kind = ActionKind.ClickElement, Id = 3 }, afterReview: false));
    }

    [Fact]
    public void HeaderVisualFingerprintDetectsRecipientHeaderChange()
    {
        const int w = 32;
        const int h = 12;
        byte[] lumaA = new byte[w * h];
        byte[] lumaB = new byte[w * h];
        Array.Fill(lumaA, (byte)240);
        Array.Fill(lumaB, (byte)240);
        for (int i = 10; i < 18; i++)
        {
            lumaA[i] = 40;
            lumaB[i + 64] = 40;
        }

        var rect = new ScreenRect(0, 0, 320, 48);
        var fpA = new HeaderVisualFingerprint(w, h, lumaA, rect);
        var fpB = new HeaderVisualFingerprint(w, h, lumaB, rect);
        var fpWrongSize = new HeaderVisualFingerprint(16, 12, new byte[16 * 12], rect);

        Assert.True(fpA.Matches(fpA));
        Assert.False(fpA.Matches(fpB));
        Assert.False(fpA.Matches(fpWrongSize));
    }

    [Fact]
    public void TurnLedgerEntryEnforcesR2DraftVerificationAndTtlExpiry()
    {
        var clock = new FakeNanoClock();
        string scope = TurnLedgerEntry.BuildScopeKey(4242, "Chat - Alice", "hello");
        Assert.StartsWith("4242|Chat - Alice|", scope, StringComparison.Ordinal);
        Assert.DoesNotContain("hello", scope, StringComparison.Ordinal);
        Assert.Equal(scope, TurnLedgerEntry.BuildScopeKey(4242, "Chat - Alice", "hello"));

        var unverified = new TurnLedgerEntry(
            LogicalTaskId: Guid.NewGuid(),
            ProcessId: 4242,
            WindowId: 1001,
            ScopeKey: scope,
            Summary: "Send greeting",
            PendingDraft: "hello",
            EchoVerified: false,
            Sent: false,
            CreatedAt: clock.UtcNow,
            ExpiresAt: clock.UtcNow.Add(TurnLedgerEntry.DefaultTtl),
            StepTyped: 2,
            ObservedPostDraftStep: null);

        Assert.True(unverified.BlocksSend);
        Assert.True((unverified with { EchoVerified = true, ObservedPostDraftStep = null }).BlocksSend);
        Assert.True((unverified with { EchoVerified = false, ObservedPostDraftStep = 3 }).BlocksSend);
        Assert.False((unverified with { EchoVerified = true, ObservedPostDraftStep = 3 }).BlocksSend);

        Assert.False(unverified.IsExpired(clock.UtcNow.AddSeconds(89)));
        Assert.True(unverified.IsExpired(clock.UtcNow.AddSeconds(90)));
        Assert.False(VisualCaretState.None().HasCaret);
    }

    [Fact]
    public void SecureDesktopStatusFailClosedDefaultsToSecure()
    {
        SecureDesktopStatus status = SecureDesktopStatus.FailClosed("OpenInputDesktop returned NULL");
        Assert.True(status.IsSecure);
        Assert.Equal(string.Empty, status.DesktopName);
    }

    [Fact]
    public async Task InputInjectorReChecksSafetyBeforeEveryUnicodeSegment()
    {
        var injector = new FakeInputInjector();
        Assert.NotEqual((nuint)0, injector.ExtraInfoNonce);

        int checks = 0;
        await injector.TypeTextAsync(
            "ABCDEFGHIJKL",
            preDispatchCheck: _ =>
            {
                checks++;
                return ValueTask.FromResult(checks < 3);
            });

        Assert.Equal(3, checks);
        Assert.Equal(3, injector.PreDispatchCheckCalls);
        Assert.Equal(new[] { "ABCD", "EFGH" }, injector.TypedSegments);
    }

    [Fact]
    public void AudioCaptureGuardRespectsHoldoffBargeInLockAndPurge()
    {
        var audio = new FakeAudioCaptureAndGuard
        {
            SecondsSincePhysicalKeyDown = 0.5,
            BufferedBytes = 4096,
        };

        Assert.Equal(1.25, IAudioCaptureAndGuard.DefaultTypingHoldoffSeconds, 6);
        Assert.Equal(AudioIntakeSuppressionReason.PhysicalTyping, audio.EvaluateSuppression(speechActive: false));
        Assert.Equal(AudioIntakeSuppressionReason.None, audio.EvaluateSuppression(speechActive: true));

        audio.IsScreenLocked = true;
        Assert.Equal(AudioIntakeSuppressionReason.ScreenLocked, audio.EvaluateSuppression(speechActive: true));

        audio.PurgeBufferedAudio();
        Assert.Equal(0, audio.BufferedBytes);
        Assert.Equal(1, audio.PurgeCallCount);
    }

    [Fact]
    public async Task SecretVaultWebRtcAndShellConstantsEnforceSecurityContracts()
    {
        Assert.Equal(30, IShellExecutor.DefaultTimeoutSeconds);
        Assert.Equal(120, IShellExecutor.MaxTimeoutSeconds);
        Assert.Equal(16 * 1024, IShellExecutor.RingHalfBytes);
        Assert.Equal(6144, IShellExecutor.MaxOutputBytes);

        var vault = new FakeSecretVaultAndPaths();
        Assert.Equal("https://example.invalid", vault.NormalizeCredentialKey("https://example.invalid/v1/"));
        Assert.Equal("speech|https://example.invalid", vault.NormalizeCredentialKey("https://example.invalid/v1", isSpeech: true));
        Assert.True(vault.QuerySecureDesktopStatus().IsSecure);

        await vault.SetSecretAsync("https://example.invalid/v1", "synthetic-secret".AsMemory());
        Assert.Equal("synthetic-secret", await vault.GetSecretAsync("https://example.invalid"));
        await vault.DeleteSecretAsync("https://example.invalid/v1");
        Assert.Null(await vault.GetSecretAsync("https://example.invalid"));

        ClipboardLease lease = await vault.SetPrivateClipboardTextAsync("private");
        vault.SimulateExternalClipboardWrite("user-copied");
        await vault.RestoreClipboardAsync(lease);
        Assert.Equal("user-copied", vault.ClipboardText);

        await using var peer = new FakeWebRTCPeer();
        Assert.False(peer.ValidateEndpointNoQuerySecrets(new Uri("wss://example.invalid/rt?api%5Fkey=placeholder"), out string? badKey));
        Assert.Equal("api_key", badKey);
        Assert.False(peer.ValidateEndpointNoQuerySecrets(new Uri("wss://example.invalid/rt?access_token=placeholder"), out _));
        Assert.True(peer.ValidateEndpointNoQuerySecrets(new Uri("wss://example.invalid/rt?model=demo"), out string? none));
        Assert.Null(none);
    }

    [LiveCoreFact]
    public async Task LiveHighRiskConfirmStillRequestsApprovalWhenPrefsDisableConfirm()
    {
        var clock = new FakeNanoClock();
        var bounds = new ScreenRect(0, 0, SyntheticFrameBuilder.ProbeWidth, SyntheticFrameBuilder.ProbeHeight);
        var terminalWindow = new WindowSnapshot(
            ProcessId: Environment.ProcessId + 1,
            WindowHandle: 1001,
            AppId: "pwsh.exe",
            ExecutablePath: @"C:\Program Files\PowerShell\7\pwsh.exe",
            AppName: "PowerShell",
            Title: "PowerShell",
            BoundsPx: bounds,
            ExtendedFrameBoundsPx: bounds,
            IsForeground: true);
        var ax = new FakeAccessibilityTree
        {
            NextContext = new AccessibilityContext("PowerShell", bounds, [], ControlRole.TextField, Secure: false, FocusedFrame: null),
        };
        var injector = new FakeInputInjector();
        var vault = new FakeSecretVaultAndPaths
        {
            DesktopStatus = new SecureDesktopStatus(false, "Default", "unlocked"),
        };
        var prefs = new Preferences
        {
            HighRiskConfirm = false,
            Strict = false,
            AutoEscalate = false,
            MaxSteps = 1,
        };
        var planner = new SingleActionPlanner(new CoreAction { Kind = ActionKind.Key, Keys = ["RETURN"] });

        await using var session = new AirCueSession(
            new FakeScreenCapture(),
            ax,
            injector,
            new SingleWindowWorkspace(terminalWindow),
            new StubShellExecutor(),
            vault,
            new StubImageCodec(),
            new FakePlatformPolicy(),
            planner,
            preferences: prefs,
            ffiClient: new CoreFfiClient(PlatformMode.Windows),
            clock: clock);

        ReviewCard? capturedCard = null;
        session.OnRequestApproval = (card, _) =>
        {
            capturedCard = card;
            return Task.FromResult(false);
        };

        await Assert.ThrowsAsync<DiveError>(() => session.PerformGoalAsync("运行命令", Guid.NewGuid()));

        Assert.NotNull(capturedCard);
        Assert.Equal(RiskLevel.High, capturedCard.Risk);
        Assert.False(capturedCard.HardBlocked);
        Assert.Empty(injector.SentChords);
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

        public Task<bool> ActivateAppAsync(AppTarget target, CancellationToken ct = default) =>
            Task.FromResult(true);

        public Task<bool> ActivateWindowAsync(WindowSnapshot window, CancellationToken ct = default) =>
            Task.FromResult(!IsSelfWindow(window.ProcessId, window.WindowHandle));

        public Task<bool> CloseAsync(WindowSnapshot window, CloseTarget target, CancellationToken ct = default) =>
            Task.FromResult(!IsSelfWindow(window.ProcessId, window.WindowHandle));

        public Task<ScreenRect?> GetTaskbarBoundsAsync(string monitorId, CancellationToken ct = default) =>
            Task.FromResult<ScreenRect?>(null);

        public ElevationInspection InspectElevation(int processId, long windowHandle) =>
            new(false, ProcessIntegrityLevel.Medium, false, IsSelfWindow(processId, windowHandle));
    }

    private sealed class StubShellExecutor : IShellExecutor
    {
        public int CurrentLaunchEpoch => 0;

        public int AdvanceLaunchEpoch() => 1;

        public Task<ShellExecutionResult> ExecuteAsync(ShellExecutionRequest request, CancellationToken ct = default) =>
            Task.FromResult(new ShellExecutionResult(0, string.Empty, false, false, 0, request.ShellKind, request.LaunchEpoch));

        public void CancelActive() { }
    }

    private sealed class StubImageCodec : IImageCodecAndOcr
    {
        public byte[] EncodeJpeg(PictureFrame frame, int maxDimension, double quality = 0.72) =>
            [0xFF, 0xD8, 0xFF, 0xD9];

        public byte[] EncodePng(ReadOnlySpan<byte> rgbaPixels, int width, int height) => [];

        public byte[] DecodeToRgba(ReadOnlySpan<byte> encodedBytes, out int width, out int height)
        {
            width = 0;
            height = 0;
            return [];
        }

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

    private sealed class SingleActionPlanner : ISessionPlanner
    {
        private readonly CoreAction _action;

        public SingleActionPlanner(CoreAction action) => _action = action;

        public Task<PlannerResponse> PlanNextAsync(PlannerRequest request, CancellationToken ct) =>
            Task.FromResult(new PlannerResponse([_action], ModelName: "stub", Thought: "press enter"));

        public Task CancelActiveTurnAsync() => Task.CompletedTask;
    }

    [Fact]
    public void VisualCaretGateOpaqueZeroAxR2SeparationAndDestructiveWindowsRoles()
    {
        var win = new ScreenRect(0, 0, 1288, 728);
        var editor = new ScreenRect(200, 560, 600, 90);

        // PAR-004: reject click inside editorBand; allow click right/below editor within window.
        Assert.False(TextInputGate.IsPlausibleR2SendClick(new ScreenPoint(400, 600), editor, win, "发送", null, "send"));
        Assert.True(TextInputGate.IsPlausibleR2SendClick(new ScreenPoint(850, 600), editor, win, "发送", null, "send"));

        // SEC-015: null HeaderFingerprint fails closed.
        Observation obs = SyntheticFrameBuilder.CreateObservation(
            accessibility: new AccessibilityContext("Chat", win, [], ControlRole.ComboBox, Secure: false, FocusedFrame: null, FocusedIsEditable: null));
        var draftNoHdr = new R2DraftState(Guid.NewGuid(), obs.ProcessId, obs.WindowId, win, editor, 123, HeaderFingerprint: null, EchoVerified: true, StepTyped: 1);
        Assert.False(draftNoHdr.MatchesSurface(obs));
        var sendNoHdr = new ConservativeR2SendPoint(obs.ProcessId, obs.WindowId, HeaderFingerprint: null, new ScreenPoint(850, 600));
        Assert.False(sendNoHdr.Matches(obs));

        // SEC-015: ComboBox with null FocusedIsEditable fails closed; DPI scales IsSearchStripPoint.
        Assert.False(TextInputGate.IsEditableFocus(obs));
        Assert.True(VisualCaretGate.IsSearchStripPoint(new ScreenPoint(400, 100), win, dpiScale: 2.0));
        Assert.False(VisualCaretGate.IsSearchStripPoint(new ScreenPoint(400, 100), win, dpiScale: 1.0));

        // SEC-014: Windows UIA roles, evasion chars, negation disclaimers, and case-insensitive AppId.
        var delKey = new CoreAction { Kind = ActionKind.Key, Keys = ["FORWARD_DELETE"] };
        Assert.True(DestructiveGuard.IsItemDeleteAction(delKey, "ListItem"));
        Assert.False(DestructiveGuard.IsItemDeleteAction(delKey, "Edit"));
        Assert.True(DestructiveGuard.IsItemDeleteAction(new CoreAction { Kind = ActionKind.Click }, "ListItem", "永久删\u200B除（不可取消）"));
        Assert.False(DestructiveGuard.IsBatchDestructive("删除《全部》"));
        var snapUpper = new DestructiveSnapshot(100, "MSEDGE.EXE", 55, 2, "Tab", "Edge");
        var snapLower = new DestructiveSnapshot(100, "msedge.exe", 55, 2, "Tab", "Edge");
        Assert.True(snapUpper.SameTarget(snapLower, MenuIntent.CloseWindow));
    }

    [Fact]
    public async Task VoiceOnsetTimelineEnforcesCapPrivacyPurgeAndConcurrentBuildWindow()
    {
        var clock = new FakeNanoClock();
        var audio = new FakeAudioCaptureAndGuard { BufferedBytes = 1024 };
        bool secureInput = false;
        var timeline = new VoiceOnsetTimeline(
            maxScenes: 12,
            maxMemoryBytes: 512 * 1024,
            clock: clock,
            audioGuard: audio,
            isSecureInput: () => secureInput);

        byte[] baseLuma = SyntheticFrameBuilder.CreateStructuredLuma();
        byte[] jpeg = new byte[128 * 1024];
        Array.Fill(jpeg, (byte)0x42);

        for (int i = 0; i < 6; i++)
        {
            byte[] luma = (byte[])baseLuma.Clone();
            for (int k = 0; k < luma.Length; k++) luma[k] = (byte)((luma[k] + i * 50) & 0xFF);
            timeline.RecordPreEncodedSample(4242, 1001, "notepad.exe", $"Doc {i}", luma, jpeg, (i + 1) * 1_000_000_000L);
        }
        Assert.True(timeline.Count <= 4);

        var pending = new PendingVoiceWindow(3_000_000_000L, 3_500_000_000L, "点\u200B那个", 3_000_000_000L, 4242, 1001, "notepad.exe");
        Observation current = SyntheticFrameBuilder.CreateObservation(
            accessibility: new AccessibilityContext("Doc 5", new ScreenRect(0, 0, 1288, 728), [], ControlRole.TextField, Secure: false, FocusedFrame: null));
        // Concurrent BuildWindow + Reset must never throw or expose zeroed slices.
        Task buildTask = Task.Run(() =>
        {
            for (int i = 0; i < 20; i++) _ = timeline.BuildWindow(pending, current, null, nowTicks: 4_000_000_000L);
        });
        Task resetTask = Task.Run(() =>
        {
            for (int i = 0; i < 5; i++) timeline.Reset();
        });
        await Task.WhenAll(buildTask, resetTask);

        // SEC-018 / 33-SEC-002: _isSecureInput and evasion-char sensitive title both purge frames + audio.
        timeline.RecordPreEncodedSample(4242, 1001, "notepad.exe", "Normal", baseLuma, new byte[64], 5_000_000_000L);
        Assert.True(timeline.Count > 0);
        int purgesBefore = audio.PurgeCallCount;
        ulong genBefore = timeline.CurrentGeneration;
        secureInput = true;
        timeline.RecordPreEncodedSample(4242, 1001, "notepad.exe", "Normal", baseLuma, new byte[64], 6_000_000_000L);
        Assert.Equal(0, timeline.Count);
        Assert.True(timeline.CurrentGeneration > genBefore);
        Assert.True(audio.PurgeCallCount > purgesBefore);

        secureInput = false;
        timeline.RecordPreEncodedSample(4242, 1001, "notepad.exe", "Normal", baseLuma, new byte[64], 7_000_000_000L);
        timeline.RecordPreEncodedSample(4242, 1001, "browser.exe", "密\u200B码设置", baseLuma, new byte[64], 8_000_000_000L);
        Assert.Equal(0, timeline.Count);
    }
}
