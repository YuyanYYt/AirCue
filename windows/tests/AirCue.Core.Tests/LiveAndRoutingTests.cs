using System.Net.WebSockets;
using System.Text;
using System.Text.Json;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using AirCue.Core.Interop;
using AirCue.Core.Live;
using AirCue.Core.Protocols;
using AirCue.Core.Routing;
using AirCue.Core.Storage;

namespace AirCue.Core.Tests;

/// <summary>
/// Routing, shortcut translation (<see cref="HotkeyMapping"/>, <see cref="ShortcutRequest"/>),
/// regex-free command tokenization, endpoint validation, model classification,
/// <see cref="PreferenceStore"/> atomic round-trip, <see cref="RunStore"/> SQLite WAL CRUD/redaction,
/// and <see cref="JsonlLogger"/> rotation tests.
/// </summary>
public sealed class LiveAndRoutingTests
{
    [Fact]
    public void HotkeyMappingTranslatesBidirectionallyForWindowsAndMacOs()
    {
        Assert.Equal(new[] { "CTRL", "C" }, HotkeyMapping.MacToWindows(["CMD", "C"]));
        Assert.Equal(new[] { "ALT", "F4" }, HotkeyMapping.MacToWindows(["CMD", "Q"]));
        Assert.Equal(new[] { "ALT", "LEFT" }, HotkeyMapping.MacToWindows(["CMD", "["]));
        Assert.Equal(new[] { "ALT", "RIGHT" }, HotkeyMapping.MacToWindows(["CMD", "]"]));
        Assert.Equal(new[] { "DELETE" }, HotkeyMapping.MacToWindows(["CMD", "BACKSPACE"]));
        Assert.Equal(new[] { "SHIFT", "DELETE" }, HotkeyMapping.MacToWindows(["CMD", "BACKSPACE"], destructivePermanentDelete: true));
        Assert.Equal(new[] { "FORWARD_DELETE" }, HotkeyMapping.MacToWindows(["CMD", "BACKSPACE"], useRustForwardDeleteToken: true));
        Assert.Equal(new[] { "CTRL", "Y" }, HotkeyMapping.MacToWindows(["CMD", "SHIFT", "Z"]));
        Assert.Equal(new[] { "F3" }, HotkeyMapping.MacToWindows(["CMD", "G"]));
        Assert.Equal(new[] { "SHIFT", "F3" }, HotkeyMapping.MacToWindows(["CMD", "SHIFT", "G"]));
        Assert.Equal(new[] { "CTRL", "SHIFT", "I" }, HotkeyMapping.MacToWindows(["CMD", "ALT", "I"]));

        Assert.Equal(new[] { "CMD", "Q" }, HotkeyMapping.WindowsToMac(["ALT", "F4"]));
        Assert.Equal(new[] { "CMD", "[" }, HotkeyMapping.WindowsToMac(["ALT", "LEFT"]));
        Assert.Equal(new[] { "CMD", "]" }, HotkeyMapping.WindowsToMac(["ALT", "RIGHT"]));
        Assert.Equal(new[] { "CMD", "SHIFT", "Z" }, HotkeyMapping.WindowsToMac(["CTRL", "Y"]));
        Assert.Equal(new[] { "CMD", "BACKSPACE" }, HotkeyMapping.WindowsToMac(["DELETE"], treatDeleteAsMoveToTrash: true));

        Assert.Null(HotkeyMapping.NormalizedChordString(["CTRL"]));
        Assert.Null(HotkeyMapping.NormalizedChordString(["CTRL+C"]));
        Assert.Null(HotkeyMapping.NormalizedChordString(["CTRL", "ALT", "SHIFT", "A"]));
        Assert.Equal("CTRL+SHIFT+T", HotkeyMapping.NormalizedChordString(["shift", "ctrl", "t"], PlatformMode.Windows));
    }

    [Fact]
    public void ShortcutRequestAndEditingMenuScanResolveSafely()
    {
        ShortcutRequest? undo = ShortcutRequest.Parse("撤销", PlatformMode.Windows);
        Assert.NotNull(undo);
        Assert.Equal(ShortcutRequestKind.Menu, undo.Kind);
        Assert.Equal(MenuIntent.Undo, undo.Intent);

        ShortcutRequest? back = ShortcutRequest.Parse("返回上一页", PlatformMode.Windows);
        Assert.NotNull(back);
        Assert.Equal(MenuIntent.Back, back.Intent);

        ShortcutRequest? quit = ShortcutRequest.Parse("按 Cmd+Q", PlatformMode.Windows);
        Assert.NotNull(quit);
        Assert.Equal(ShortcutRequestKind.Menu, quit.Kind);
        Assert.Equal(MenuIntent.Quit, quit.Intent);
        Assert.Equal(new[] { "ALT", "F4" }, quit.ExactKeys);

        var uniqueScan = new EditingMenuScan(MenuIntent.Copy);
        uniqueScan.Observe("Copy", enabled: true, key: "C", hasShift: false, hasAlt: false, hasCtrlOrCmd: true, PlatformMode.Windows);
        var shortcut = Assert.IsType<MenuBinding.Shortcut>(uniqueScan.Binding);
        Assert.Equal(new[] { "CTRL", "C" }, shortcut.Keys);

        var collidingScan = new EditingMenuScan(MenuIntent.Copy);
        collidingScan.Observe("Copy", enabled: true, key: "C", hasShift: false, hasAlt: false, hasCtrlOrCmd: true, PlatformMode.Windows);
        collidingScan.Observe("Duplicate", enabled: true, key: "C", hasShift: false, hasAlt: false, hasCtrlOrCmd: true, PlatformMode.Windows);
        Assert.IsType<MenuBinding.Unavailable>(collidingScan.Binding);
    }

    [Fact]
    public void CommandTokenizerAndAppTargetExtensionsAvoidRegexAndParseSafely()
    {
        Assert.Equal("wait 100", CommandTokenizer.StripOuterCodeFence("```\nwait 100\n```"));
        IReadOnlyList<string> lines = CommandTokenizer.ScanNonEmptyLines("\n// comment\n# hash\n  click 1,2  \r\n\nmove 3,4\n");
        Assert.Equal(new[] { "click 1,2", "move 3,4" }, lines);

        IReadOnlyList<string> objects = CommandTokenizer.ExtractTopLevelJsonObjects("noise {\"a\":\"}\"} tail {\"kind\":\"wait\",\"ms\":10}");
        Assert.Equal(2, objects.Count);
        Assert.Equal("{\"a\":\"}\"}", objects[0]);
        Assert.Equal("{\"kind\":\"wait\",\"ms\":10}", objects[1]);

        var notepad = new AppTarget("notepad.exe", "Notepad", @"C:\Windows\System32\notepad.exe", LocalNames: ["记事本"]);
        Assert.True(notepad.Matches("记事本"));
        Assert.True(notepad.OnlyLaunch("请帮我打开记事本"));
        Assert.False(notepad.OnlyLaunch("打开记事本并输入 hello"));
        Assert.Same(notepad, AppTargetExtensions.RequestedStart("切换到 Notepad", [notepad]));
    }

    [Fact]
    public void EndpointValidatorAndModelClassifierEnforceSecurityPolicies()
    {
        Assert.True(EndpointValidator.IsLocalHost("localhost"));
        Assert.True(EndpointValidator.IsLocalHost("127.0.0.1"));
        Assert.True(EndpointValidator.IsLocalHost("192.168.1.10"));
        Assert.False(EndpointValidator.IsLocalHost("example.invalid"));
        Assert.False(EndpointValidator.IsLocalHost("010.0.0.1"));

        Assert.Equal("https://example.invalid/v1", EndpointValidator.HttpApiBase("https://example.invalid"));
        Assert.Throws<DiveError>(() => EndpointValidator.Normalize("http://example.invalid/v1"));
        Assert.Equal("http://127.0.0.1:8080/v1", EndpointValidator.Normalize("http://127.0.0.1:8080/v1/chat/completions"));
        Assert.Throws<DiveError>(() => EndpointValidator.Normalize("https://user:pass@example.invalid/v1"));
        Assert.Throws<DiveError>(() => EndpointValidator.Normalize("https://example.invalid/v1?api_key=placeholder"));

        Assert.True(EndpointValidator.HasQuerySecret(new Uri("wss://example.invalid/rt?api%255Fkey=placeholder"), out string? decoded));
        Assert.Equal("api_key", decoded);
        Assert.False(EndpointValidator.HasQuerySecret(new Uri("wss://example.invalid/rt?model=demo"), out _));

        Assert.True(EndpointValidator.IsValidDashScopeMaasHost("ws-abc123.cn-beijing.maas.aliyuncs.com"));
        Assert.False(EndpointValidator.IsValidDashScopeMaasHost("evil.example.invalid"));

        Assert.Equal(ModelCapability.Vision, DiscoveredModel.Classify("gpt-4o"));
        Assert.Equal(ModelCapability.Realtime, DiscoveredModel.Classify("gpt-4o-realtime-preview"));
        Assert.Equal(ModelCapability.TextOnly, DiscoveredModel.Classify("text-embedding-3-large"));
        Assert.Equal(ModelCapability.TextOnly, DiscoveredModel.Classify("qwen3-coder-plus"));
        Assert.Equal(ModelCapability.Vision, DiscoveredModel.Classify("deepseek-v4-chat"));
    }

    [Fact]
    public async Task PreferenceStoreRoundTripsAtomicallyAndExpiresProbeCache()
    {
        string tempDir = Path.Combine(Path.GetTempPath(), $"aircue-prefs-test-{Guid.NewGuid():N}");
        var clock = new FakeNanoClock();
        try
        {
            using var store = new PreferenceStore(tempDir, clock);
            var prefs = new Preferences { MaxSteps = 18, Strict = true };
            await store.SaveAsync(prefs);

            Preferences loaded = store.Load();
            Assert.Equal(18, loaded.MaxSteps);
            Assert.True(loaded.Strict);

            await store.RecordCoordinateSpaceProbeAsync("https://example.invalid/v1", ApiProtocol.Chat, "gpt-4o", CoordinateSpace.Norm1000, norm1000ErrorPx: 3.5);
            AirCue.Core.Protocols.CoordinateSpaceCacheEntry? hit = store.TryGetCachedCoordinateSpace("https://example.invalid/v1", ApiProtocol.Chat, "GPT-4O");
            Assert.NotNull(hit);
            Assert.Equal(CoordinateSpace.Norm1000, hit.CoordinateSpace);

            clock.Advance(TimeSpan.FromDays(30));
            Assert.Null(store.TryGetCachedCoordinateSpace("https://example.invalid/v1", ApiProtocol.Chat, "gpt-4o"));

            await store.RecordCoordinateSpaceProbeAsync("https://example.invalid/v1", ApiProtocol.Chat, "gpt-4o", CoordinateSpace.ImagePixels);
            await store.InvalidateCoordinateSpaceCacheAsync("https://example.invalid/v1", ApiProtocol.Chat, "gpt-4o");
            Assert.Null(store.TryGetCachedCoordinateSpace("https://example.invalid/v1", ApiProtocol.Chat, "gpt-4o"));
        }
        finally
        {
            if (Directory.Exists(tempDir))
            {
                Directory.Delete(tempDir, recursive: true);
            }
        }
    }

    [Fact]
    public async Task SettingsAndOnboardingCanFinishInEitherOrderWithoutLosingTheProbeCache()
    {
        var dir = Directory.CreateTempSubdirectory("aircue-prefs-");
        try
        {
            using var store = new PreferenceStore(dir.FullName);
            Assert.False(store.LoadEnvelope().OnboardingCompleted);
            var prefs = new Preferences { MaxSteps = 3, Strict = true };
            await Task.WhenAll(
                store.SaveSettingsAsync(prefs, CoordinateSpace.ImagePixels),
                store.CompleteOnboardingAsync(),
                store.RecordCoordinateSpaceProbeAsync("https://example.invalid/v1", ApiProtocol.Chat, "test-vision", CoordinateSpace.Norm1000));

            using var reloaded = new PreferenceStore(dir.FullName);
            var state = reloaded.LoadEnvelope();
            Assert.True(state.OnboardingCompleted);
            Assert.Equal(3, state.Preferences.MaxSteps);
            Assert.True(state.Preferences.Strict);
            Assert.Equal(CoordinateSpace.ImagePixels, state.CoordinateOverride);
            Assert.Single(state.CoordinateSpaceCache);
            await reloaded.SaveSettingsAsync(prefs, null);
            await reloaded.SaveAsync(prefs with { MaxSteps = 6 });
            state = store.LoadEnvelope();
            Assert.True(state.OnboardingCompleted);
            Assert.Equal(6, state.Preferences.MaxSteps);
            Assert.Null(state.CoordinateOverride);
            Assert.Single(state.CoordinateSpaceCache);
        }
        finally { dir.Delete(recursive: true); }
    }

    [Theory]
    [InlineData("{\"maxSteps\":6}")]
    [InlineData("{\"schemaVersion\":1,\"preferences\":{\"maxSteps\":6}}")]
    public async Task CompletingWizardPreservesExistingSettings(string legacy)
    {
        var dir = Directory.CreateTempSubdirectory("aircue-legacy-");
        try
        {
            using var store = new PreferenceStore(dir.FullName);
            await File.WriteAllTextAsync(store.PreferencesPath, legacy);
            Assert.False(store.LoadEnvelope().OnboardingCompleted);
            await store.CompleteOnboardingAsync();
            using var restarted = new PreferenceStore(dir.FullName);
            var state = restarted.LoadEnvelope();
            Assert.True(state.OnboardingCompleted);
            Assert.Equal(6, state.Preferences.MaxSteps);
        }
        finally { dir.Delete(recursive: true); }
    }

    [Theory]
    [InlineData("")]
    [InlineData("{\"schemaVersion\":1}")]
    [InlineData("{")]
    [InlineData("{\"preferences\":null}")]
    [InlineData("{\"preferences\":{\"providers\":[null]}}")]
    [InlineData("{\"schemaVersion\":42,\"preferences\":{}}")]
    public async Task SaveDoesNotOverwriteUnreadableSettings(string invalid)
    {
        var dir = Directory.CreateTempSubdirectory("aircue-invalid-");
        try
        {
            using var store = new PreferenceStore(dir.FullName);
            await File.WriteAllTextAsync(store.PreferencesPath, invalid);
            await Assert.ThrowsAnyAsync<JsonException>(() => store.SaveSettingsAsync(new Preferences(), null));
            await Assert.ThrowsAnyAsync<JsonException>(() => store.CompleteOnboardingAsync());
            Assert.Equal(invalid, await File.ReadAllTextAsync(store.PreferencesPath));
        }
        finally { dir.Delete(recursive: true); }
    }

    [Fact]
    public void RunStoreSqliteWalPerformsCrudRedactionAndReadOnlyGuard()
    {
        string tempDir = Path.Combine(Path.GetTempPath(), $"aircue-runstore-test-{Guid.NewGuid():N}");
        string dbPath = Path.Combine(tempDir, "history.sqlite3");
        var clock = new FakeNanoClock();
        try
        {
            using (var store = new RunStore(dbPath, readOnly: false, vault: null, clock: clock))
            {
                store.StartRun("run-1", "Check api_key=synth-run-secret", "demo", "notepad.exe");
                store.AppendEvent("run-1", new TraceEntry(Guid.NewGuid(), "Step token=synth-ev-secret", "detail", "keyboard", 12));
                store.SetRunNote("run-1", "password: synth-note-secret");
                store.FinishRun("run-1", RunState.Completed, "ok sk-DUMMYTEST0000");

                IReadOnlyList<RunRecord> runs = store.ListRuns();
                Assert.Single(runs);
                Assert.DoesNotContain("synth-run-secret", runs[0].Goal, StringComparison.Ordinal);
                Assert.DoesNotContain("synth-note-secret", runs[0].Note, StringComparison.Ordinal);
                Assert.DoesNotContain("DUMMYTEST0000", runs[0].Result, StringComparison.Ordinal);

                IReadOnlyList<TraceEntry> events = store.ListEvents("run-1");
                Assert.Single(events);
                Assert.DoesNotContain("synth-ev-secret", events[0].Text, StringComparison.Ordinal);

                store.UpsertTask(new TaskRecord("task-1", "run-1", "Task password: synth-task-secret", RunState.Running, 2, clock.UtcNow));
                Assert.DoesNotContain("synth-task-secret", store.ListTasks()[0].Title, StringComparison.Ordinal);
                store.DeleteTask("task-1");
                Assert.Empty(store.ListTasks());

                store.UpsertNote(new NoteRecord("note-1", "task-1", "/a", "ark-SYNTHETIC9999", clock.UtcNow));
                Assert.DoesNotContain("SYNTHETIC9999", store.ListNotes("task-1")[0].Contents, StringComparison.Ordinal);
                store.DeleteNote("note-1");
                Assert.Empty(store.ListNotes());

                store.SaveSteeringState(7, "run-1");
                Assert.Equal(7, store.LoadSteeringState()!.Revision);

                store.SaveRtcReservation(new RtcReservationRecord("res-1", 4242, "wss://example.invalid/rt", "demo", clock.UtcNow));
                Assert.Equal("res-1", store.LoadRtcReservation()!.Id);
                store.ClearRtcReservation();
                Assert.Null(store.LoadRtcReservation());

                store.UpsertMemory(new StoredMemoryRecord("mem-1", "pref", "User prefers token=synth-mem-secret", 3, clock.UtcNow));
                Assert.DoesNotContain("synth-mem-secret", store.ListMemories()[0].Content, StringComparison.Ordinal);
                store.DeleteMemory("mem-1");
                Assert.Empty(store.ListMemories());
                store.UpsertMemory(new StoredMemoryRecord("mem-2", "pref", "Keep dark theme", 1, clock.UtcNow));
                store.ClearMemories();
                Assert.Empty(store.ListMemories());

                // DeleteRun cascades to events.
                store.DeleteRun("run-1");
                Assert.Empty(store.ListRuns());
                Assert.Empty(store.ListEvents("run-1"));
                store.Flush();
            }

            using (var readOnlyStore = new RunStore(dbPath, readOnly: true, vault: null, clock: clock))
            {
                Assert.Throws<DiveError>(() => readOnlyStore.StartRun("ro-1", "blocked", "demo", "notepad.exe"));
            }
        }
        finally
        {
            if (Directory.Exists(tempDir))
            {
                Directory.Delete(tempDir, recursive: true);
            }
        }
    }

    [Fact]
    public void JsonlLoggerRedactsAndRotatesWithinCaps()
    {
        string tempDir = Path.Combine(Path.GetTempPath(), $"aircue-jsonl-test-{Guid.NewGuid():N}");
        var clock = new FakeNanoClock();
        try
        {
            using (var logger = new JsonlLogger(tempDir, maxTotalBytes: 16_384, maxSegmentBytes: 1024, maxFileCount: 2, minimumLevel: LogLevel.Information, clock: clock))
            {
                for (int i = 0; i < 12; i++)
                {
                    logger.Write(LogLevel.Information, "test", $"entry-{i} sk-DUMMYTEST0000 " + new string('x', 180));
                    clock.Advance(TimeSpan.FromMilliseconds(10));
                }
                logger.Flush();
            }

            string[] files = Directory.GetFiles(tempDir, "AirCue-*.jsonl");
            Assert.InRange(files.Length, 1, 2);
            foreach (string file in files)
            {
                string content = File.ReadAllText(file);
                Assert.DoesNotContain("DUMMYTEST0000", content, StringComparison.Ordinal);
                Assert.Contains(TextRedaction.Placeholder, content, StringComparison.Ordinal);
            }
        }
        finally
        {
            if (Directory.Exists(tempDir))
            {
                Directory.Delete(tempDir, recursive: true);
            }
        }
    }

    [Fact]
    public void MenuIntentStandardFallbackMatchesWindowsAndMacOsMatrix()
    {
        Assert.Equal(new[] { "CTRL", "C" }, MenuIntent.Copy.GetStandardFallback(PlatformMode.Windows));
        Assert.Equal(new[] { "CMD", "C" }, MenuIntent.Copy.GetStandardFallback(PlatformMode.MacOS));
        Assert.Equal(new[] { "CTRL", "Y" }, MenuIntent.Redo.GetStandardFallback(PlatformMode.Windows));
        Assert.Equal(new[] { "CMD", "SHIFT", "Z" }, MenuIntent.Redo.GetStandardFallback(PlatformMode.MacOS));
        Assert.Equal(new[] { "F3" }, MenuIntent.FindNext.GetStandardFallback(PlatformMode.Windows));
        Assert.Equal(new[] { "SHIFT", "F3" }, MenuIntent.FindPrevious.GetStandardFallback(PlatformMode.Windows));
        Assert.Equal(new[] { "ALT", "LEFT" }, MenuIntent.Back.GetStandardFallback(PlatformMode.Windows));
        Assert.Equal(new[] { "CMD", "[" }, MenuIntent.Back.GetStandardFallback(PlatformMode.MacOS));
        Assert.Equal(new[] { "ALT", "RIGHT" }, MenuIntent.Forward.GetStandardFallback(PlatformMode.Windows));
        Assert.Equal(new[] { "CMD", "]" }, MenuIntent.Forward.GetStandardFallback(PlatformMode.MacOS));

        Assert.Null(MenuIntent.Minimize.GetStandardFallback(PlatformMode.Windows));
        Assert.Null(MenuIntent.Hide.GetStandardFallback(PlatformMode.Windows));
        Assert.Null(MenuIntent.Quit.GetStandardFallback(PlatformMode.Windows));
        Assert.Null(MenuIntent.CloseWindow.GetStandardFallback(PlatformMode.Windows));
        Assert.Null(MenuIntent.CloseTab.GetStandardFallback(PlatformMode.Windows));

        Assert.False(MenuIntent.Quit.IsEditing());
        Assert.False(MenuIntent.CloseWindow.IsEditing());
        Assert.False(MenuIntent.CloseTab.IsEditing());
        Assert.False(MenuIntent.Find.IsEditing());
        Assert.True(MenuIntent.Copy.IsEditing());
        Assert.Equal(MenuIntent.CloseTab, CloseTarget.Tab.ToMenuIntent());
        Assert.Equal(MenuIntent.CloseWindow, CloseTarget.Window.ToMenuIntent());
        Assert.Equal(MenuIntent.Quit, CloseTarget.App.ToMenuIntent());
    }

    [Fact]
    public void PreferencesValidationClampsNumericRangesAndContainsNoSecrets()
    {
        var dirty = new Preferences
        {
            Providers = [],
            MaxSteps = 999,
            SettleMs = -10,
            ClickQuietPeriodMs = 9999,
            KeyboardQuietPeriodMs = -5,
            PointerQuietPeriodMs = 5000,
            TextEventMilliseconds = double.NaN,
        };

        Preferences clean = dirty.Validated();
        Assert.NotEmpty(clean.Providers);
        Assert.Equal(string.Empty, clean.ActiveEndpoint);
        Assert.Equal(100, clean.MaxSteps);
        Assert.Equal(0, clean.SettleMs);
        Assert.Equal(2000, clean.ClickQuietPeriodMs);
        Assert.Equal(0, clean.KeyboardQuietPeriodMs);
        Assert.Equal(1000, clean.PointerQuietPeriodMs);
        Assert.Equal(0.25, clean.TextEventMilliseconds, 6);

        string json = JsonSerializer.Serialize(clean, CoreJsonOptions.Preferences);
        Preferences? roundTripped = JsonSerializer.Deserialize<Preferences>(json, CoreJsonOptions.Preferences);
        Assert.NotNull(roundTripped);
        Assert.Equal(clean.MaxSteps, roundTripped.MaxSteps);
        Assert.Equal(clean.ActiveProviderId, roundTripped.ActiveProviderId);
    }

    [Fact]
    public void PreferencesDerivedRoutingAndModelProfilePreserveGlobalPolicy()
    {
        var wsPreset = new ProviderPreset
        {
            Id = "primary",
            Name = "Primary",
            BaseUrl = "https://example.invalid/v1",
            ApiProtocol = ApiProtocol.Chat,
            Model = "qwen-test",
            UseToolCalls = false,
            Capabilities = ProviderCapabilities.CreateDefaults(ApiProtocol.Chat, "bailian", "https://dashscope.aliyuncs.com", "qwen-test"),
        };
        var prefs = new Preferences
        {
            Providers = [wsPreset],
            ActiveProviderId = "primary",
            Recognition = SpeechSource.System,
            Strict = true,
            MaxSteps = 22,
            LongTermMemoryEnabled = false,
            AllowWebRtcScreen = true,
        };

        Assert.Equal(SpeechRoute.System, prefs.SpeechRoute);
        Assert.Equal(ActionOutputMode.JsonObject, prefs.EffectiveOutputMode);
        Assert.Equal(ThinkingStyle.EnableThinking, wsPreset.Capabilities.ThinkingParameterStyle);
        Assert.Null(prefs.ActiveGroundingProvider);

        var httpSpeech = prefs with
        {
            Recognition = SpeechSource.Custom,
            CustomSpeechProtocol = CustomSpeechProtocol.OpenAiAudio,
        };
        Assert.Equal(SpeechRoute.Http, httpSpeech.SpeechRoute);

        var wsSpeech = prefs with { Recognition = SpeechSource.Qwen };
        Assert.Equal(SpeechRoute.WebSocket, wsSpeech.SpeechRoute);

        var rtcPrefs = prefs with { UseWebRtcSpeechChannel = true };
        Assert.Equal(SpeechRoute.WebRtc, rtcPrefs.SpeechRoute);

        ModelProfile snapshot = ModelProfile.FromPreferences(prefs);
        Assert.Null(snapshot.AllowWebRtcScreen);

        Preferences target = prefs with { Strict = true, MaxSteps = 18, LongTermMemoryEnabled = true, UseWebRtcSpeechChannel = true, AllowWebRtcScreen = true };
        Preferences applied = snapshot.ApplyTo(target);
        Assert.True(applied.Strict);
        Assert.Equal(18, applied.MaxSteps);
        Assert.True(applied.LongTermMemoryEnabled);
        Assert.Null(applied.AllowWebRtcScreen);
    }

    [Fact]
    public void ProviderCapabilitiesPaceAndApiProtocolHelpersMatchContracts()
    {
        Assert.Equal(ThinkingStyle.EnableThinking, ProviderCapabilities.InferThinkingStyle("https://dashscope.aliyuncs.com", "qwen3"));
        Assert.Equal(ThinkingStyle.ThinkingObject, ProviderCapabilities.InferThinkingStyle("https://ark.volces.com", "doubao-pro"));
        Assert.Equal(ThinkingStyle.ReasoningEffort, ProviderCapabilities.InferThinkingStyle("https://example.invalid", "custom"));

        ProviderCapabilities kimi = ProviderCapabilities.CreateDefaults(ApiProtocol.Chat, model: "kimi-k3-preview");
        Assert.NotNull(kimi.FixedTemperature);
        Assert.Equal(0.6, kimi.FixedTemperature.Value, 6);
        ProviderCapabilities minimax = ProviderCapabilities.CreateDefaults(ApiProtocol.Chat, model: "minimax-m4");
        Assert.False(minimax.SupportsThinkingDisable);

        Assert.Equal(1024, Pace.Fast.GetImageLimit());
        Assert.Equal(1280, Pace.Balanced.GetImageLimit());
        Assert.Equal(1568, Pace.Precise.GetImageLimit());
        Assert.Equal(0.64, Pace.Fast.GetJpegQuality(), 6);
        Assert.Equal(0.72, Pace.Balanced.GetJpegQuality(), 6);
        Assert.Equal(0.80, Pace.Precise.GetJpegQuality(), 6);

        Assert.True(ApiProtocol.WebRtc.IsRealtimeProtocol());
        Assert.True(ApiProtocol.Realtime.IsRealtimeProtocol());
        Assert.False(ApiProtocol.Chat.IsRealtimeProtocol());
        Assert.Equal("/chat/completions", ApiProtocol.Chat.GetPathSuffix());
        Assert.Equal("/responses", ApiProtocol.Responses.GetPathSuffix());
        Assert.Equal(string.Empty, ApiProtocol.Realtime.GetPathSuffix());
    }

    [Fact]
    public void StorageRecordDtosRoundTripCleanly()
    {
        var now = new DateTimeOffset(2026, 12, 28, 9, 0, 0, TimeSpan.Zero);
        var run = new RunRecord("run-1", "Open settings", "demo", "SystemSettings.exe", now, RunState.Completed, "done", "clean");
        var task = new TaskRecord("task-1", "run-1", "Verify audio", RunState.Running, 1, now);
        var note = new NoteRecord("note-1", "task-1", "/notes/a.txt", "memo", now);
        var reservation = new RtcReservationRecord("res-1", 4242, "wss://example.invalid/rt", "demo", now);
        var trace = new TraceEntry(Guid.NewGuid(), "Click", "OK", "cursorarrow.click", 42);

        Assert.Equal(run, JsonSerializer.Deserialize<RunRecord>(JsonSerializer.Serialize(run, CoreJsonOptions.Preferences), CoreJsonOptions.Preferences));
        Assert.Equal(task, JsonSerializer.Deserialize<TaskRecord>(JsonSerializer.Serialize(task, CoreJsonOptions.Preferences), CoreJsonOptions.Preferences));
        Assert.Equal(note, JsonSerializer.Deserialize<NoteRecord>(JsonSerializer.Serialize(note, CoreJsonOptions.Preferences), CoreJsonOptions.Preferences));
        Assert.Equal(reservation, JsonSerializer.Deserialize<RtcReservationRecord>(JsonSerializer.Serialize(reservation, CoreJsonOptions.Preferences), CoreJsonOptions.Preferences));
        Assert.Equal(trace, JsonSerializer.Deserialize<TraceEntry>(JsonSerializer.Serialize(trace, CoreJsonOptions.Preferences), CoreJsonOptions.Preferences));
        Assert.Equal(OperatingSystem.IsWindows() ? PlatformMode.Windows : PlatformMode.MacOS, PlatformIdentity.CurrentMode);
        Assert.Equal(OperatingSystem.IsWindows() ? "windows" : "macos", PlatformIdentity.CurrentOsName);
    }

    [Fact]
    public void LiveTurnRouterHandlesSpeechLifecycleAndCallbacks()
    {
        var clock = new FakeNanoClock();
        var router = new LiveTurnRouter(clock, PlatformMode.Windows);
        int speechCount = 0;
        int speechEndCount = 0;
        router.OnSpeech = () => speechCount++;
        router.OnSpeechEnd = () => speechEndCount++;

        router.IngestJson("{\"type\":\"input_audio_buffer.speech_started\"}");
        Assert.True(router.IsSpeechOpen);
        Assert.True(router.IsWaiting);
        Assert.Equal(1, speechCount);

        router.IngestJson("{\"type\":\"input_audio_buffer.speech_stopped\"}");
        Assert.False(router.IsSpeechOpen);
        Assert.Equal(1, speechEndCount);

        router.Supersede();
        Assert.False(router.IsWaiting);
    }

    [Fact]
    public async Task LiveDispatchGateSupportsAmbientCurrentIsOpenPauseResumeAndCancel()
    {
        var gate = new LiveDispatchGate();
        LiveDispatchGate? prev = LiveDispatchGate.Current;
        LiveDispatchGate.Current = gate;
        try
        {
            Assert.True(gate.IsOpen);
            Assert.True(LiveDispatchGate.MayCommit);
            Assert.True(gate.Pause());
            Assert.False(gate.IsOpen);
            Assert.False(LiveDispatchGate.MayCommit);

            Task<bool> waiter = gate.WaitAsync();
            gate.Resume();
            Assert.True(await waiter);
            Assert.True(gate.IsOpen);

            gate.Pause();
            Task<bool> cancelledWaiter = gate.WaitAsync();
            gate.Cancel();
            await Assert.ThrowsAnyAsync<OperationCanceledException>(() => cancelledWaiter);
        }
        finally
        {
            LiveDispatchGate.Current = prev;
        }
    }

    [Fact]
    public void RegexFreeDirectCommandsSpokenPrefixAndPlusKeyShortcutWork()
    {
        Assert.Equal("请帮我打开浏览器", SpokenPrefix.Clean("你好，请帮我打开浏览器"));
        Assert.NotNull(ScrollRequest.Parse("向下滚动"));
        Assert.Equal(MediaTransportIntent.Pause, MediaIntent.Parse("暂停"));
        Assert.Single(CommandTokenizer.ExtractTopLevelJsonObjects("{\"kind\":\"wait\",\"ms\":100}"));

        // BUG-001: "按加号" must not corrupt "加号" into "+号".
        ShortcutRequest? plusReq = ShortcutRequest.Parse("按加号", PlatformMode.Windows);
        Assert.NotNull(plusReq);
        Assert.NotNull(plusReq.ExactKeys);
        Assert.Contains("=", plusReq.ExactKeys);
    }

    [Fact]
    public async Task LocalActionPlannerArithmeticGuardAndWebSocketContractsWork()
    {
        ArithmeticVerdict ok = ArithmeticVerificationGuard.Verify("计算 12 + 30", "42", "结果是 42");
        Assert.Equal(ArithmeticVerdictKind.Verified, ok.Kind);
        ArithmeticVerdict bad = ArithmeticVerificationGuard.Verify("计算 12 + 30", "99", "结果是 99");
        Assert.Equal(ArithmeticVerdictKind.Mismatch, bad.Kind);

        // F12: UnpackArkFrame bounds check rejects short header offset.
        Assert.Throws<DiveError>(() => StreamingAsrClient.UnpackArkFrame([0x10, 0x90, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01]));

        // F3 / F5: DuplexOmniWSPeer closes cleanly on mute while connected.
        var fakeWs = new FakeManagedWebSocket();
        await using var peer = new DuplexOmniWSPeer(() => fakeWs, closeOnMute: true, maxReconnectAttempts: 0);
        await peer.ConnectAsync(new WebRtcConnectOptions(new Uri("ws://127.0.0.1:18080/realtime"), "demo-model", string.Empty));
        Assert.True(peer.IsConnected);
        await peer.SetMicEnabledAsync(false);
        Assert.False(peer.IsConnected);
        Assert.True(fakeWs.CloseCalled);

        // StreamingAsrClient EOS flush sends finish packet cleanly.
        var asrWs = new FakeManagedWebSocket();
        await using var asr = new StreamingAsrClient(
            new StreamingAsrOptions(AsrProtocolKind.RealtimeWs, "http://127.0.0.1:18081/v1", string.Empty, "demo-model"),
            () => asrWs);
        await asr.ConnectAsync();
        Assert.True(asr.TryEnqueueAudio(new byte[320]));
        await asr.FlushEosAsync();
        await asr.CloseAsync();
        Assert.True(asrWs.CloseCalled);
    }

    private sealed class FakeManagedWebSocket : IManagedWebSocket
    {
        private readonly TaskCompletionSource<ValueWebSocketReceiveResult> _never = new();
        public WebSocketState State { get; private set; } = WebSocketState.None;
        public bool CloseCalled { get; private set; }

        public void SetRequestHeader(string name, string value) { }

        public Task ConnectAsync(Uri uri, CancellationToken ct)
        {
            State = WebSocketState.Open;
            return Task.CompletedTask;
        }

        public Task SendAsync(ReadOnlyMemory<byte> payload, WebSocketMessageType messageType, bool endOfMessage, CancellationToken ct) =>
            Task.CompletedTask;

        public async ValueTask<ValueWebSocketReceiveResult> ReceiveAsync(Memory<byte> buffer, CancellationToken ct)
        {
            using var reg = ct.Register(() => _never.TrySetCanceled(ct));
            return await _never.Task.ConfigureAwait(false);
        }

        public Task CloseAsync(WebSocketCloseStatus closeStatus, string? statusDescription, CancellationToken ct)
        {
            CloseCalled = true;
            State = WebSocketState.Closed;
            _never.TrySetResult(new ValueWebSocketReceiveResult(0, WebSocketMessageType.Close, true));
            return Task.CompletedTask;
        }

        public void Abort() => State = WebSocketState.Aborted;

        public ValueTask DisposeAsync()
        {
            State = WebSocketState.Closed;
            return ValueTask.CompletedTask;
        }
    }
}
