using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using AirCue.Core.Interop;
using CoreAction = AirCue.Core.Domain.Action;

namespace AirCue.Core.Engine;

/// <summary>
/// Outcome of popping and re-verifying the next queued micro-batch step.
/// </summary>
/// <param name="Action">Approved action ready for dispatch, or <c>null</c> when aborted.</param>
/// <param name="Review">Rust core <c>cpt_review_platform</c> verdict produced on the fresh step snapshot.</param>
/// <param name="AbortReason">Non-empty reason when a circuit breaker invalidated the batch.</param>
public sealed record BatchStepResult(
    CoreAction? Action,
    ReviewResult? Review,
    string? AbortReason = null)
{
    /// <summary>True when the step cleared every circuit breaker and Rust core review allowed dispatch.</summary>
    public bool Approved => Action is not null && Review?.Decision == ReviewDecision.Allow;
}

/// <summary>
/// Strictly bounded micro-batch execution coordinator faithfully ported from macOS
/// <c>Sources/ActionBatch.swift</c> with mandatory pre-step fresh <see cref="WindowSnapshot"/>
/// + <see cref="CoreFfiClient.Review"/> re-verification, explicit <see cref="ActionKind.Confirm"/>
/// ban inside batches, and focus/TAB circuit breakers.
/// </summary>
public sealed class ActionBatch
{
    /// <summary>Maximum total actions allowed in a micro-batch (first + tail).</summary>
    public const int MaxTotalSteps = 4;

    private static readonly HashSet<ControlRole> SingleLineEditableRoles =
    [
        ControlRole.TextField, ControlRole.SearchField, ControlRole.ComboBox,
    ];

    private static readonly HashSet<ActionKind> AllowedFirstKinds =
    [
        ActionKind.Click, ActionKind.ClickElement, ActionKind.Text, ActionKind.Key,
    ];

    private static readonly HashSet<ActionKind> BannedBatchKinds =
    [
        ActionKind.Close, ActionKind.Drag, ActionKind.Stroke, ActionKind.Follow, ActionKind.Shell,
        ActionKind.Activate, ActionKind.Confirm, ActionKind.Ask, ActionKind.Done,
        ActionKind.MouseDown, ActionKind.MouseUp, ActionKind.Release,
    ];

    private static readonly HashSet<string> AllowedFirstKeyChords = new(StringComparer.Ordinal)
    {
        "CMD+A", "CTRL+A", "TAB", "CMD+L", "CTRL+L", "CMD+F", "CTRL+F",
    };

    private static readonly HashSet<string> BannedBatchKeys = new(StringComparer.Ordinal)
    {
        "SHIFT+TAB", "CTRL+TAB", "CTRL+SHIFT+TAB",
        "CMD+RETURN", "CTRL+RETURN", "SHIFT+RETURN",
        "CMD+ENTER", "CTRL+ENTER", "SHIFT+ENTER",
        "CMD+SHIFT+D", "CMD+SHIFT+RETURN", "CTRL+SHIFT+RETURN", "CTRL+SHIFT+ENTER",
        "BACKSPACE", "DELETE", "FORWARD_DELETE", "SHIFT+DELETE", "CMD+BACKSPACE",
        "ALT+BACKSPACE", "ALT+FORWARD_DELETE",
        "CMD+W", "CTRL+W", "CMD+SHIFT+W", "CTRL+SHIFT+W",
        "CMD+Q", "ALT+F4",
    };

    private readonly object _lock = new();
    private readonly List<CoreAction> _remaining;
    private readonly string _appId;
    private readonly int _pid;
    private readonly long _windowId;
    private readonly string _windowTitle;
    private readonly ScreenRect _windowBounds;
    private readonly IReadOnlyList<AccessibilityItem> _controls;
    private readonly ulong? _startGateGeneration;
    private bool _awaitingFeedback;
    private ActionFeedbackEvidence? _lastFeedbackEvidence;
    private bool _lastFeedbackChanged = true;
    private ActionKind? _lastDispatchedKind;
    private ScreenRect? _tabOriginFocusedFrame;
    private bool _pendingPostTabCheck;

    private ActionBatch(
        List<CoreAction> remaining,
        Observation frame,
        ulong? gateGeneration,
        bool awaitingFeedback,
        ScreenRect? tabOriginFocusedFrame,
        bool pendingPostTabCheck)
    {
        _remaining = remaining;
        _appId = frame.BundleOrAppId;
        _pid = frame.ProcessId;
        _windowId = frame.WindowId;
        _windowTitle = frame.Accessibility.WindowTitle;
        _windowBounds = frame.EffectiveWindowBounds;
        _controls = frame.Accessibility.Items;
        _startGateGeneration = gateGeneration;
        _awaitingFeedback = awaitingFeedback;
        _tabOriginFocusedFrame = tabOriginFocusedFrame;
        _pendingPostTabCheck = pendingPostTabCheck;
    }

    /// <summary>True when no queued batch actions remain.</summary>
    public bool IsEmpty
    {
        get
        {
            lock (_lock) return _remaining.Count == 0;
        }
    }

    /// <summary>Number of remaining queued batch actions.</summary>
    public int RemainingCount
    {
        get
        {
            lock (_lock) return _remaining.Count;
        }
    }

    /// <summary>
    /// Attempts to create a safe micro-batch from <paramref name="actions"/>.
    /// Returns <c>null</c> if the sequence violates any batch rule, contains <see cref="ActionKind.Confirm"/>,
    /// or runs on an R2 opaque zero-AX surface.
    /// </summary>
    public static ActionBatch? TryCreate(
        IReadOnlyList<CoreAction> actions,
        Observation frame,
        ulong? gateGeneration,
        bool secureEventInput = false,
        IPlatformPolicy? platformPolicy = null)
    {
        ArgumentNullException.ThrowIfNull(actions);
        ArgumentNullException.ThrowIfNull(frame);

        if (TextInputGate.Classify(frame, secureEventInput: secureEventInput, platformPolicy: platformPolicy) == AxSurfaceCapability.R2VerifiedOpaqueZeroAx)
        {
            return null;
        }
        if (actions.Count < 2 || actions.Count > MaxTotalSteps)
        {
            return null;
        }

        var first = actions[0];
        var tail = new List<CoreAction>(actions.Count - 1);
        for (int i = 1; i < actions.Count; i++)
        {
            tail.Add(actions[i]);
        }

        if (!IsBatchAllowed(first, tail, frame, secureEventInput, platformPolicy))
        {
            return null;
        }

        ScreenRect? tabOrigin = null;
        bool pendingTab = false;
        if (string.Equals(NormalizedChord(first), "TAB", StringComparison.Ordinal))
        {
            if (!SingleLineEditableRoles.Contains(frame.Accessibility.FocusedRole)
                || frame.Accessibility.FocusedFrame is not ScreenRect origin)
            {
                return null;
            }
            tabOrigin = origin;
            pendingTab = true;
        }

        return new ActionBatch(tail, frame, gateGeneration, first.HasEffect, tabOrigin, pendingTab);
    }

    /// <summary>Checks whether <paramref name="first"/> followed by <paramref name="tail"/> conforms to the strict whitelist.</summary>
    public static bool IsBatchAllowed(
        CoreAction first,
        IReadOnlyList<CoreAction> tail,
        Observation frame,
        bool secureEventInput = false,
        IPlatformPolicy? platformPolicy = null)
    {
        ArgumentNullException.ThrowIfNull(first);
        ArgumentNullException.ThrowIfNull(tail);
        ArgumentNullException.ThrowIfNull(frame);

        if (TextInputGate.Classify(frame, secureEventInput: secureEventInput, platformPolicy: platformPolicy) == AxSurfaceCapability.R2VerifiedOpaqueZeroAx)
        {
            return false;
        }
        if (tail.Count == 0 || tail.Count + 1 > MaxTotalSteps)
        {
            return false;
        }
        if (!AllowedFirstKinds.Contains(first.Kind) || IsDangerousInBatch(first, frame))
        {
            return false;
        }
        if (first.Kind == ActionKind.Key)
        {
            string? firstChord = NormalizedChord(first);
            if (firstChord is null || BannedBatchKeys.Contains(firstChord) || !AllowedFirstKeyChords.Contains(firstChord))
            {
                return false;
            }
        }

        int tabCount = 0;
        bool hasReturn = false;
        CountTabAndReturn(first, ref tabCount, ref hasReturn);
        for (int i = 0; i < tail.Count; i++)
        {
            CountTabAndReturn(tail[i], ref tabCount, ref hasReturn);
        }
        if (tabCount > 1 || (tabCount > 0 && hasReturn))
        {
            return false;
        }

        for (int offset = 0; offset < tail.Count; offset++)
        {
            var act = tail[offset];
            if (BannedBatchKinds.Contains(act.Kind) || IsDangerousInBatch(act, frame))
            {
                return false;
            }
            switch (act.Kind)
            {
                case ActionKind.Text:
                    break;
                case ActionKind.Key:
                {
                    string? chord = NormalizedChord(act);
                    if (chord is null || BannedBatchKeys.Contains(chord))
                    {
                        return false;
                    }
                    if (chord is not ("RETURN" or "ENTER" or "CMD+A" or "CTRL+A" or "TAB"))
                    {
                        return false;
                    }
                    break;
                }
                case ActionKind.Wait:
                {
                    long ms = act.Ms ?? 400;
                    if (offset != 0
                        || first.Kind is not (ActionKind.Click or ActionKind.ClickElement)
                        || ms < 0
                        || ms > 600)
                    {
                        return false;
                    }
                    break;
                }
                default:
                    return false;
            }
        }
        return true;
    }

    /// <summary>Clears all queued batch actions immediately.</summary>
    public void Invalidate()
    {
        lock (_lock)
        {
            _remaining.Clear();
            _awaitingFeedback = false;
            _tabOriginFocusedFrame = null;
            _pendingPostTabCheck = false;
        }
    }

    /// <summary>Circuit breaker: records post-action feedback from the just-dispatched batch step.</summary>
    public void Observed(ActionFeedbackResult feedback, CoreAction action)
    {
        ArgumentNullException.ThrowIfNull(feedback);
        ArgumentNullException.ThrowIfNull(action);
        lock (_lock)
        {
            _awaitingFeedback = false;
            _lastDispatchedKind = action.Kind;
            if (feedback.Evidence == ActionFeedbackEvidence.Output)
            {
                InvalidateLocked();
                return;
            }
            _lastFeedbackEvidence = feedback.Evidence;
            _lastFeedbackChanged = feedback.Changed;
            if (!feedback.Changed && feedback.Evidence != ActionFeedbackEvidence.FocusReady)
            {
                if (action.Kind is ActionKind.Click or ActionKind.ClickElement
                    && (_remaining.Count == 0 || _remaining[0].Kind != ActionKind.Wait))
                {
                    InvalidateLocked();
                    return;
                }
                if (action.Kind is ActionKind.Text or ActionKind.Key)
                {
                    InvalidateLocked();
                }
            }
        }
    }

    /// <summary>
    /// Pops and authorizes the next micro-batch step ONLY after:
    /// 1) Passing every focus, R2, gate-generation, fresh <paramref name="freshWindow"/>, secure-desktop,
    ///    post-TAB, text-license, and element re-binding circuit breaker.
    /// 2) Translating hotkeys via <paramref name="platformPolicy"/> strictly BEFORE calling <paramref name="ffiClient"/>.
    /// 3) Re-verifying with <see cref="CoreFfiClient.Review"/> and confirming <see cref="ReviewDecision.Allow"/>.
    /// </summary>
    public BatchStepResult NextVerified(
        Observation frame,
        WindowSnapshot freshWindow,
        CoreFfiClient ffiClient,
        IPlatformPolicy platformPolicy,
        ulong? currentGateGeneration,
        TextInputLicense? license = null,
        bool secureEventInput = false,
        bool strictMode = false,
        bool explicitText = false)
    {
        ArgumentNullException.ThrowIfNull(frame);
        ArgumentNullException.ThrowIfNull(freshWindow);
        ArgumentNullException.ThrowIfNull(ffiClient);
        ArgumentNullException.ThrowIfNull(platformPolicy);

        CoreAction candidate;
        lock (_lock)
        {
            if (_awaitingFeedback || _remaining.Count == 0)
            {
                return new BatchStepResult(null, null, "Batch awaiting feedback or empty.");
            }

            if (TextInputGate.Classify(frame, secureEventInput: secureEventInput, platformPolicy: platformPolicy) == AxSurfaceCapability.R2VerifiedOpaqueZeroAx)
            {
                InvalidateLocked();
                return new BatchStepResult(null, null, "Batch disallowed on R2 opaque zero-AX surface.");
            }

            // Circuit breaker 1: Voice gate generation change.
            if (_startGateGeneration != currentGateGeneration)
            {
                InvalidateLocked();
                return new BatchStepResult(null, null, "Voice gate generation changed.");
            }

            // Circuit breaker 2: Fresh WindowSnapshot identity, liveness, elevation/self, and bounds check.
            if (freshWindow.IsCloaked
                || freshWindow.IsSelfProcess
                || freshWindow.IsSecureDesktop
                || freshWindow.ProcessId != _pid
                || freshWindow.WindowHandle != _windowId
                || !string.Equals(freshWindow.Title, _windowTitle, StringComparison.Ordinal)
                || !freshWindow.EffectiveBoundsPx.CloseTo(_windowBounds, 2.0)
                || !string.Equals(frame.BundleOrAppId, _appId, StringComparison.Ordinal)
                || frame.ProcessId != _pid
                || frame.WindowId != _windowId
                || !string.Equals(frame.Accessibility.WindowTitle, _windowTitle, StringComparison.Ordinal)
                || !frame.EffectiveWindowBounds.CloseTo(_windowBounds, 2.0))
            {
                InvalidateLocked();
                return new BatchStepResult(null, null, "Foreground window changed or became unsafe.");
            }

            // Circuit breaker 3: Secure / password input protection.
            if (frame.Accessibility.Secure
                || secureEventInput
                || frame.Accessibility.FocusedRole.IsProtectedInput()
                || (frame.Accessibility.FocusedFrame is ScreenRect focusedRect
                    && frame.Accessibility.Items.Any(i => i.IsProtectedInput && !i.Frame.Intersect(focusedRect).IsEmpty)))
            {
                InvalidateLocked();
                return new BatchStepResult(null, null, "Protected or secure input active.");
            }

            candidate = _remaining[0];
            _remaining.RemoveAt(0);

            if (BannedBatchKinds.Contains(candidate.Kind) || IsDangerousInBatch(candidate, frame))
            {
                InvalidateLocked();
                return new BatchStepResult(null, null, $"Action kind '{candidate.Kind}' is forbidden inside a batch.");
            }

            string? candidateChord = NormalizedChord(candidate);

            // Circuit breaker 4: Sticky post-TAB focus-move guard + text license check.
            if (_pendingPostTabCheck)
            {
                if (_lastFeedbackEvidence != ActionFeedbackEvidence.Focus
                    || !SingleLineEditableRoles.Contains(frame.Accessibility.FocusedRole)
                    || frame.Accessibility.FocusedFrame is not ScreenRect curr
                    || _tabOriginFocusedFrame is not ScreenRect origin
                    || !_windowBounds.InsetBy(-2, -2).Contains(curr)
                    || origin.CloseTo(curr, 4.0))
                {
                    InvalidateLocked();
                    return new BatchStepResult(null, null, "Focus breaker tripped after TAB.");
                }
                _pendingPostTabCheck = false;
            }
            else if (candidate.Kind == ActionKind.Text)
            {
                var decision = TextInputGate.Evaluate(
                    candidate.Text ?? string.Empty,
                    frame,
                    license,
                    secureEventInput: secureEventInput,
                    strictMode: strictMode,
                    platformPolicy: platformPolicy);
                if (!decision.Allowed
                    || decision.Source is null
                    || decision.Source is TextInputLicenseSource.VisualCaretFocus or TextInputLicenseSource.OpaqueLocalEditState)
                {
                    InvalidateLocked();
                    return new BatchStepResult(null, null, "Focus/text-input license breaker tripped.");
                }

                if (decision.Source != TextInputLicenseSource.PositiveKeypadWindow)
                {
                    bool focusConfirmed = _lastDispatchedKind switch
                    {
                        ActionKind.Click or ActionKind.ClickElement =>
                            _lastFeedbackEvidence is ActionFeedbackEvidence.Focus or ActionFeedbackEvidence.FocusReady
                            || (decision.Source == TextInputLicenseSource.ClickedEditableControl && _lastFeedbackChanged),
                        ActionKind.Key =>
                            _lastFeedbackEvidence is ActionFeedbackEvidence.Editor or ActionFeedbackEvidence.Focus or ActionFeedbackEvidence.FocusReady
                            || _lastFeedbackChanged,
                        ActionKind.Text => _lastFeedbackChanged,
                        _ => _lastFeedbackEvidence is ActionFeedbackEvidence.Focus or ActionFeedbackEvidence.FocusReady,
                    };
                    if (!focusConfirmed)
                    {
                        InvalidateLocked();
                        return new BatchStepResult(null, null, "Focus not confirmed for batched text entry.");
                    }
                }
            }

            if (string.Equals(candidateChord, "TAB", StringComparison.Ordinal))
            {
                if (!SingleLineEditableRoles.Contains(frame.Accessibility.FocusedRole)
                    || frame.Accessibility.FocusedFrame is not ScreenRect tabOrigin)
                {
                    InvalidateLocked();
                    return new BatchStepResult(null, null, "TAB allowed only from verified single-line editable field.");
                }
                _tabOriginFocusedFrame = tabOrigin;
                _pendingPostTabCheck = true;
            }

            // Circuit breaker 5: Re-bind any ClickElement uniquely.
            if (candidate.Kind == ActionKind.ClickElement && candidate.Id is int id)
            {
                var requested = _controls.FirstOrDefault(i => i.Id == id);
                if (requested is null)
                {
                    InvalidateLocked();
                    return new BatchStepResult(null, null, "Original control missing from snapshot.");
                }
                var matches = frame.Accessibility.Items.Where(requested.CorrespondsTo).ToList();
                if (matches.Count == 1)
                {
                    candidate = candidate with { Id = matches[0].Id };
                }
                else
                {
                    bool SameIdentity(AccessibilityItem item) =>
                        item.Role == requested.Role
                        && string.Equals(item.Label, requested.Label, StringComparison.Ordinal)
                        && item.WindowControl == requested.WindowControl;
                    if (string.IsNullOrEmpty(requested.Label) || _controls.Count(SameIdentity) != 1)
                    {
                        InvalidateLocked();
                        return new BatchStepResult(null, null, "Control identity became ambiguous.");
                    }
                    var relocated = frame.Accessibility.Items.Where(SameIdentity).ToList();
                    if (relocated.Count != 1)
                    {
                        InvalidateLocked();
                        return new BatchStepResult(null, null, "Control could not be uniquely relocated.");
                    }
                    candidate = candidate with { Id = relocated[0].Id };
                }
            }
        }

        // Mandatory pre-step hotkey translation strictly BEFORE CoreFfiClient.Review().
        if (candidate.Kind == ActionKind.Key && candidate.Keys is { Count: > 0 } keys)
        {
            var translated = platformPolicy.TranslateHotkeys(keys, freshWindow.AppId);
            candidate = candidate with { Keys = translated };
        }

        // Mandatory pre-step Rust core Review() against the fresh WindowSnapshot.
        string role = frame.Accessibility.FocusedCanonicalRole;
        string label = string.Empty;
        if (candidate.Id is int targetId)
        {
            var item = frame.Accessibility.Items.FirstOrDefault(i => i.Id == targetId);
            if (item is not null)
            {
                role = item.CanonicalRoleName;
                label = item.Label;
            }
        }
        else if (candidate.Kind is ActionKind.Click or ActionKind.ClickElement && candidate.Point is UnitPoint clickUp)
        {
            var clickPt = clickUp.ToGlobal(frame.Bounds);
            var hitItem = ResolveSmallestContainingItem(frame.Accessibility.Items, clickPt);
            if (hitItem is not null)
            {
                role = hitItem.CanonicalRoleName;
                label = hitItem.Label;
            }
        }

        var review = ffiClient.Review(new LocalReview
        {
            Action = candidate,
            Bundle = freshWindow.AppId,
            Role = role,
            Label = label,
            Secure = freshWindow.IsSecureDesktop || frame.Accessibility.Secure || secureEventInput,
            Strict = strictMode,
            ExpectedApp = string.Equals(freshWindow.AppId, _appId, StringComparison.Ordinal),
            ExplicitText = explicitText,
            UnverifiedTerminal = platformPolicy.IsTerminalApp(freshWindow.AppId, freshWindow.ExecutablePath),
        }, platformPolicy.Platform);

        if (review.Decision != ReviewDecision.Allow || review.IsHardBlocked)
        {
            Invalidate();
            return new BatchStepResult(
                null,
                review,
                review.IsHardBlocked
                    ? $"Rust review hard-blocked batched action: {review.Reason}"
                    : $"Rust review requires confirmation ({review.Decision}) — aborting batch.");
        }

        lock (_lock)
        {
            _awaitingFeedback = candidate.HasEffect;
        }
        return new BatchStepResult(candidate, review);
    }

    private void InvalidateLocked()
    {
        _remaining.Clear();
        _awaitingFeedback = false;
        _tabOriginFocusedFrame = null;
        _pendingPostTabCheck = false;
    }

    private static AccessibilityItem? ResolveSmallestContainingItem(IReadOnlyList<AccessibilityItem> items, ScreenPoint pt)
    {
        AccessibilityItem? best = null;
        double bestArea = double.PositiveInfinity;
        for (int i = 0; i < items.Count; i++)
        {
            var item = items[i];
            if (item.Frame.Contains(pt))
            {
                double area = item.Frame.Width * item.Frame.Height;
                if (area < bestArea)
                {
                    bestArea = area;
                    best = item;
                }
            }
        }
        return best;
    }

    private static bool IsDangerousInBatch(CoreAction action, Observation frame)
    {
        if (BannedBatchKinds.Contains(action.Kind))
        {
            return true;
        }
        string targetRole = frame.Accessibility.FocusedCanonicalRole;
        string targetLabel = string.Empty;
        if (action.Id is int id)
        {
            var item = frame.Accessibility.Items.FirstOrDefault(i => i.Id == id);
            if (item is not null)
            {
                targetRole = item.CanonicalRoleName;
                targetLabel = item.Label;
            }
        }
        else if (action.Kind is ActionKind.Click or ActionKind.ClickElement && action.Point is UnitPoint clickUp)
        {
            var hitItem = ResolveSmallestContainingItem(frame.Accessibility.Items, clickUp.ToGlobal(frame.Bounds));
            if (hitItem is not null)
            {
                targetRole = hitItem.CanonicalRoleName;
                targetLabel = hitItem.Label;
            }
        }
        if (DestructiveGuard.IsItemDeleteAction(action, targetRole, targetLabel))
        {
            return true;
        }
        if (action.Kind == ActionKind.Key)
        {
            string? chord = NormalizedChord(action);
            if (chord is null || BannedBatchKeys.Contains(chord))
            {
                return true;
            }
        }
        return false;
    }

    private static string? NormalizedChord(CoreAction action)
    {
        if (action.Kind != ActionKind.Key || action.Keys is null || action.Keys.Count == 0)
        {
            return null;
        }
        return string.Join('+', ProgressGuard.NormalizeChordTokens(action.Keys));
    }

    private static void CountTabAndReturn(CoreAction action, ref int tabCount, ref bool hasReturn)
    {
        string? chord = NormalizedChord(action);
        if (chord is null)
        {
            return;
        }
        if (string.Equals(chord, "TAB", StringComparison.Ordinal))
        {
            tabCount++;
        }
        if (chord is "RETURN" or "ENTER" || chord.EndsWith("+RETURN", StringComparison.Ordinal) || chord.EndsWith("+ENTER", StringComparison.Ordinal))
        {
            hasReturn = true;
        }
    }
}
