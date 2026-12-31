using System.Net;
using System.Text;
using System.Text.Json;
using AirCue.Core.Domain;
using AirCue.Core.Engine;
using AirCue.Core.Interop;
using AirCue.Core.Protocols;

namespace AirCue.Core.Tests;

// Never opens a socket. The real ModelClient, SSE decoder and Rust DSL parser run in-process.
internal sealed class OfflineModel : HttpMessageHandler
{
    public int Calls;
    public string Payload { get; private set; } = "";
    public Uri? Address { get; private set; }
    public bool HasCredential { get; private set; }
    public string? ToolName { get; init; }
    public Func<string, bool>? CheckCredential { get; init; }
    public Func<int, CancellationToken, Task<string>> Reply { get; set; } =
        (_, _) => Task.FromResult("""{"kind":"done","summary":"offline result"}""");

    protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
    {
        int count = Interlocked.Increment(ref Calls);
        Address = request.RequestUri;
        HasCredential = request.Headers.Authorization is { Scheme: "Bearer", Parameter: { Length: > 0 } value }
            && (CheckCredential?.Invoke(value) ?? true);
        Payload = await request.Content!.ReadAsStringAsync(ct);
        string command = await Reply(count, ct);
        string events = ToolName is null
            ? Chunk(new { content = command }, "stop")
            : Chunk(new
            {
                role = "assistant",
                tool_calls = new[] { new { index = 0, id = "call_1", type = "function",
                    function = new { name = ToolName, arguments = command[..(command.Length / 2)] } } }
            }, null) + Chunk(new
            {
                tool_calls = new[] { new { index = 0, function = new { arguments = command[(command.Length / 2)..] } } }
            }, "tool_calls");
        return new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new StringContent(events + "data: [DONE]\n\n", Encoding.UTF8, "text/event-stream")
        };

        static string Chunk(object delta, string? finish) => "data: " + JsonSerializer.Serialize(
            new { choices = new[] { new { index = 0, delta, finish_reason = finish } } }) + "\n\n";
    }
}

internal static class PlannerFixture
{
    public static readonly ScreenRect Bounds = new(0, 0, 240, 180);
    public static readonly WindowSnapshot Target = new(Environment.ProcessId + 1, 1001, "viewer.exe",
        "viewer.exe", "Viewer", "Viewer", Bounds, Bounds, IsForeground: true);
    public static readonly Preferences Prefs = new()
    {
        Providers = [new ProviderPreset { Id = "manual-default", BaseUrl = "http://127.0.0.1:8511/v1",
            ApiProtocol = ApiProtocol.Chat, Model = "offline-vision", UseToolCalls = false }],
        MaxSteps = 3, AutoEscalate = false, LongTermMemoryEnabled = false
    };

    public static readonly AccessibilityContext Ax = new("Viewer", Bounds, [], ControlRole.Document, false, null);
    public static PictureFrame Picture() =>
        new(240, 180, SyntheticFrameBuilder.CreateStructuredLuma(), SyntheticFrameBuilder.CreateRgbaChecker(240, 180),
            cachedJpeg: [0xFF, 0xD8, 0xFF, 0xD9]); // JPEG markers are enough to test wire serialization.
    public static PlannerRequest Request() => new(Guid.NewGuid(), 1, 0, "offline task",
        SyntheticFrameBuilder.CreateObservation(pid: Target.ProcessId, windowId: Target.WindowHandle, appId: Target.AppId,
            bounds: Bounds, accessibility: Ax, frame: Picture()), [], null, null, false, false);
    public static FakeSecretVaultAndPaths Vault() => new() { DesktopStatus = new SecureDesktopStatus(false, "Default", "unlocked") };
}

public sealed class ModelSessionPlannerTests
{
    private readonly FakeSecretVaultAndPaths _vault = PlannerFixture.Vault();
    private readonly FakeAppWorkspace _workspace = new() { Foreground = PlannerFixture.Target };

    private ModelSessionPlanner Create(ModelClient client) =>
        new(client, PlannerFixture.Prefs, PlannerFixture.Target, _workspace, _vault,
            new FakePlatformPolicy(), new CoreFfiClient(PlatformMode.Windows));

    [LiveCoreFact]
    public async Task SyntheticFrameAndStreamedActionRoundTrip()
    {
        using var fake = new OfflineModel();
        using var http = new HttpClient(fake);
        using var client = new ModelClient(http);
        var planner = Create(client);
        var response = await planner.PlanNextAsync(PlannerFixture.Request(), CancellationToken.None);
        Assert.Equal(ActionKind.Done, Assert.Single(response.Actions).Kind);
        Assert.Equal("offline result", response.Actions[0].Summary);
        Assert.Equal(1, fake.Calls);
        Assert.Equal("/v1/chat/completions", fake.Address!.AbsolutePath);
        Assert.False(fake.HasCredential);
        Assert.Contains("data:image/jpeg;base64,", fake.Payload, StringComparison.Ordinal);
        Assert.Contains("offline task", fake.Payload, StringComparison.Ordinal);
        using var json = JsonDocument.Parse(fake.Payload);
        Assert.Equal("offline-vision", json.RootElement.GetProperty("model").GetString());
        Assert.True(json.RootElement.GetProperty("stream").GetBoolean());
    }

    [Fact]
    public async Task MissingEndpointOrRemoteCredentialIsRejected()
    {
        await Assert.ThrowsAsync<DiveError>(() => ModelSessionPlanner.ValidateAsync(new Preferences(), _vault, CancellationToken.None));
        var prefs = PlannerFixture.Prefs with
        {
            Providers = [PlannerFixture.Prefs.ActiveProvider with { BaseUrl = "https://ark.cn-beijing.volces.com/api/v3" }]
        };
        await Assert.ThrowsAsync<DiveError>(() => ModelSessionPlanner.ValidateAsync(prefs, _vault, CancellationToken.None));
    }

    [LiveCoreFact]
    public async Task BeijingChatEndpointUsesScopedBearerAndJoinsSplitToolArgumentsOffline()
    {
        var provider = PlannerFixture.Prefs.ActiveProvider with
        {
            BaseUrl = "https://ark.cn-beijing.volces.com/api/v3",
            Model = "doubao-seed-2-0-lite-260428", UseToolCalls = true
        };
        var prefs = PlannerFixture.Prefs with { Providers = [provider] };
        string marker = Guid.NewGuid().ToString("N");
        await _vault.SetSecretAsync(provider.BaseUrl, marker.AsMemory());
        using var fake = new OfflineModel { ToolName = "operate", CheckCredential = value => value == marker };
        using var http = new HttpClient(fake);
        using var client = new ModelClient(http);
        var planner = new ModelSessionPlanner(client, prefs, PlannerFixture.Target, _workspace, _vault,
            new FakePlatformPolicy(), new CoreFfiClient(PlatformMode.Windows));
        var endpoint = await ModelSessionPlanner.ValidateAsync(prefs, _vault, CancellationToken.None);
        var result = await planner.PlanNextAsync(PlannerFixture.Request(), CancellationToken.None);
        Assert.Equal(1, fake.Calls);
        Assert.True(fake.HasCredential);
        Assert.False(fake.Payload.Contains(marker, StringComparison.Ordinal));
        Assert.Equal("https://ark.cn-beijing.volces.com/api/v3/chat/completions", endpoint.AbsoluteUri);
        Assert.Equal(endpoint, fake.Address);
        using var json = JsonDocument.Parse(fake.Payload);
        var body = json.RootElement;
        Assert.Equal(provider.Model, body.GetProperty("model").GetString());
        Assert.True(body.GetProperty("stream").GetBoolean());
        Assert.Equal("operate", body.GetProperty("tools")[0].GetProperty("function").GetProperty("name").GetString());
        Assert.Contains("data:image/jpeg;base64,", fake.Payload, StringComparison.Ordinal);
        Assert.Equal("offline result", Assert.Single(result.Actions).Summary);
    }

    [LiveCoreFact]
    public async Task UndeclaredToolCannotProduceAnAction()
    {
        using var fake = new OfflineModel { ToolName = "unknown_tool" };
        using var http = new HttpClient(fake);
        using var client = new ModelClient(http);
        var prefs = PlannerFixture.Prefs with
        {
            Providers = [PlannerFixture.Prefs.ActiveProvider with { UseToolCalls = true }]
        };
        var planner = new ModelSessionPlanner(client, prefs, PlannerFixture.Target, _workspace, _vault,
            new FakePlatformPolicy(), new CoreFfiClient(PlatformMode.Windows));
        await Assert.ThrowsAsync<DiveError>(() => planner.PlanNextAsync(PlannerFixture.Request(), CancellationToken.None));
        Assert.Equal(1, fake.Calls);
    }

    [Fact]
    public async Task ProtectedFramesAndChangedTargetNeverReachHttp()
    {
        using var fake = new OfflineModel();
        using var http = new HttpClient(fake);
        using var client = new ModelClient(http);
        var planner = Create(client);
        var request = PlannerFixture.Request();
        var frame = request.Frame;
        Observation[] unsafeFrames =
        [
            frame with { LimitedSharing = true }, frame with { IsDesktop = true }, frame with { IsElevated = true },
            frame with { Accessibility = frame.Accessibility with { Secure = true } },
            frame with { ProcessId = 0 }, frame with { WindowId = 42 },
            frame with { Picture = SyntheticFrameBuilder.CreateStructuredFrame(isBlank: true) }
        ];
        foreach (var blocked in unsafeFrames)
            await Assert.ThrowsAsync<DiveError>(() => planner.PlanNextAsync(request with { Frame = blocked }, CancellationToken.None));
        _workspace.Foreground = null;
        await Assert.ThrowsAsync<DiveError>(() => planner.PlanNextAsync(request, CancellationToken.None));
        Assert.Equal(0, fake.Calls);
    }

    [LiveCoreFact]
    public async Task LostFocusDuringRequestRejectsLateResult()
    {
        using var fake = new OfflineModel();
        fake.Reply = (_, _) =>
        {
            _workspace.Foreground = null;
            return Task.FromResult("""{"kind":"done","summary":"late result"}""");
        };
        using var http = new HttpClient(fake);
        using var client = new ModelClient(http);
        var error = await Assert.ThrowsAsync<DiveError>(() => Create(client).PlanNextAsync(PlannerFixture.Request(), CancellationToken.None));
        Assert.Contains("前台窗口", error.Message, StringComparison.Ordinal);
        Assert.Equal(1, fake.Calls);
    }

    [LiveCoreFact]
    public async Task InvalidModelReplyDoesNotTurnIntoAnAction()
    {
        using var fake = new OfflineModel { Reply = (_, _) => Task.FromResult("malformed answer") };
        using var http = new HttpClient(fake);
        using var client = new ModelClient(http);
        await Assert.ThrowsAsync<DiveError>(() => Create(client).PlanNextAsync(PlannerFixture.Request(), CancellationToken.None));
        Assert.Equal(1, fake.Calls);
    }

    [Fact]
    public async Task CancellationStopsTheInFlightRequest()
    {
        using var fake = new OfflineModel();
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        fake.Reply = async (_, token) =>
        {
            entered.TrySetResult();
            await Task.Delay(Timeout.Infinite, token);
            return "";
        };
        using var http = new HttpClient(fake);
        using var client = new ModelClient(http);
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(8));
        var planner = Create(client);
        var task = planner.PlanNextAsync(PlannerFixture.Request(), cts.Token);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(3));
        await cts.CancelAsync();
        await planner.CancelActiveTurnAsync();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => task);
        Assert.Equal(1, fake.Calls);
    }
}
