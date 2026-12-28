using System.Text.Json;
using System.Text.Json.Serialization;

namespace AirCue.Core.Interop;

/// <summary>
/// Centralized strict JSON serialization options for Rust core FFI boundaries and preferences.
/// Enforces <see cref="JsonIgnoreCondition.WhenWritingNull"/> so Rust <c>#[serde(deny_unknown_fields)]</c>
/// structs with non-null defaults never receive explicit <c>null</c> properties.
/// </summary>
public static class CoreJsonOptions
{
    /// <summary>Strict options for encoding/decoding Rust FFI payloads (<c>Action</c>, <c>LocalReview</c>, <c>ReviewResult</c>).</summary>
    public static JsonSerializerOptions Ffi { get; } = CreateFfiOptions();

    /// <summary>Strict options for persisted preferences and profile snapshots.</summary>
    public static JsonSerializerOptions Preferences { get; } = CreatePreferencesOptions();

    private static JsonSerializerOptions CreateFfiOptions()
    {
        var opts = new JsonSerializerOptions
        {
            PropertyNameCaseInsensitive = false,
            AllowTrailingCommas = false,
            ReadCommentHandling = JsonCommentHandling.Disallow,
            DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
            MaxDepth = 32,
            NumberHandling = JsonNumberHandling.Strict,
            WriteIndented = false,
        };
        opts.MakeReadOnly(populateMissingResolver: true);
        return opts;
    }

    private static JsonSerializerOptions CreatePreferencesOptions()
    {
        var opts = new JsonSerializerOptions
        {
            PropertyNameCaseInsensitive = false,
            AllowTrailingCommas = false,
            ReadCommentHandling = JsonCommentHandling.Disallow,
            DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
            MaxDepth = 32,
            WriteIndented = true,
        };
        opts.MakeReadOnly(populateMissingResolver: true);
        return opts;
    }
}
