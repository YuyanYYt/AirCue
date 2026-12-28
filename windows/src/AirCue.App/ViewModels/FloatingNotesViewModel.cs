using System.Collections.ObjectModel;
using AirCue.Core.Domain;
using AirCue.Core.Protocols;
using AirCue.App.Services;

namespace AirCue.App.ViewModels;

/// <summary>
/// ViewModel for Surface #6: <c>FloatingNotesWindow</c> (<c>260x220 dip</c> Acrylic,
/// SQLite <see cref="NoteRecord"/> backing, topmost, double-click collapse, capture-hidden
/// by default with <c>[👁]</c> toggle, and secret paste warning/redaction).
/// </summary>
public sealed class FloatingNotesViewModel : ViewModelBase
{
    private readonly AirCueAppHost _host;
    private NoteRecord? _activeNote;
    private string _noteText = string.Empty;
    private bool _isCollapsed;
    private bool _isTopMost = true;
    private bool _hideFromCapture = true;
    private bool _hasSecretWarning;
    private string _statusMessage = string.Empty;

    /// <summary>Loaded SQLite <see cref="NoteRecord"/> items.</summary>
    public ObservableCollection<NoteRecord> Notes { get; } = [];

    /// <summary>Currently edited note record.</summary>
    public NoteRecord? ActiveNote
    {
        get => _activeNote;
        set
        {
            if (SetProperty(ref _activeNote, value))
            {
                _noteText = value?.Contents ?? string.Empty;
                OnPropertyChanged(nameof(NoteText));
                EvaluateSecretWarning(_noteText);
            }
        }
    }

    /// <summary>Bound editor contents with live secret scanning.</summary>
    public string NoteText
    {
        get => _noteText;
        set
        {
            if (SetProperty(ref _noteText, value))
            {
                EvaluateSecretWarning(value);
            }
        }
    }

    /// <summary>True when double-clicked into compact header-only strip.</summary>
    public bool IsCollapsed
    {
        get => _isCollapsed;
        set => SetProperty(ref _isCollapsed, value);
    }

    /// <summary>True when pinned above regular windows.</summary>
    public bool IsTopMost
    {
        get => _isTopMost;
        set => SetProperty(ref _isTopMost, value);
    }

    /// <summary>
    /// True by default (<c>WDA_EXCLUDEFROMCAPTURE</c> applied). Users can click <c>[👁]</c>
    /// to temporarily allow AI screenshots to read this note.
    /// </summary>
    public bool HideFromCapture
    {
        get => _hideFromCapture;
        set
        {
            if (SetProperty(ref _hideFromCapture, value))
            {
                OnPropertyChanged(nameof(CaptureVisibilityGlyph));
                OnPropertyChanged(nameof(CaptureVisibilityTooltip));
            }
        }
    }

    /// <summary>Glyph indicating capture privacy state.</summary>
    public string CaptureVisibilityGlyph => HideFromCapture ? "\uED1A" : "\uE7B3";

    /// <summary>Tooltip describing whether AI screenshots can see this note.</summary>
    public string CaptureVisibilityTooltip => HideFromCapture
        ? "当前对截图隐身（WDA_EXCLUDEFROMCAPTURE）；点击允许 AI 读取"
        : "当前允许 AI 截图读取此便签；点击重新隐藏";

    /// <summary>True when <see cref="SecretRedactor.Redact"/> detected secret-like patterns.</summary>
    public bool HasSecretWarning
    {
        get => _hasSecretWarning;
        private set => SetProperty(ref _hasSecretWarning, value);
    }

    /// <summary>Transient save/redaction status hint.</summary>
    public string StatusMessage
    {
        get => _statusMessage;
        private set => SetProperty(ref _statusMessage, value);
    }

    /// <summary>Initializes the ViewModel bound to <paramref name="host"/>.</summary>
    public FloatingNotesViewModel(AirCueAppHost host)
    {
        ArgumentNullException.ThrowIfNull(host);
        _host = host;
    }

    /// <summary>Loads <see cref="NoteRecord"/> rows from the SQLite callback.</summary>
    public async Task LoadAsync(CancellationToken ct = default)
    {
        var items = await _host.GetNotesAsync(ct);
        Notes.Clear();
        foreach (var item in items)
        {
            Notes.Add(item);
        }

        if (Notes.Count > 0 && ActiveNote is null)
        {
            ActiveNote = Notes[0];
        }
    }

    /// <summary>Redacts secret-like pasted content in place and displays a warning.</summary>
    public bool RedactSecretsNow()
    {
        string redacted = SecretRedactor.Redact(NoteText);
        if (!string.Equals(redacted, NoteText, StringComparison.Ordinal))
        {
            NoteText = redacted;
            StatusMessage = "已自动脱敏疑似密钥/密码内容。";
            return true;
        }
        return false;
    }

    /// <summary>Called on paste events to warn and optionally redact secret patterns.</summary>
    public bool HandlePastedText(string pastedText)
    {
        string redacted = SecretRedactor.Redact(pastedText);
        bool detected = !string.Equals(redacted, pastedText, StringComparison.Ordinal);
        if (detected)
        {
            HasSecretWarning = true;
            StatusMessage = "粘贴内容含疑似密钥，已提示脱敏。";
        }
        return detected;
    }

    /// <summary>
    /// Persists the current note to SQLite (auto-creates a record if needed).
    /// By default, detected secrets are automatically redacted before persistence unless
    /// <paramref name="allowUnredactedSecrets"/> is explicitly opted in.
    /// </summary>
    public async Task SaveCurrentAsync(CancellationToken ct = default, bool allowUnredactedSecrets = false)
    {
        string textToPersist = NoteText;
        string redacted = SecretRedactor.Redact(textToPersist);
        bool hadSecret = !string.Equals(redacted, textToPersist, StringComparison.Ordinal);
        if (hadSecret && !allowUnredactedSecrets)
        {
            textToPersist = redacted;
            HasSecretWarning = true;
            if (!string.Equals(_noteText, redacted, StringComparison.Ordinal))
            {
                _noteText = redacted;
                OnPropertyChanged(nameof(NoteText));
            }
        }

        var updated = ActiveNote is null
            ? new NoteRecord(Guid.NewGuid().ToString("N"), null, "note://scratchpad", textToPersist, DateTimeOffset.UtcNow)
            : ActiveNote with { Contents = textToPersist, Touched = DateTimeOffset.UtcNow };

        await _host.PersistNoteAsync(updated, ct);
        ActiveNote = updated;

        int idx = -1;
        for (int i = 0; i < Notes.Count; i++)
        {
            if (Notes[i].Id == updated.Id)
            {
                idx = i;
                break;
            }
        }
        if (idx >= 0)
        {
            Notes[idx] = updated;
        }
        else
        {
            Notes.Insert(0, updated);
        }
        StatusMessage = hadSecret && !allowUnredactedSecrets
            ? "检测到疑似密钥，已自动脱敏后保存至本地 SQLite。"
            : "已保存到本地 SQLite。";
    }

    /// <summary>Creates a blank new note.</summary>
    public async Task CreateNewNoteAsync(CancellationToken ct = default)
    {
        var note = new NoteRecord(Guid.NewGuid().ToString("N"), null, $"note://{DateTimeOffset.UtcNow:yyyyMMdd-HHmmss}", string.Empty, DateTimeOffset.UtcNow);
        Notes.Insert(0, note);
        ActiveNote = note;
        await _host.PersistNoteAsync(note, ct);
    }

    private void EvaluateSecretWarning(string text)
    {
        string redacted = SecretRedactor.Redact(text);
        HasSecretWarning = !string.Equals(redacted, text, StringComparison.Ordinal);
    }
}
