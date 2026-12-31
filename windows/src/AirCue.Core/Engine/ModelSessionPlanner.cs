using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using AirCue.Core.Interop;
using AirCue.Core.Protocols;

namespace AirCue.Core.Engine;

/// <summary>Runs the existing HTTP planner for one explicitly selected window and provider.</summary>
public sealed class ModelSessionPlanner(
    ModelClient client,
    Preferences preferences,
    WindowSnapshot target,
    IAppWorkspace workspace,
    ISecretVaultAndPaths vault,
    IPlatformPolicy policy,
    CoreFfiClient core) : ISessionPlanner
{
    /// <summary>Validates the selected model and its credential scope before accepting input.</summary>
    public static async Task<Uri> ValidateAsync(Preferences preferences, ISecretVaultAndPaths vault, CancellationToken ct)
    {
        var provider = preferences.ActiveProvider;
        if (string.IsNullOrWhiteSpace(provider.BaseUrl) || string.IsNullOrWhiteSpace(provider.Model))
            throw new DiveError("请先在设置中填写接口地址和视觉模型。");
        if (provider.ApiProtocol.IsRealtimeProtocol() || !provider.Capabilities.SupportsVision)
            throw new DiveError("请选择支持图像的 HTTP 模型。");

        _ = EndpointValidator.ValidateModelName(provider.Model);
        Uri endpoint = EndpointValidator.BuildHttpProtocolUri(provider.BaseUrl, provider.ApiProtocol);
        _ = await ReadKeyAsync(provider, vault, ct).ConfigureAwait(false);
        return endpoint;
    }

    private static async Task<string> ReadKeyAsync(ProviderPreset provider, ISecretVaultAndPaths vault, CancellationToken ct)
    {
        string scope = vault.NormalizeCredentialKey(provider.BaseUrl, isSpeech: false);
        string? key = await vault.GetSecretAsync(scope, ct).ConfigureAwait(false);
        if (string.IsNullOrWhiteSpace(key) && !EndpointValidator.IsLocal(provider.BaseUrl))
            throw new DiveError("当前接口缺少密钥，请在设置中保存后重试。");
        return key?.Trim() ?? string.Empty;
    }

    /// <inheritdoc />
    public async Task<PlannerResponse> PlanNextAsync(PlannerRequest request, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        Observation frame = request.Frame;
        frame.RequireVisualContent();
        if (frame.ProcessId != target.ProcessId || frame.WindowId != target.WindowHandle
            || frame.BundleOrAppId != target.AppId || frame.IsDesktop || frame.IsElevated
            || frame.Accessibility.Secure || frame.Accessibility.FocusedRole.IsProtectedInput()
            || policy.IsProtectedApp(target.AppId, target.ExecutablePath)
            || policy.IsCredentialVaultApp(target.AppId, target.ExecutablePath))
            throw new DiveError("目标已变化或包含受保护内容，已停止发送画面。");

        await RequireTargetAsync(ct).ConfigureAwait(false);
        var provider = preferences.ActiveProvider;
        string key = await ReadKeyAsync(provider, vault, ct).ConfigureAwait(false);
        string input = $"用户目标：{request.Goal}\n当前步骤：{request.Step}";
        if (request.History.Count > 0)
            input += "\n近期步骤（仅供参考）\n" + string.Join("\n", request.History.TakeLast(8)
                .Select(item => TextRedaction.Compact(TextRedaction.Redact(item), 300)));
        if (!string.IsNullOrWhiteSpace(request.DeadZoneSummary))
            input += "\n" + TextRedaction.Compact(TextRedaction.Redact(request.DeadZoneSummary), 400);

        var options = new ModelRequestOptions(
            preferences with { GuideMode = request.GuideMode, Strict = request.StrictMode },
            key, input, ImageJpeg: frame.Picture.GetOrEncodeJpeg(), WithElements: false,
            ImagePixelSize: new ScreenSize(frame.Picture.Width, frame.Picture.Height),
            PlatformPolicy: policy, CoreClient: core);

        PlannerStreamResult result;
        try
        {
            await RequireTargetAsync(ct).ConfigureAwait(false);
            result = await client.StreamPlanAsync(options, ct: ct).ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
        catch (OperationCanceledException) { throw new DiveError("模型请求超时，请重试。"); }
        catch (ModelFormatError) { throw new DiveError("模型回复不符合操作协议，请检查模型设置。"); }
        catch (Exception ex) when (ex is not OutOfMemoryException)
        {
            // Never relay remote response bodies, authorization headers or user input to the UI/log.
            throw new DiveError("模型请求失败，请检查网络、接口和凭据。");
        }

        ct.ThrowIfCancellationRequested();
        if (result.IsAmbientIgnored || result.Commands.Count != 1
            || result.Commands[0] is not DecodedCommand.ActionCommand command)
            throw new DiveError("模型未给出可核验的单步操作，已停止。");

        // A response arriving after focus has moved must not operate on a different window.
        await RequireTargetAsync(ct).ConfigureAwait(false);
        return new PlannerResponse([command.Action], ModelName: provider.Model);
    }

    private async Task RequireTargetAsync(CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        var current = await workspace.GetForegroundWindowAsync(ct).ConfigureAwait(false);
        if (current is null || current.ProcessId != target.ProcessId || current.WindowHandle != target.WindowHandle
            || current.AppId != target.AppId || current.IsDesktop || current.IsElevated || current.IsSelfProcess
            || current.IsSecureDesktop || current.IsCloaked || current.IsMinimized || vault.QuerySecureDesktopStatus().IsSecure)
            throw new DiveError("前台窗口已变化或不可用，任务已停止。");
    }

    /// <inheritdoc />
    public Task CancelActiveTurnAsync()
    {
        client.CancelActiveTurn();
        return Task.CompletedTask;
    }
}
