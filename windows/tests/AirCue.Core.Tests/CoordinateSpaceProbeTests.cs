using System.Text.Json;
using AirCue.Core.Domain;
using AirCue.Core.Interop;
using AirCue.Core.Protocols;
using AirCue.Core.Storage;
using CoreAction = AirCue.Core.Domain.Action;
using ProtocolCacheEntry = AirCue.Core.Protocols.CoordinateSpaceCacheEntry;

namespace AirCue.Core.Tests;

/// <summary>
/// Unit and contract tests for synthetic 1288x728 RGBA buffers, 28px/14px patch divisibility,
/// target centers, DPI/virtual-screen geometry, and coordinate-space projection.
/// </summary>
public sealed class CoordinateSpaceProbeTests
{
    [Fact]
    public void SyntheticProbeBufferDimensionsAreDivisibleBy28And14()
    {
        const int width = SyntheticFrameBuilder.ProbeWidth;
        const int height = SyntheticFrameBuilder.ProbeHeight;

        Assert.Equal(1288, width);
        Assert.Equal(728, height);
        Assert.Equal(0, width % 28);
        Assert.Equal(0, height % 28);
        Assert.Equal(0, width % 14);
        Assert.Equal(0, height % 14);

        byte[] rgba = SyntheticFrameBuilder.CreateRgbaChecker(width, height, cellSize: 14);
        Assert.Equal(width * height * 4, rgba.Length);
        Assert.Equal((byte)255, rgba[3]);
    }

    [Fact]
    public void UnitPointFromGlobalMapsCentersAndClampsOutOfRangePoints()
    {
        var bounds = new ScreenRect(0, 0, 1288, 728);
        Assert.Equal(new UnitPoint(500, 500), UnitPoint.FromGlobal(bounds.Center, bounds));
        Assert.Equal(new UnitPoint(250, 750), UnitPoint.FromGlobal(new ScreenPoint(322, 546), bounds));
        Assert.Equal(new UnitPoint(0, 0), UnitPoint.FromGlobal(new ScreenPoint(-50, -25), bounds));
        Assert.Equal(new UnitPoint(1000, 1000), UnitPoint.FromGlobal(new ScreenPoint(5000, 5000), bounds));
        Assert.Equal(new UnitPoint(0, 0), UnitPoint.FromGlobal(new ScreenPoint(double.NaN, double.PositiveInfinity), bounds));
        Assert.False(new UnitPoint(1001, 500).IsValid);
        Assert.True(new UnitPoint(1000, 0).IsValid);
    }

    [Fact]
    public void VirtualDesktopAndDpiGeometryHandleNegativeOriginsAndInvalidScale()
    {
        var leftMonitor = new ScreenGeometry(
            MonitorId: "DISPLAY2",
            BoundsPx: new ScreenRect(-1920, 0, 1920, 1080),
            WorkAreaPx: new ScreenRect(-1920, 0, 1920, 1032),
            DpiScale: 1.5,
            IsPrimary: false);
        var primary = new ScreenGeometry(
            MonitorId: "DISPLAY1",
            BoundsPx: new ScreenRect(0, 0, 1288, 728),
            WorkAreaPx: new ScreenRect(0, 0, 1288, 680),
            DpiScale: 0.0, // Invalid scale must fall back to 1.0
            IsPrimary: true);

        var desktop = new VirtualDesktopGeometry(
            [leftMonitor, primary],
            leftMonitor.BoundsPx.Union(primary.BoundsPx));

        Assert.Same(primary, desktop.Primary);
        Assert.Same(leftMonitor, desktop.MonitorAt(new ScreenPoint(-500, 200)));
        Assert.Same(primary, desktop.MonitorAt(new ScreenPoint(644, 364)));
        Assert.Null(desktop.MonitorAt(new ScreenPoint(5000, 5000)));

        Assert.Equal(150.0, leftMonitor.DipToPx(100.0), 6);
        Assert.Equal(100.0, leftMonitor.PxToDip(150.0), 6);
        Assert.Equal(100.0, primary.DipToPx(100.0), 6);
        Assert.Equal(new ScreenPoint(-1, 0), leftMonitor.ClampToBounds(new ScreenPoint(50, -20)));
    }

    [Fact]
    public void PictureFramePatchHandlesRgbaAndBgraChannelWeightsAndEdgeClipping()
    {
        // Pure red pixel (R=255, G=0, B=0) -> luma = (255 * 77) >> 8 = 76
        const int w = 128;
        const int h = 96;
        byte[] rgbaRed = SyntheticFrameBuilder.CreateSolidPixels(w, h, r: 255, g: 0, b: 0, isBgra: false);
        byte[] bgraRed = SyntheticFrameBuilder.CreateSolidPixels(w, h, r: 255, g: 0, b: 0, isBgra: true);
        var bounds = new ScreenRect(0, 0, w, h);

        var rgbaFrame = new PictureFrame(w, h, SyntheticFrameBuilder.CreateStructuredLuma(), rgbaRed, "RGBA8");
        var bgraFrame = new PictureFrame(w, h, SyntheticFrameBuilder.CreateStructuredLuma(), bgraRed, "BGRA8");

        byte[] rgbaPatch = rgbaFrame.Patch(new ScreenPoint(64, 48), bounds);
        byte[] bgraPatch = bgraFrame.Patch(new ScreenPoint(64, 48), bounds);

        Assert.Equal(88 * 48, rgbaPatch.Length);
        Assert.Equal(rgbaPatch, bgraPatch);
        Assert.Equal((byte)76, rgbaPatch[0]);

        // Corner patch clips safely without throwing and leaves out-of-bounds pixels zeroed.
        byte[] cornerPatch = rgbaFrame.Patch(new ScreenPoint(0, 0), bounds);
        Assert.Equal(88 * 48, cornerPatch.Length);
        Assert.Equal((byte)0, cornerPatch[0]);
        Assert.Equal((byte)76, cornerPatch[24 * 88 + 44]);

        // Undersized buffer returns empty patch.
        var badFrame = new PictureFrame(w, h, SyntheticFrameBuilder.CreateStructuredLuma(), new byte[16], "RGBA8");
        Assert.Empty(badFrame.Patch(new ScreenPoint(64, 48), bounds));
    }

    [Fact]
    public void PictureFrameHasContentRejectsFlatAndTinyBuffers()
    {
        Assert.False(PictureFrame.HasContent(ReadOnlySpan<byte>.Empty));
        Assert.False(PictureFrame.HasContent(new byte[8]));
        Assert.False(PictureFrame.HasContent(SyntheticFrameBuilder.CreateFlatLuma(128)));
        Assert.True(PictureFrame.HasContent(SyntheticFrameBuilder.CreateStructuredLuma()));
    }

    [Fact]
    public void BuildModelContextAndActionDescribeRespectNorm1000AndImagePixels()
    {
        var button = new AccessibilityItem(
            Id: 7,
            Role: ControlRole.Button,
            Label: "Submit",
            Frame: new ScreenRect(600, 320, 88, 88), // Center (644, 364) == exact center of 1288x728
            CanPress: true);
        var chrome = new AccessibilityItem(
            Id: 1,
            Role: ControlRole.Button,
            Label: "Close",
            Frame: new ScreenRect(1240, 0, 48, 32),
            CanPress: true,
            WindowControl: true);

        Observation obs = SyntheticFrameBuilder.CreateObservation(
            accessibility: new AccessibilityContext(
                WindowTitle: "Probe Window",
                WindowFrame: new ScreenRect(0, 0, 1288, 728),
                Items: [button, chrome],
                FocusedRole: ControlRole.TextField,
                Secure: false,
                FocusedFrame: new ScreenRect(100, 100, 200, 32),
                FocusedIsEmpty: true));

        string normCtx = obs.BuildModelContext(CoordinateSpace.Norm1000);
        string pxCtx = obs.BuildModelContext(CoordinateSpace.ImagePixels);

        Assert.Contains("#7 AXButton Submit @500,500", normCtx, StringComparison.Ordinal);
        Assert.DoesNotContain("Close", normCtx, StringComparison.Ordinal);
        Assert.Contains("1288x728", pxCtx, StringComparison.Ordinal);
        Assert.Contains("#7 AXButton Submit @644,364", pxCtx, StringComparison.Ordinal);

        var click = new CoreAction { Kind = ActionKind.Click, X = 500, Y = 500 };
        Assert.Contains("(500, 500)", click.Describe(CoordinateSpace.Norm1000, new ScreenSize(1288, 728)), StringComparison.Ordinal);
        Assert.Contains("(644, 364)", click.Describe(CoordinateSpace.ImagePixels, new ScreenSize(1288, 728)), StringComparison.Ordinal);
    }

    [Fact]
    public void ProviderCapabilitiesCoordinateSpaceSerializesWireTokens()
    {
        var norm = new ProviderCapabilities { CoordinateSpace = CoordinateSpace.Norm1000 };
        var pixels = new ProviderCapabilities { CoordinateSpace = CoordinateSpace.ImagePixels };

        Assert.Contains("\"coordinateSpace\":\"norm1000\"", JsonSerializer.Serialize(norm, CoreJsonOptions.Ffi), StringComparison.Ordinal);
        Assert.Contains("\"coordinateSpace\":\"imagePixels\"", JsonSerializer.Serialize(pixels, CoreJsonOptions.Ffi), StringComparison.Ordinal);
    }

    [Fact]
    public async Task FakeScreenCaptureReportsProbeGeometryAndBlankFramesFailClosed()
    {
        var capture = new FakeScreenCapture { ReturnBlankOrProtected = true };
        VirtualDesktopGeometry desktop = await capture.GetVirtualDesktopAsync();
        Assert.NotNull(desktop.Primary);
        Assert.Equal(1288.0, desktop.Primary.BoundsPx.Width, 6);
        Assert.Equal(728.0, desktop.Primary.BoundsPx.Height, 6);

        PictureFrame blank = await capture.CaptureMonitorAsync("DISPLAY1");
        Assert.True(blank.IsBlankOrProtected);
    }

    [Fact]
    public void CoordinateSpaceCacheIsolatesPerModelAndExpiresAfter30Days()
    {
        var now = new DateTimeOffset(2026, 12, 28, 9, 0, 0, TimeSpan.Zero);
        string keyGpt = ProtocolCacheEntry.BuildCacheKey("https://api.example.invalid", ApiProtocol.Chat, "GPT-4O");
        string keyQwen = ProtocolCacheEntry.BuildCacheKey("https://api.example.invalid", ApiProtocol.Chat, "Qwen3.5-VL");
        string keyResp = ProtocolCacheEntry.BuildCacheKey("https://api.example.invalid", ApiProtocol.Responses, "GPT-4O");

        Assert.Equal("https://api.example.invalid|chat_completions|gpt-4o", keyGpt);
        Assert.NotEqual(keyGpt, keyQwen);
        Assert.NotEqual(keyGpt, keyResp);
        Assert.Equal(keyGpt, PreferenceStore.BuildCoordinateProbeKey("https://api.example.invalid/v1", ApiProtocol.Chat, "GPT-4O"));

        var cache = new CoordinateSpaceCache();
        cache.Set(keyGpt, new ProtocolCacheEntry
        {
            CoordinateSpace = CoordinateSpace.Norm1000,
            MeasuredAt = now,
            Stage1NormErrorPx = 4.0,
            Stage1PixelErrorPx = 120.0,
            MeanNormErrorPx = 4.0,
            MeanPixelErrorPx = 120.0,
            StagesRun = 1,
            DecisionReason = "stage1_fast",
        });
        cache.Set(keyQwen, new ProtocolCacheEntry
        {
            CoordinateSpace = CoordinateSpace.ImagePixels,
            MeasuredAt = now,
            Stage1NormErrorPx = 140.0,
            Stage1PixelErrorPx = 5.0,
            MeanNormErrorPx = 140.0,
            MeanPixelErrorPx = 5.0,
            StagesRun = 1,
            DecisionReason = "stage1_fast",
        });

        Assert.True(cache.TryGetValid(keyGpt, now.AddDays(29), out ProtocolCacheEntry? gptEntry));
        Assert.Equal(CoordinateSpace.Norm1000, gptEntry!.CoordinateSpace);
        Assert.True(cache.TryGetValid(keyQwen, now.AddDays(29), out ProtocolCacheEntry? qwenEntry));
        Assert.Equal(CoordinateSpace.ImagePixels, qwenEntry!.CoordinateSpace);

        Assert.False(cache.TryGetValid(keyGpt, now.AddDays(30), out _));
        Assert.True(gptEntry.IsExpired(now.AddSeconds(-1)));
        Assert.Equal(1, cache.PruneExpired(now.AddDays(30)));
        Assert.Equal(0, cache.Count);

        cache.Set(keyGpt, gptEntry);
        string json = cache.ToJson();
        var reloaded = new CoordinateSpaceCache();
        reloaded.LoadFromJson(json, now.AddDays(1));
        Assert.True(reloaded.TryGetValid(keyGpt, now.AddDays(1), out ProtocolCacheEntry? restored));
        Assert.Equal(CoordinateSpace.Norm1000, restored!.CoordinateSpace);
    }

    [Fact]
    public void Stage1FastPathVsStage2TieBreakMathAndNonFiniteFailClosed()
    {
        Assert.Equal(CoordinateSpace.ImagePixels, CoordinateSpaceProbe.TryDecideStage1FastPath(normErrorPx: 140.0, pixelErrorPx: 6.0, isDeterministic: true));
        Assert.Equal(CoordinateSpace.Norm1000, CoordinateSpaceProbe.TryDecideStage1FastPath(normErrorPx: 4.0, pixelErrorPx: 120.0, isDeterministic: true));
        Assert.Null(CoordinateSpaceProbe.TryDecideStage1FastPath(normErrorPx: 140.0, pixelErrorPx: 6.0, isDeterministic: false));
        Assert.Null(CoordinateSpaceProbe.TryDecideStage1FastPath(normErrorPx: 30.0, pixelErrorPx: 10.0, isDeterministic: true));

        (CoordinateSpace winPx, string winReason) = CoordinateSpaceProbe.DecideStage2(meanNormErrorPx: 80.0, meanPixelErrorPx: 12.0);
        Assert.Equal(CoordinateSpace.ImagePixels, winPx);
        Assert.Equal("stage2_pixels_win", winReason);

        // F4: single transient Norm1000 failure (+Infinity) must NOT hand an unconditional win to ImagePixels.
        (CoordinateSpace failClosed, _) = CoordinateSpaceProbe.DecideStage2(meanNormErrorPx: double.PositiveInfinity, meanPixelErrorPx: 5.0);
        Assert.Equal(CoordinateSpace.Norm1000, failClosed);

        Assert.Equal(0.0, CoordinateSpaceProbe.ComputePixelError(
            new RawPoint(CoordinateSpaceProbe.Target1Pixels.X, CoordinateSpaceProbe.Target1Pixels.Y),
            CoordinateSpace.ImagePixels,
            CoordinateSpaceProbe.Target1Pixels), 6);
        Assert.True(double.IsPositiveInfinity(CoordinateSpaceProbe.ComputePixelError(null, CoordinateSpace.Norm1000, CoordinateSpaceProbe.Target1Pixels)));
    }

    [Fact]
    public async Task ProbeTimeoutAndMalformedResponsesFailClosedWithoutCaching()
    {
        var clock = new FakeNanoClock();
        var cache = new CoordinateSpaceCache();
        var preset = new ProviderPreset { BaseUrl = "https://api.example.invalid/v1", ApiProtocol = ApiProtocol.Chat, Model = "demo-vl" };

        var slowProbe = new CoordinateSpaceProbe(
            cache,
            async (_, _, _, _, _, _, _, ct) =>
            {
                await Task.Delay(TimeSpan.FromSeconds(5), ct);
                return new RawPoint(10, 10);
            },
            clock: clock,
            timeout: TimeSpan.FromMilliseconds(40));

        CoordinateSpaceProbeOutcome timeoutOutcome = await slowProbe.ResolveOrProbeAsync(preset, "synth-key");
        Assert.Equal(CoordinateSpace.Norm1000, timeoutOutcome.CoordinateSpace);
        Assert.True(timeoutOutcome.TimedOutOrFailed);
        Assert.Equal(0, cache.Count);

        int call = 0;
        var errorProbe = new CoordinateSpaceProbe(
            cache,
            (_, _, _, _, _, _, _, _) =>
            {
                call++;
                return call switch
                {
                    1 => throw new ProbeHttpException(500, "server error"),
                    2 => throw new JsonException("bad json"),
                    _ => throw new OutputTruncatedException("max_tokens", 128),
                };
            },
            clock: clock);

        CoordinateSpaceProbeOutcome errOutcome = await errorProbe.ResolveOrProbeAsync(preset, "synth-key");
        Assert.Equal(CoordinateSpace.Norm1000, errOutcome.CoordinateSpace);
        Assert.True(errOutcome.TimedOutOrFailed);
        Assert.Equal(0, cache.Count);
    }

    [Fact]
    public async Task HttpStatusCooldownRespectsAuthPrecedenceAndMaxRetryAfter()
    {
        var clock = new FakeNanoClock();
        var cache = new CoordinateSpaceCache();
        var authPreset = new ProviderPreset { BaseUrl = "https://api.example.invalid/v1", ApiProtocol = ApiProtocol.Chat, Model = "auth-model" };
        var ratePreset = new ProviderPreset { BaseUrl = "https://api.example.invalid/v1", ApiProtocol = ApiProtocol.Chat, Model = "rate-model" };

        var authProbe = new CoordinateSpaceProbe(
            cache,
            (_, _, _, _, _, space, _, _) => space == CoordinateSpace.Norm1000
                ? throw new ProbeHttpException(429, "rate limited", TimeSpan.FromMinutes(10))
                : throw new ProbeHttpException(401, "unauthorized"),
            clock: clock);

        CoordinateSpaceProbeOutcome authOutcome = await authProbe.ResolveOrProbeAsync(authPreset, "synth-key");
        Assert.True(authOutcome.CooldownApplied);
        Assert.Equal("http_401_cooldown", authOutcome.Reason);
        Assert.Equal(0, cache.Count);
        Assert.True(authProbe.IsInCooldown(authOutcome.CacheKey, clock.UtcNow.AddMinutes(9)));

        var rateProbe = new CoordinateSpaceProbe(
            cache,
            (_, _, _, _, _, space, _, _) => space == CoordinateSpace.Norm1000
                ? throw new ProbeHttpException(429, "slow down", TimeSpan.FromMinutes(4))
                : throw new ProbeHttpException(429, "slow down", TimeSpan.FromMinutes(9)),
            clock: clock);

        CoordinateSpaceProbeOutcome rateOutcome = await rateProbe.ResolveOrProbeAsync(ratePreset, "synth-key");
        Assert.Equal("http_429_cooldown", rateOutcome.Reason);
        Assert.True(rateProbe.IsInCooldown(rateOutcome.CacheKey, clock.UtcNow.AddMinutes(8)));
        Assert.False(rateProbe.IsInCooldown(rateOutcome.CacheKey, clock.UtcNow.AddMinutes(10)));
    }
}
