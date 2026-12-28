using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using AirCue.Core.Domain;
using CoreAction = AirCue.Core.Domain.Action;

namespace AirCue.Core.Interop;

/// <summary>
/// High-level, fail-closed safe wrapper around <see cref="CoreNative"/> returning typed domain objects.
/// Enforces <c>CPT_MAX_JSON_BYTES</c>, exact buffer lengths on <c>cpt_delta</c>, and single-use
/// ownership cleanup via <see cref="SafeRustString"/>.
/// </summary>
public sealed class CoreFfiClient
{
    private readonly PlatformMode _defaultPlatform;

    /// <summary>Shared default client targeting <see cref="PlatformIdentity.CurrentMode"/>.</summary>
    public static CoreFfiClient Shared { get; } = new(PlatformIdentity.CurrentMode);

    /// <summary>Initializes a client scoped to <paramref name="defaultPlatform"/>.</summary>
    public CoreFfiClient(PlatformMode defaultPlatform)
    {
        _defaultPlatform = defaultPlatform;
    }

    /// <summary>Default platform ID passed to <c>*_platform</c> exports.</summary>
    public PlatformMode DefaultPlatform => _defaultPlatform;

    // -------------------------------------------------------------------------
    // Raw UTF-8 entry points
    // -------------------------------------------------------------------------

    /// <summary>Calls <c>cpt_validate_platform</c> and returns the raw UTF-8 JSON response.</summary>
    public unsafe string ValidateRaw(ReadOnlySpan<byte> utf8Json, PlatformMode? platform = null)
    {
        EnsureValidJsonLength(utf8Json.Length);
        uint platformId = (uint)(platform ?? _defaultPlatform);
        fixed (byte* ptr = utf8Json)
        {
            using var result = SafeRustString.TakeOwnership(CoreNative.cpt_validate_platform(ptr, (nuint)utf8Json.Length, platformId));
            return ReadOrThrow(result, "动作长度超出限制或核心校验返回空结果。");
        }
    }

    /// <summary>Calls legacy macOS-compatible <c>cpt_validate</c> and returns the raw UTF-8 JSON response.</summary>
    public unsafe string ValidateLegacyRaw(ReadOnlySpan<byte> utf8Json)
    {
        EnsureValidJsonLength(utf8Json.Length);
        fixed (byte* ptr = utf8Json)
        {
            using var result = SafeRustString.TakeOwnership(CoreNative.cpt_validate(ptr, (nuint)utf8Json.Length));
            return ReadOrThrow(result, "动作长度超出限制或核心校验返回空结果。");
        }
    }

    /// <summary>Calls <c>cpt_review_platform</c> and returns the raw UTF-8 JSON response.</summary>
    public unsafe string ReviewRaw(ReadOnlySpan<byte> utf8Json, PlatformMode? platform = null)
    {
        EnsureValidJsonLength(utf8Json.Length);
        uint platformId = (uint)(platform ?? _defaultPlatform);
        fixed (byte* ptr = utf8Json)
        {
            using var result = SafeRustString.TakeOwnership(CoreNative.cpt_review_platform(ptr, (nuint)utf8Json.Length, platformId));
            return ReadOrThrow(result, "审查载荷超出限制或核心审查返回空结果。");
        }
    }

    /// <summary>Calls legacy macOS-compatible <c>cpt_review</c> and returns the raw UTF-8 JSON response.</summary>
    public unsafe string ReviewLegacyRaw(ReadOnlySpan<byte> utf8Json)
    {
        EnsureValidJsonLength(utf8Json.Length);
        fixed (byte* ptr = utf8Json)
        {
            using var result = SafeRustString.TakeOwnership(CoreNative.cpt_review(ptr, (nuint)utf8Json.Length));
            return ReadOrThrow(result, "审查载荷超出限制或核心审查返回空结果。");
        }
    }

    /// <summary>Calls <c>cpt_parse_dsl_platform</c> and returns the raw UTF-8 JSON response.</summary>
    public unsafe string ParseDslRaw(ReadOnlySpan<byte> utf8Input, PlatformMode? platform = null)
    {
        EnsureValidJsonLength(utf8Input.Length);
        uint platformId = (uint)(platform ?? _defaultPlatform);
        fixed (byte* ptr = utf8Input)
        {
            using var result = SafeRustString.TakeOwnership(CoreNative.cpt_parse_dsl_platform(ptr, (nuint)utf8Input.Length, platformId));
            return ReadOrThrow(result, "指令长度超出限制或核心解析返回空结果。");
        }
    }

    /// <summary>Calls legacy macOS-compatible <c>cpt_parse_dsl</c> and returns the raw UTF-8 JSON response.</summary>
    public unsafe string ParseDslLegacyRaw(ReadOnlySpan<byte> utf8Input)
    {
        EnsureValidJsonLength(utf8Input.Length);
        fixed (byte* ptr = utf8Input)
        {
            using var result = SafeRustString.TakeOwnership(CoreNative.cpt_parse_dsl(ptr, (nuint)utf8Input.Length));
            return ReadOrThrow(result, "指令长度超出限制或核心解析返回空结果。");
        }
    }

    // -------------------------------------------------------------------------
    // Typed high-level entry points
    // -------------------------------------------------------------------------

    /// <summary>Validates a JSON action payload via <c>cpt_validate_platform</c>.</summary>
    public CoreValidationResult Validate(string json, PlatformMode? platform = null)
    {
        byte[] bytes = Encoding.UTF8.GetBytes(json ?? string.Empty);
        return Validate(bytes, platform);
    }

    /// <summary>Validates a UTF-8 JSON action payload via <c>cpt_validate_platform</c>.</summary>
    public CoreValidationResult Validate(ReadOnlySpan<byte> utf8Json, PlatformMode? platform = null)
    {
        if (utf8Json.IsEmpty || utf8Json.Length > CoreNative.MaxJsonBytes)
        {
            return new CoreValidationResult { Error = "动作长度超出限制。", Invalid = true };
        }

        string raw = ValidateRaw(utf8Json, platform);
        return JsonSerializer.Deserialize<CoreValidationResult>(raw, CoreJsonOptions.Ffi)
            ?? new CoreValidationResult { Error = "核心校验返回空 JSON。", Invalid = true };
    }

    /// <summary>
    /// Validates and parses an action JSON string, throwing <see cref="ModelFormatError"/> on failure
    /// (mirrors macOS <c>Core.parse(_:)</c>).
    /// </summary>
    public CoreAction ParseAction(string json, PlatformMode? platform = null)
    {
        var result = Validate(json, platform);
        if (result.Action is null || result.Invalid)
        {
            throw new ModelFormatError(result.Error ?? "无法解析动作。");
        }
        return result.Action;
    }

    /// <summary>
    /// Reviews an action context via <c>cpt_review_platform</c>. Always fails closed to
    /// <see cref="ReviewDecision.Block"/> / <see cref="RiskLevel.High"/> if payload size,
    /// native call, or JSON decoding fails.
    /// </summary>
    public ReviewResult Review(LocalReview context, PlatformMode? platform = null)
    {
        ArgumentNullException.ThrowIfNull(context);
        byte[] payload;
        try
        {
            payload = JsonSerializer.SerializeToUtf8Bytes(context, CoreJsonOptions.Ffi);
        }
        catch (Exception ex) when (ex is JsonException or NotSupportedException)
        {
            return ReviewResult.Blocked($"审查载荷序列化失败：{ex.Message}");
        }

        if (payload.Length == 0 || payload.Length > CoreNative.MaxJsonBytes)
        {
            return ReviewResult.Blocked("动作审查数据长度超出限制，已阻止。");
        }

        try
        {
            string raw = ReviewRaw(payload, platform);
            var decoded = JsonSerializer.Deserialize<ReviewResult>(raw, CoreJsonOptions.Ffi);
            if (decoded is null)
            {
                return ReviewResult.Blocked("本机未能解析审查结果，已阻止。", reasonCode: "invalid_review_json");
            }
            // Enforce Core/cpt_core_ffi.h fail-closed invariant: hard_block == (decision == "block").
            if (decoded.HardBlock == true && decoded.Decision != ReviewDecision.Block)
            {
                return decoded with { Decision = ReviewDecision.Block, Risk = RiskLevel.High };
            }
            if (decoded.Decision == ReviewDecision.Block && decoded.HardBlock != true)
            {
                return decoded with { HardBlock = true };
            }
            return decoded;
        }
        catch (Exception ex) when (ex is DiveError or JsonException or DllNotFoundException or EntryPointNotFoundException or BadImageFormatException or UnauthorizedAccessException or InvalidOperationException)
        {
            return ReviewResult.Blocked($"本机未能验证动作，已停止。（{ex.GetType().Name}）", reasonCode: "ffi_exception");
        }
    }

    /// <summary>
    /// Parses a JSON, array, or line-oriented DSL payload via <c>cpt_parse_dsl_platform</c>.
    /// SECURITY CONTRACT: <c>cpt_parse_dsl_platform</c> does NOT run safety review; callers MUST pass
    /// every parsed <see cref="CoreAction"/> through <see cref="Review"/> before execution.
    /// </summary>
    public CoreDslResult ParseDsl(string input, PlatformMode? platform = null)
    {
        byte[] bytes = Encoding.UTF8.GetBytes(input ?? string.Empty);
        return ParseDsl(bytes, platform);
    }

    /// <summary>
    /// Parses UTF-8 DSL bytes via <c>cpt_parse_dsl_platform</c>.
    /// SECURITY CONTRACT: <c>cpt_parse_dsl_platform</c> does NOT run safety review; callers MUST pass
    /// every parsed <see cref="CoreAction"/> through <see cref="Review"/> before execution.
    /// </summary>
    public CoreDslResult ParseDsl(ReadOnlySpan<byte> utf8Input, PlatformMode? platform = null)
    {
        if (utf8Input.IsEmpty || utf8Input.Length > CoreNative.MaxJsonBytes)
        {
            return new CoreDslResult([], false, "指令内容为空或超出 65536 字节限制。", true);
        }

        string raw = ParseDslRaw(utf8Input, platform);
        var envelope = JsonSerializer.Deserialize<WireEnvelope>(raw, CoreJsonOptions.Ffi);
        if (envelope is null)
        {
            return new CoreDslResult([], false, "核心解析返回空 JSON。", true);
        }

        if (envelope.Invalid == true || !string.IsNullOrEmpty(envelope.Error))
        {
            return new CoreDslResult([], envelope.Repaired ?? false, envelope.Error ?? "指令格式无效。", true, envelope.ReasonCode);
        }

        if (envelope.Commands is null)
        {
            return new CoreDslResult([], envelope.Repaired ?? false, "指令结果缺少 commands 字段。", true, envelope.ReasonCode);
        }

        var decoded = new List<DecodedCommand>(envelope.Commands.Count);
        foreach (var wire in envelope.Commands)
        {
            try
            {
                decoded.AddRange(wire.DecodeAll());
            }
            catch (ModelFormatError ex)
            {
                return new CoreDslResult([], envelope.Repaired ?? false, ex.Description, true, envelope.ReasonCode);
            }
        }

        return new CoreDslResult(decoded, envelope.Repaired ?? false, null, false, envelope.ReasonCode);
    }

    /// <summary>
    /// Maps a normalized 0..1000 coordinate into <c>[origin, origin + span)</c> via <c>cpt_map</c>.
    /// Validates bounds before calling native code and returns <see cref="double.NaN"/> for invalid inputs.
    /// </summary>
    public static double Map(ushort unit, double origin, double span)
    {
        if (unit > 1000 || !double.IsFinite(origin) || !double.IsFinite(span) || span < 1.0)
        {
            return double.NaN;
        }
        return CoreNative.cpt_map(unit, origin, span);
    }

    /// <summary>
    /// Computes the fraction of luminance samples differing by more than 20 via <c>cpt_delta</c>.
    /// Enforces exact matching buffer lengths before crossing FFI (returns <c>1.0</c> on mismatch/invalid input).
    /// </summary>
    public static unsafe double Delta(ReadOnlySpan<byte> before, ReadOnlySpan<byte> after)
    {
        if (before.IsEmpty || before.Length != after.Length || before.Length > CoreNative.MaxDeltaBytes)
        {
            return 1.0;
        }

        fixed (byte* a = before)
        fixed (byte* b = after)
        {
            return CoreNative.cpt_delta(a, b, (nuint)before.Length);
        }
    }

    /// <summary>
    /// Runs a lightweight startup ABI self-test against the loaded <c>cptdive_core</c> binary.
    /// Verifies coordinate mapping, delta calculation, action validation, DSL parsing,
    /// and fail-closed review of a protected/secure-desktop action.
    /// </summary>
    public CoreSelfTestResult RunSelfTest(PlatformMode? platform = null)
    {
        PlatformMode target = platform ?? _defaultPlatform;
        try
        {
            double mapped = Map(500, 0.0, 1000.0);
            if (!double.IsFinite(mapped) || Math.Abs(mapped - 500.0) > 1e-6)
            {
                return new CoreSelfTestResult(false, target, $"cpt_map returned unexpected value: {mapped}");
            }

            ReadOnlySpan<byte> same = [10, 20, 30, 40];
            double zeroDelta = Delta(same, same);
            if (!double.IsFinite(zeroDelta) || zeroDelta != 0.0)
            {
                return new CoreSelfTestResult(false, target, $"cpt_delta returned unexpected value for equal buffers: {zeroDelta}");
            }

            var validation = Validate("""{"kind":"wait","ms":100}""", target);
            if (!validation.IsValid || validation.Action?.Kind != ActionKind.Wait)
            {
                return new CoreSelfTestResult(false, target, $"cpt_validate_platform failed: {validation.Error}");
            }

            var secureReview = Review(new LocalReview
            {
                Action = new CoreAction { Kind = ActionKind.Text, Text = "probe" },
                Bundle = target == PlatformMode.Windows ? "notepad.exe" : "com.example.editor",
                Role = "AXTextField",
                Secure = true,
                Strict = false,
                ExpectedApp = true,
                ExplicitText = true,
            }, target);
            if (secureReview.Decision != ReviewDecision.Block)
            {
                return new CoreSelfTestResult(false, target, $"cpt_review_platform did not block secure=true text action (got {secureReview.Decision}).");
            }

            var dsl = ParseDsl("""{"kind":"wait","ms":50}""", target);
            if (!dsl.IsValid)
            {
                return new CoreSelfTestResult(false, target, $"cpt_parse_dsl_platform failed: {dsl.Error}");
            }

            return new CoreSelfTestResult(true, target);
        }
        catch (Exception ex) when (ex is DiveError or DllNotFoundException or EntryPointNotFoundException or BadImageFormatException or UnauthorizedAccessException or InvalidOperationException or JsonException)
        {
            return new CoreSelfTestResult(false, target, $"{ex.GetType().Name}: {ex.Message}");
        }
    }

    private static void EnsureValidJsonLength(int length)
    {
        if (length <= 0 || length > CoreNative.MaxJsonBytes)
        {
            throw new DiveError($"数据长度必须在 1..{CoreNative.MaxJsonBytes} 字节之间（实际 {length} 字节）。");
        }
    }

    private static string ReadOrThrow(SafeRustString handle, string errorMessage)
    {
        if (handle.IsInvalid)
        {
            throw new DiveError(errorMessage);
        }
        return handle.ReadUtf8() ?? throw new DiveError(errorMessage);
    }

    // -------------------------------------------------------------------------
    // Wire DTOs mirroring Core/src/tokenizer.rs JSON envelope byte-for-byte
    // -------------------------------------------------------------------------

    private sealed class WireEnvelope
    {
        [JsonPropertyName("commands")]
        public List<WireCommand>? Commands { get; init; }

        [JsonPropertyName("repaired")]
        public bool? Repaired { get; init; }

        [JsonPropertyName("error")]
        public string? Error { get; init; }

        [JsonPropertyName("invalid")]
        public bool? Invalid { get; init; }

        [JsonPropertyName("reason_code")]
        public string? ReasonCode { get; init; }
    }

    private sealed class WireCommand
    {
        [JsonPropertyName("type")]
        public string? Type { get; init; }

        [JsonPropertyName("action")]
        public CoreAction? Action { get; init; }

        [JsonPropertyName("text")]
        public string? Text { get; init; }

        [JsonPropertyName("primitive")]
        public string? Primitive { get; init; }

        [JsonPropertyName("from")]
        public UnitPoint? From { get; init; }

        [JsonPropertyName("to")]
        public UnitPoint? To { get; init; }

        [JsonPropertyName("points")]
        public List<UnitPoint>? Points { get; init; }

        [JsonPropertyName("x")]
        public double? X { get; init; }

        [JsonPropertyName("y")]
        public double? Y { get; init; }

        [JsonPropertyName("w")]
        public double? W { get; init; }

        [JsonPropertyName("h")]
        public double? H { get; init; }

        [JsonPropertyName("center")]
        public UnitPoint? Center { get; init; }

        [JsonPropertyName("radius")]
        public double? Radius { get; init; }

        [JsonPropertyName("startAngle")]
        public double? StartAngle { get; init; }

        [JsonPropertyName("endAngle")]
        public double? EndAngle { get; init; }

        [JsonPropertyName("point")]
        public UnitPoint? Point { get; init; }

        [JsonPropertyName("color")]
        public string? Color { get; init; }

        [JsonPropertyName("size")]
        public double? Size { get; init; }

        [JsonPropertyName("speed")]
        public double? Speed { get; init; }

        [JsonPropertyName("label")]
        public string? Label { get; init; }

        [JsonPropertyName("mode")]
        public string? Mode { get; init; }

        [JsonPropertyName("op")]
        public string? Op { get; init; }

        public IEnumerable<DecodedCommand> DecodeAll()
        {
            switch (Type)
            {
                case "action":
                    if (Action is null)
                    {
                        throw new ModelFormatError("动作指令缺少 action 字段。");
                    }
                    yield return new DecodedCommand.ActionCommand(Action);
                    yield break;

                case "speech":
                    if (string.IsNullOrWhiteSpace(Text))
                    {
                        throw new ModelFormatError("语音指令缺少文本内容。");
                    }
                    yield return new DecodedCommand.SpeechCommand(Text);
                    yield break;

                case "drawing":
                    if (string.IsNullOrWhiteSpace(Primitive))
                    {
                        throw new ModelFormatError("绘图指令缺少 primitive 字段。");
                    }
                    foreach (var cmd in DecodeDrawing(Primitive))
                    {
                        yield return cmd;
                    }
                    yield break;

                default:
                    throw new ModelFormatError($"不支持的指令类型：{Type}");
            }
        }

        private IEnumerable<DecodedCommand> DecodeDrawing(string primitive)
        {
            string resolvedColor = Color ?? "red";
            double resolvedSize = Size ?? 3.0;
            string cleanLabel = TextRedaction.Trimmed(Label);

            switch (primitive)
            {
                case "line":
                    if (From is not UnitPoint lf || To is not UnitPoint lt)
                    {
                        throw new ModelFormatError("line 缺少起点或终点。");
                    }
                    yield return new DecodedCommand.DrawingCommand(new DrawingPrimitive.Line(lf, lt, resolvedColor, resolvedSize, Speed));
                    yield break;

                case "polyline":
                    if (Points is null || Points.Count < 2)
                    {
                        throw new ModelFormatError("polyline 至少需要 2 个坐标点。");
                    }
                    yield return new DecodedCommand.DrawingCommand(new DrawingPrimitive.Polyline(Points, resolvedColor, resolvedSize, Speed));
                    yield break;

                case "rectangle":
                    if (!X.HasValue || !Y.HasValue || !W.HasValue || !H.HasValue)
                    {
                        throw new ModelFormatError("rectangle 缺少几何参数。");
                    }
                    yield return new DecodedCommand.DrawingCommand(
                        new DrawingPrimitive.Rectangle(new ScreenRect(X.Value, Y.Value, W.Value, H.Value), resolvedColor, resolvedSize, Speed));
                    if (cleanLabel.Length > 0)
                    {
                        ushort ax = ClampUnit(X.Value + W.Value * 0.5);
                        ushort ay = ClampUnit(Y.Value > 36 ? Y.Value - 20 : Math.Min(1000, Y.Value + H.Value + 20));
                        yield return new DecodedCommand.DrawingCommand(
                            new DrawingPrimitive.Text1(new UnitPoint(ax, ay), cleanLabel, resolvedColor, resolvedSize));
                    }
                    yield break;

                case "circle":
                    if (Center is not UnitPoint cc || !Radius.HasValue)
                    {
                        throw new ModelFormatError("circle 缺少圆心或半径。");
                    }
                    yield return new DecodedCommand.DrawingCommand(
                        new DrawingPrimitive.Circle(cc, Radius.Value, resolvedColor, resolvedSize, Speed));
                    if (cleanLabel.Length > 0)
                    {
                        double topY = cc.Y - Radius.Value;
                        ushort ay = ClampUnit(topY > 30 ? topY - 18 : Math.Min(1000, cc.Y + Radius.Value + 18));
                        yield return new DecodedCommand.DrawingCommand(
                            new DrawingPrimitive.Text1(new UnitPoint(cc.X, ay), cleanLabel, resolvedColor, resolvedSize));
                    }
                    yield break;

                case "arc":
                    if (Center is not UnitPoint ac || !Radius.HasValue || !StartAngle.HasValue || !EndAngle.HasValue)
                    {
                        throw new ModelFormatError("arc 缺少圆心、半径或角度。");
                    }
                    yield return new DecodedCommand.DrawingCommand(
                        new DrawingPrimitive.Arc(ac, Radius.Value, StartAngle.Value, EndAngle.Value, resolvedColor, resolvedSize, Speed));
                    yield break;

                case "arrow":
                    if (From is not UnitPoint af || To is not UnitPoint at)
                    {
                        throw new ModelFormatError("arrow 缺少起点或终点。");
                    }
                    yield return new DecodedCommand.DrawingCommand(
                        new DrawingPrimitive.Arrow(af, at, resolvedColor, resolvedSize, Speed));
                    if (cleanLabel.Length > 0)
                    {
                        ushort mx = ClampUnit((af.X + at.X) * 0.5);
                        ushort my = ClampUnit(Math.Min(af.Y, at.Y) > 28 ? Math.Min(af.Y, at.Y) - 18 : Math.Max(af.Y, at.Y) + 18);
                        yield return new DecodedCommand.DrawingCommand(
                            new DrawingPrimitive.Text1(new UnitPoint(mx, my), cleanLabel, resolvedColor, resolvedSize));
                    }
                    yield break;

                case "text1":
                    if (Point is not UnitPoint tp || string.IsNullOrWhiteSpace(Text))
                    {
                        throw new ModelFormatError("text1 缺少坐标或文本。");
                    }
                    yield return new DecodedCommand.DrawingCommand(
                        new DrawingPrimitive.Text1(tp, Text, resolvedColor, resolvedSize));
                    yield break;

                case "background":
                    yield return new DecodedCommand.DrawingCommand(new DrawingPrimitive.Background(DecodeBackground()));
                    yield break;

                case "erase":
                    if (Point is not UnitPoint ep)
                    {
                        throw new ModelFormatError("erase 缺少坐标。");
                    }
                    yield return new DecodedCommand.DrawingCommand(new DrawingPrimitive.Erase(ep));
                    yield break;

                case "selection":
                    yield return new DecodedCommand.DrawingCommand(new DrawingPrimitive.Selection(DecodeSelection()));
                    yield break;

                case "clear":
                    yield return new DecodedCommand.DrawingCommand(new DrawingPrimitive.Clear());
                    yield break;

                default:
                    throw new ModelFormatError($"不支持的绘图原语：{primitive}");
            }
        }

        private BackgroundCommand DecodeBackground() => Mode switch
        {
            "on" => new BackgroundCommand.On(Color ?? "black"),
            "off" => new BackgroundCommand.Off(),
            "down" => new BackgroundCommand.Down(),
            "up" => new BackgroundCommand.Up(),
            "move" when Point is UnitPoint pt => new BackgroundCommand.Move(pt),
            _ => throw new ModelFormatError($"无效的 background 指令：{Mode}"),
        };

        private SelectionCommand DecodeSelection() => Op switch
        {
            "copy" => new SelectionCommand.Copy(),
            "cut" => new SelectionCommand.Cut(),
            "paste" => new SelectionCommand.Paste(Point),
            _ => throw new ModelFormatError($"无效的 selection 操作：{Op}"),
        };

        private static ushort ClampUnit(double value) =>
            double.IsFinite(value)
                ? (ushort)Math.Clamp(Math.Round(value, MidpointRounding.AwayFromZero), 0.0, 1000.0)
                : (ushort)0;
    }
}
