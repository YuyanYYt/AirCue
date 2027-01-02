using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using AirCue.Core.Domain;
using AirCue.Core.Interop;
using CoreAction = AirCue.Core.Domain.Action;

namespace AirCue.Core.Tests;

/// <summary>
/// Verifies the <c>CoreNative</c> P/Invoke ABI contract, <c>SafeRustString</c> ownership safety,
/// <c>CoreFfiClient</c> fail-closed managed guards, and (when <c>AIRCUE_CORE_DLL</c> or a native
/// binary is present) live round-trips against <c>cptdive_core</c>.
/// </summary>
public sealed class CoreNativeAndFfiTests
{
    /// <summary>
    /// An explicitly configured native library is required, even when optional live tests skip.
    /// Keep pure managed development runs independent of an unconfigured native library.
    /// </summary>
    [Fact]
    public void ExplicitNativeLibraryMustLoadWhenConfigured()
    {
        if (string.IsNullOrWhiteSpace(Environment.GetEnvironmentVariable(NativeCoreProbe.EnvVarName)))
        {
            return;
        }

        Assert.True(NativeCoreProbe.TryResolve(out string? reason), reason);
    }

    [Fact]
    public void AbiConstantsMatchApprovedHeader()
    {
        Assert.Equal("cptdive_core", CoreNative.LibraryName);
        Assert.Equal("cptdive_core.dll", CoreNative.WindowsDllFileName);
        Assert.Equal(65536u, CoreNative.MaxJsonBytes);
        Assert.Equal(1u, CoreNative.PlatformMacOS);
        Assert.Equal(2u, CoreNative.PlatformWindows);
        Assert.Equal((uint)PlatformMode.MacOS, CoreNative.PlatformMacOS);
        Assert.Equal((uint)PlatformMode.Windows, CoreNative.PlatformWindows);
        Assert.Equal(16 * 1024 * 1024, CoreNative.MaxDeltaBytes);
        Assert.Equal(4 * 1024 * 1024, SafeRustString.MaxReadableBytes);
    }

    [Fact]
    public unsafe void PInvokeExportsMatchCAbiSignatureAndCallingConvention()
    {
        (string EntryPoint, Type ExpectedReturn, Type[] ExpectedParams)[] exports =
        [
            ("cpt_validate", typeof(nint), [typeof(byte*), typeof(nuint)]),
            ("cpt_review", typeof(nint), [typeof(byte*), typeof(nuint)]),
            ("cpt_parse_dsl", typeof(nint), [typeof(byte*), typeof(nuint)]),
            ("cpt_validate_platform", typeof(nint), [typeof(byte*), typeof(nuint), typeof(uint)]),
            ("cpt_review_platform", typeof(nint), [typeof(byte*), typeof(nuint), typeof(uint)]),
            ("cpt_parse_dsl_platform", typeof(nint), [typeof(byte*), typeof(nuint), typeof(uint)]),
            ("cpt_free", typeof(void), [typeof(nint)]),
            ("cpt_map", typeof(double), [typeof(ushort), typeof(double), typeof(double)]),
            ("cpt_delta", typeof(double), [typeof(byte*), typeof(byte*), typeof(nuint)]),
        ];

        foreach ((string entryPoint, Type expectedReturn, Type[] expectedParams) in exports)
        {
            MethodInfo? method = typeof(CoreNative).GetMethod(
                entryPoint,
                BindingFlags.NonPublic | BindingFlags.Static | BindingFlags.DeclaredOnly);

            Assert.NotNull(method);
            Assert.Equal(expectedReturn, method.ReturnType);
            Assert.Equal(expectedParams, method.GetParameters().Select(p => p.ParameterType).ToArray());

            DllImportAttribute? attr = method.GetCustomAttribute<DllImportAttribute>();
            Assert.NotNull(attr);
            Assert.Equal(CoreNative.LibraryName, attr.Value);
            Assert.Equal(entryPoint, attr.EntryPoint);
            Assert.Equal(CallingConvention.Cdecl, attr.CallingConvention);
            Assert.True(attr.ExactSpelling);
        }
    }

    [Fact]
    public void RegisterPreloadedLibraryRejectsZeroHandle()
    {
        Assert.Throws<ArgumentException>(() => CoreNative.RegisterPreloadedLibrary(nint.Zero));
    }

    [Theory]
    [InlineData("")]
    [InlineData("   ")]
    [InlineData("cptdive_core.dll")]
    [InlineData("./native/cptdive_core.dll")]
    public void ConfigureLibraryPathRejectsRelativeOrEmptyPaths(string invalidPath)
    {
        Assert.Throws<ArgumentException>(() => CoreNative.ConfigureLibraryPath(invalidPath));
    }

    [Fact]
    public void SafeRustStringZeroPointerIsInvalidAndSafeToDispose()
    {
        using SafeRustString handle = SafeRustString.TakeOwnership(nint.Zero);
        Assert.True(handle.IsInvalid);
        Assert.Null(handle.ReadUtf8());
        Assert.Null(handle.ReadUtf8Bytes());
    }

    [Fact]
    public void CoreFfiClientRawGuardsRejectEmptyAndOversizedPayloads()
    {
        var client = new CoreFfiClient(PlatformMode.Windows);
        byte[] oversized = new byte[CoreNative.MaxJsonBytes + 1];
        Array.Fill(oversized, (byte)'a');

        Assert.Throws<DiveError>(() => client.ValidateRaw(ReadOnlySpan<byte>.Empty));
        Assert.Throws<DiveError>(() => client.ValidateRaw(oversized));
        Assert.Throws<DiveError>(() => client.ReviewRaw(ReadOnlySpan<byte>.Empty));
        Assert.Throws<DiveError>(() => client.ReviewRaw(oversized));
        Assert.Throws<DiveError>(() => client.ParseDslRaw(ReadOnlySpan<byte>.Empty));
        Assert.Throws<DiveError>(() => client.ParseDslRaw(oversized));
    }

    [Fact]
    public void CoreFfiClientTypedGuardsFailClosedWithoutTouchingNativeDll()
    {
        var client = new CoreFfiClient(PlatformMode.Windows);
        byte[] oversized = new byte[CoreNative.MaxJsonBytes + 1];
        Array.Fill(oversized, (byte)'a');

        CoreValidationResult emptyVal = client.Validate(ReadOnlySpan<byte>.Empty);
        Assert.True(emptyVal.Invalid);
        Assert.False(emptyVal.IsValid);

        CoreValidationResult bigVal = client.Validate(oversized);
        Assert.True(bigVal.Invalid);
        Assert.False(bigVal.IsValid);

        CoreDslResult emptyDsl = client.ParseDsl(ReadOnlySpan<byte>.Empty);
        Assert.True(emptyDsl.Invalid);
        Assert.False(emptyDsl.IsValid);

        CoreDslResult bigDsl = client.ParseDsl(oversized);
        Assert.True(bigDsl.Invalid);
        Assert.False(bigDsl.IsValid);

        ReviewResult bigReview = client.Review(new LocalReview
        {
            Action = new CoreAction
            {
                Kind = ActionKind.Text,
                Text = new string('x', (int)CoreNative.MaxJsonBytes + 100),
            },
            Bundle = "notepad.exe",
        });
        Assert.Equal(ReviewDecision.Block, bigReview.Decision);
        Assert.Equal(RiskLevel.High, bigReview.Risk);
        Assert.True(bigReview.HardBlock);
        Assert.True(bigReview.IsHardBlocked);
    }

    [Theory]
    [InlineData((ushort)1001, 0.0, 1000.0)]
    [InlineData((ushort)500, double.NaN, 1000.0)]
    [InlineData((ushort)500, double.PositiveInfinity, 1000.0)]
    [InlineData((ushort)500, 0.0, double.NaN)]
    [InlineData((ushort)500, 0.0, 0.5)]
    public void MapRejectsInvalidBoundsWithoutCallingNative(ushort unit, double origin, double span)
    {
        Assert.True(double.IsNaN(CoreFfiClient.Map(unit, origin, span)));
    }

    [Fact]
    public void DeltaReturnsOneOnEmptyOrMismatchedBuffersWithoutCallingNative()
    {
        Assert.Equal(1.0, CoreFfiClient.Delta(ReadOnlySpan<byte>.Empty, ReadOnlySpan<byte>.Empty));
        Assert.Equal(1.0, CoreFfiClient.Delta([1, 2, 3], [1, 2]));
    }

    // -------------------------------------------------------------------------
    // Live native library contract tests (executed when AIRCUE_CORE_DLL is set)
    // -------------------------------------------------------------------------

    [LiveCoreFact]
    public void LiveCptMapRespectsOriginSpanAndClamp()
    {
        Assert.Equal(0.0, CoreFfiClient.Map(0, 0.0, 1000.0), 6);
        Assert.Equal(500.0, CoreFfiClient.Map(500, 0.0, 1000.0), 6);
        Assert.Equal(999.0, CoreFfiClient.Map(1000, 0.0, 1000.0), 6);
        Assert.Equal(-1280.0, CoreFfiClient.Map(0, -1280.0, 1280.0), 6);
        Assert.Equal(-1.0, CoreFfiClient.Map(1000, -1280.0, 1280.0), 6);
        Assert.Equal(644.0, CoreFfiClient.Map(500, 0.0, 1288.0), 6);
    }

    [LiveCoreFact]
    public unsafe void LiveCptDeltaAndNullSafetyContractsHold()
    {
        ReadOnlySpan<byte> baseline = [10, 20, 30, 40];
        ReadOnlySpan<byte> thresholdEdge = [30, 40, 50, 60]; // abs_diff == 20 (NOT > 20)
        ReadOnlySpan<byte> overEdge = [31, 41, 51, 61];      // abs_diff == 21 (> 20)

        Assert.Equal(0.0, CoreFfiClient.Delta(baseline, baseline), 6);
        Assert.Equal(0.0, CoreFfiClient.Delta(baseline, thresholdEdge), 6);
        Assert.Equal(1.0, CoreFfiClient.Delta(baseline, overEdge), 6);

        Assert.Equal(1.0, CoreNative.cpt_delta(null, null, 4), 6);
        Assert.Equal(nint.Zero, CoreNative.cpt_validate(null, 10));
        byte[] brace = Encoding.UTF8.GetBytes("{}");
        fixed (byte* ptr = brace)
        {
            Assert.Equal(nint.Zero, CoreNative.cpt_validate_platform(ptr, 0, CoreNative.PlatformWindows));
        }

        byte[] huge = new byte[CoreNative.MaxJsonBytes + 1];
        Array.Fill(huge, (byte)'a');
        fixed (byte* ptr = huge)
        {
            Assert.Equal(nint.Zero, CoreNative.cpt_review_platform(ptr, (nuint)huge.Length, CoreNative.PlatformWindows));
        }

        // cpt_free(NULL) must be a safe no-op.
        CoreNative.cpt_free(nint.Zero);
    }

    [LiveCoreTheory]
    [InlineData(0u)]
    [InlineData(3u)]
    [InlineData(99u)]
    [InlineData(uint.MaxValue)]
    public void LiveInvalidPlatformIdFailsClosedAcrossAllExports(uint invalidPlatformId)
    {
        var client = new CoreFfiClient(PlatformMode.Windows);
        byte[] clickJson = Encoding.UTF8.GetBytes("""{"kind":"click","x":10,"y":20}""");
        byte[] reviewJson = Encoding.UTF8.GetBytes("""{"action":{"kind":"click","x":10,"y":20},"secure":false,"strict":false}""");
        byte[] dsl = Encoding.UTF8.GetBytes("move 10,20");

        using JsonDocument valDoc = JsonDocument.Parse(client.ValidateRaw(clickJson, (PlatformMode)invalidPlatformId));
        Assert.True(valDoc.RootElement.GetProperty("invalid").GetBoolean());
        Assert.Equal("invalid_platform", valDoc.RootElement.GetProperty("reason_code").GetString());

        using JsonDocument dslDoc = JsonDocument.Parse(client.ParseDslRaw(dsl, (PlatformMode)invalidPlatformId));
        Assert.True(dslDoc.RootElement.GetProperty("invalid").GetBoolean());
        Assert.Equal("invalid_platform", dslDoc.RootElement.GetProperty("reason_code").GetString());

        using JsonDocument revDoc = JsonDocument.Parse(client.ReviewRaw(reviewJson, (PlatformMode)invalidPlatformId));
        Assert.Equal("block", revDoc.RootElement.GetProperty("decision").GetString());
        Assert.True(revDoc.RootElement.GetProperty("hard_block").GetBoolean());
        Assert.Equal("invalid_platform", revDoc.RootElement.GetProperty("reason_code").GetString());
    }

    [LiveCoreFact]
    public void LiveLegacyReviewEmitsThreeKeysAndPlatformReviewEmitsFiveKeys()
    {
        var client = new CoreFfiClient(PlatformMode.Windows);
        byte[] payload = Encoding.UTF8.GetBytes("""{"action":{"kind":"click","x":10,"y":20},"secure":false,"strict":false}""");

        using JsonDocument legacy = JsonDocument.Parse(client.ReviewLegacyRaw(payload));
        Assert.Equal(3, legacy.RootElement.EnumerateObject().Count());
        Assert.False(legacy.RootElement.TryGetProperty("hard_block", out _));
        Assert.False(legacy.RootElement.TryGetProperty("reason_code", out _));

        using JsonDocument plat = JsonDocument.Parse(client.ReviewRaw(payload, PlatformMode.Windows));
        Assert.Equal(5, plat.RootElement.EnumerateObject().Count());
        Assert.False(plat.RootElement.GetProperty("hard_block").GetBoolean());
        Assert.Equal("allowed", plat.RootElement.GetProperty("reason_code").GetString());

        byte[] mismatch = Encoding.UTF8.GetBytes("""{"action":{"kind":"click","x":10,"y":20},"secure":false,"strict":false,"platform":"macos"}""");
        using JsonDocument mm = JsonDocument.Parse(client.ReviewRaw(mismatch, PlatformMode.Windows));
        Assert.Equal("block", mm.RootElement.GetProperty("decision").GetString());
        Assert.True(mm.RootElement.GetProperty("hard_block").GetBoolean());
        Assert.Equal("platform_mismatch", mm.RootElement.GetProperty("reason_code").GetString());
    }

    [LiveCoreFact]
    public void LiveDuplicateKeysAndEscapedDuplicatesAreRejected()
    {
        var client = new CoreFfiClient(PlatformMode.Windows);
        byte[] dupNested = Encoding.UTF8.GetBytes("""{"kind":"drag","from":{"x":10,"x":20,"y":30},"to":{"x":50,"y":60}}""");
        byte[] dupEscaped = Encoding.UTF8.GetBytes("""{"kind":"click","x":10,"\u0078":20,"y":30}""");
        byte[] dupReview = Encoding.UTF8.GetBytes("""{"action":{"kind":"click","x":10,"y":20},"secure":true,"secure":false,"strict":false}""");

        Assert.True(client.Validate(dupNested, PlatformMode.Windows).Invalid);
        Assert.True(client.Validate(dupEscaped, PlatformMode.Windows).Invalid);

        using JsonDocument rr = JsonDocument.Parse(client.ReviewRaw(dupReview, PlatformMode.Windows));
        Assert.Equal("block", rr.RootElement.GetProperty("decision").GetString());
        Assert.True(rr.RootElement.GetProperty("hard_block").GetBoolean());
        Assert.Equal("invalid_json", rr.RootElement.GetProperty("reason_code").GetString());
    }

    [LiveCoreFact]
    public void LiveWindowsHotkeyAndReviewPoliciesEnforceExpectedContracts()
    {
        var client = new CoreFfiClient(PlatformMode.Windows);

        string[] allowedKeys =
        [
            """{"kind":"key","keys":["CTRL","C"]}""",
            """{"kind":"key","keys":["Ctrl","Shift","T"]}""",
            """{"kind":"key","keys":["ALT","LEFT"]}""",
            """{"kind":"key","keys":["CTRL","BACKSPACE"]}""",
            """{"kind":"key","keys":["F5"]}""",
        ];
        foreach (string json in allowedKeys)
        {
            Assert.True(client.Validate(json, PlatformMode.Windows).IsValid, json);
        }

        string[] blockedKeys =
        [
            """{"kind":"key","keys":["CTRL","ALT","DELETE"]}""",
            """{"kind":"key","keys":["CTRL","ALT","DEL"]}""",
            """{"kind":"key","keys":["CTRL","SHIFT","ESC"]}""",
            """{"kind":"key","keys":["ALT","F4"]}""",
            """{"kind":"key","keys":["ALT","TAB"]}""",
            """{"kind":"key","keys":["ALT","ESC"]}""",
            """{"kind":"key","keys":["CTRL","ESC"]}""",
            """{"kind":"key","keys":["WIN","R"]}""",
            """{"kind":"key","keys":["WIN","L"]}""",
            """{"kind":"key","keys":["CMD","C"]}""",
            """{"kind":"key","keys":["SHIFT","DELETE"]}""",
            """{"kind":"key","keys":["CTRL","W"]}""",
            """{"kind":"key","keys":["CTRL","Q"]}""",
        ];
        foreach (string json in blockedKeys)
        {
            Assert.False(client.Validate(json, PlatformMode.Windows).IsValid, json);
        }

        Assert.True(client.ParseDsl("key CTRL+C", PlatformMode.Windows).IsValid);
        Assert.False(client.ParseDsl("key CTRL+ALT+DELETE", PlatformMode.Windows).IsValid);
        Assert.False(client.ParseDsl("key CTRL+C", PlatformMode.MacOS).IsValid);

        ReviewResult uac = client.Review(new LocalReview
        {
            Action = new CoreAction { Kind = ActionKind.Click, X = 100, Y = 200 },
            Bundle = @"C:\Windows\System32\consent.exe",
        }, PlatformMode.Windows);
        Assert.Equal("secure_desktop_blocked", uac.ReasonCode);
        Assert.True(uac.IsHardBlocked);

        ReviewResult vault = client.Review(new LocalReview
        {
            Action = new CoreAction { Kind = ActionKind.Text, Text = "probe" },
            Bundle = @"C:\Program Files\1Password\1Password.exe",
        }, PlatformMode.Windows);
        Assert.Equal(ReviewDecision.Block, vault.Decision);

        ReviewResult closeLsass = client.Review(new LocalReview
        {
            Action = new CoreAction { Kind = ActionKind.Close, CloseTargetRaw = "app", App = "lsass.exe" },
            Bundle = "explorer.exe",
        }, PlatformMode.Windows);
        Assert.Equal("protected_process", closeLsass.ReasonCode);

        ReviewResult reserved = client.Review(new LocalReview
        {
            Action = new CoreAction { Kind = ActionKind.Activate, App = "CON" },
        }, PlatformMode.Windows);
        Assert.Equal("invalid_windows_target", reserved.ReasonCode);

        ReviewResult terminalReturn = client.Review(new LocalReview
        {
            Action = new CoreAction { Kind = ActionKind.Key, Keys = ["RETURN"] },
            Bundle = "pwsh.exe",
            UnverifiedTerminal = true,
        }, PlatformMode.Windows);
        Assert.Equal(ReviewDecision.Confirm, terminalReturn.Decision);

        ReviewResult delList = client.Review(new LocalReview
        {
            Action = new CoreAction { Kind = ActionKind.Key, Keys = ["FORWARD_DELETE"] },
            Role = "ListItem",
        }, PlatformMode.Windows);
        Assert.Equal("delete_shortcut", delList.ReasonCode);

        ReviewResult delEdit = client.Review(new LocalReview
        {
            Action = new CoreAction { Kind = ActionKind.Key, Keys = ["FORWARD_DELETE"] },
            Role = "ControlType.Edit",
        }, PlatformMode.Windows);
        Assert.Equal(ReviewDecision.Allow, delEdit.Decision);

        CoreSelfTestResult selfTest = client.RunSelfTest(PlatformMode.Windows);
        Assert.True(selfTest.Passed, selfTest.FailureReason);
    }

    [LiveCoreFact]
    public void LiveUnitPointToGlobalAndAnnotationProjectionMatchCptMap()
    {
        var bounds = new ScreenRect(100, 50, 1288, 728);
        var center = new UnitPoint(500, 500).ToGlobal(bounds);
        Assert.Equal(744.0, center.X, 6);
        Assert.Equal(414.0, center.Y, 6);

        var rectPrimitive = new DrawingPrimitive.Rectangle(new ScreenRect(100, 200, 250, 100), "red", 2.0, null);
        AnnotationItem? annotation = rectPrimitive.ToAnnotationItem(bounds);
        Assert.NotNull(annotation);
        Assert.Equal(bounds.MinX + bounds.Width * 0.1, annotation.Rect.MinX, 6);
        Assert.Equal(bounds.MinY + bounds.Height * 0.2, annotation.Rect.MinY, 6);
    }
}
