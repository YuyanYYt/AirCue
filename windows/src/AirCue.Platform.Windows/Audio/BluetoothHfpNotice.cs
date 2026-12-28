namespace AirCue.Platform.Windows.Audio;

/// <summary>Result of evaluating whether an audio capture endpoint exhibits Bluetooth HFP degradation.</summary>
/// <param name="IsBluetoothHfp">True when the endpoint appears to use Bluetooth Hands-Free Profile (HFP/HSP).</param>
/// <param name="Reason">Short diagnostic reason string when degraded.</param>
/// <param name="UserNotice">Localized user-facing warning explaining audio quality impact.</param>
public sealed record BluetoothHfpAssessment(
    bool IsBluetoothHfp,
    string? Reason = null,
    string? UserNotice = null)
{
    /// <summary>Non-degraded assessment.</summary>
    public static BluetoothHfpAssessment None { get; } = new(false);
}

/// <summary>
/// Heuristic detector for Bluetooth Hands-Free Profile (HFP/HSP) narrowband audio degradation
/// when Windows switches wireless headsets from A2DP stereo output into mono 8kHz/16kHz telephony mode.
/// </summary>
public static class BluetoothHfpNotice
{
    private static readonly string[] ExplicitHfpKeywords =
    [
        "hands-free",
        "hands free",
        "hfp",
        "hsp",
        "ag audio",
        "bthhfenum",
        "bthhf",
        "sco",
    ];

    private static readonly string[] BluetoothHints =
    [
        "bluetooth",
        "airpods",
        "freebuds",
        "buds",
        "wh-1000",
        "wf-1000",
        "qc45",
        "qc35",
        "bose",
        "jabra",
        "headset",
    ];

    /// <summary>Evaluates an audio capture device for Bluetooth HFP quality degradation.</summary>
    public static BluetoothHfpAssessment Evaluate(
        string? friendlyName,
        string? deviceId = null,
        int nativeSampleRateHz = 0,
        int nativeChannels = 0)
    {
        string name = (friendlyName ?? string.Empty).Trim();
        string id = (deviceId ?? string.Empty).Trim();
        string combined = $"{name} {id}";

        bool hasExplicitHfp = ContainsAny(combined, ExplicitHfpKeywords);
        bool looksBluetooth = ContainsAny(combined, BluetoothHints)
            || id.Contains("{0.0.1.", StringComparison.OrdinalIgnoreCase) && id.Contains("bth", StringComparison.OrdinalIgnoreCase);
        bool isNarrowbandMono = nativeSampleRateHz > 0 && nativeSampleRateHz <= 16000 && nativeChannels == 1;

        if (hasExplicitHfp)
        {
            return BuildWarning("endpoint_hfp_signature", name);
        }

        if (looksBluetooth && isNarrowbandMono)
        {
            return BuildWarning($"bluetooth_narrowband_mono_{nativeSampleRateHz}hz", name);
        }

        return BluetoothHfpAssessment.None;
    }

    private static BluetoothHfpAssessment BuildWarning(string reason, string deviceName)
    {
        string target = string.IsNullOrEmpty(deviceName) ? "蓝牙耳机" : $"「{deviceName}」";
        return new BluetoothHfpAssessment(
            IsBluetoothHfp: true,
            Reason: reason,
            UserNotice: $"检测到 {target} 可能处于蓝牙 HFP 通话模式，系统音频输出可能暂时降级为低音质单声道；如需高音质播放，可在 Windows 声音设置中切换为有线/USB 麦克风。");
    }

    private static bool ContainsAny(string source, string[] tokens)
    {
        foreach (string token in tokens)
        {
            if (source.Contains(token, StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
        }
        return false;
    }
}
