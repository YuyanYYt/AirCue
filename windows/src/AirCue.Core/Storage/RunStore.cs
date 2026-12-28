using System.Globalization;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using AirCue.Core.Memory;
using AirCue.Core.Protocols;
using Microsoft.Data.Sqlite;
using Microsoft.Win32.SafeHandles;

namespace AirCue.Core.Storage;

/// <summary>
/// Persisted steering state row from the SQLite <c>state</c> singleton table.
/// </summary>
/// <param name="Revision">Monotonic steering revision counter.</param>
/// <param name="LastRunId">Last active run identifier.</param>
/// <param name="UpdatedAt">UTC timestamp when state was last saved.</param>
public sealed record SteeringStateRecord(int Revision, string LastRunId, DateTimeOffset UpdatedAt);

/// <summary>
/// Persisted local long-term preference memory entry stored in the <c>memories</c> table.
/// </summary>
public sealed record StoredMemoryRecord(
    string Id,
    string Category,
    string Content,
    int Hits,
    DateTimeOffset UpdatedAt);

/// <summary>
/// SQLite WAL persistence store backed by <c>Microsoft.Data.Sqlite</c>.
/// Manages the 7-table schema (<c>runs</c>, <c>events</c>, <c>tasks</c>, <c>notes</c>,
/// <c>state</c>, <c>rtc_reservation</c>, <c>memories</c>).
/// Only task text, redacted notes, and short diagnostic descriptions enter this database;
/// screenshots, raw accessibility trees, credentials, and audio are never persisted.
/// </summary>
public sealed class RunStore : IDisposable
{
    /// <summary>Default SQLite busy timeout in milliseconds.</summary>
    public const int BusyTimeoutMs = 800;

    private readonly SqliteConnection _connection;
    private readonly INanoClock _clock;
    private readonly object _gate = new();
    private bool _disposed;

    /// <summary>Absolute path to the SQLite database file.</summary>
    public string DatabasePath { get; }

    /// <summary>True when opened in read-only mode.</summary>
    public bool IsReadOnly { get; }

    /// <summary>Opens (and initializes if writable) <see cref="RunStore"/> using <paramref name="vault"/>.</summary>
    public RunStore(ISecretVaultAndPaths vault, bool readOnly = false, INanoClock? clock = null)
        : this(
            (vault ?? throw new ArgumentNullException(nameof(vault))).HistoryDatabasePath,
            readOnly,
            vault,
            clock)
    {
    }

    /// <summary>Opens (and initializes if writable) <see cref="RunStore"/> at <paramref name="databasePath"/>.</summary>
    public RunStore(
        string databasePath,
        bool readOnly = false,
        ISecretVaultAndPaths? vault = null,
        INanoClock? clock = null)
    {
        if (string.IsNullOrWhiteSpace(databasePath))
        {
            throw new ArgumentException("Database path must not be empty.", nameof(databasePath));
        }

        DatabasePath = Path.GetFullPath(databasePath);
        _clock = clock ?? SystemNanoClock.Shared;
        IsReadOnly = readOnly;

        string? directory = Path.GetDirectoryName(DatabasePath);
        if (!string.IsNullOrEmpty(directory))
        {
            if (vault is not null)
            {
                vault.EnsureSafeStoragePath(directory, isDirectory: true);
            }
            else
            {
                StandalonePathSecurity.EnsureSafeDirectory(directory, createIfMissing: !readOnly);
            }
        }

        string[] dbFiles = [DatabasePath, DatabasePath + "-wal", DatabasePath + "-shm", DatabasePath + "-journal"];
        if (vault is not null)
        {
            if (File.Exists(DatabasePath) || !readOnly)
            {
                vault.EnsureSafeStoragePath(DatabasePath, isDirectory: false);
            }
            foreach (string sidecar in dbFiles[1..])
            {
                if (File.Exists(sidecar))
                {
                    vault.EnsureSafeStoragePath(sidecar, isDirectory: false);
                }
            }
        }
        else
        {
            foreach (string candidate in dbFiles)
            {
                if (File.Exists(candidate))
                {
                    StandalonePathSecurity.EnsureSafeExistingFile(candidate, "数据库路径");
                }
            }
        }

        var builder = new SqliteConnectionStringBuilder
        {
            DataSource = DatabasePath,
            Mode = readOnly ? SqliteOpenMode.ReadOnly : SqliteOpenMode.ReadWriteCreate,
            Cache = SqliteCacheMode.Private,
            Pooling = false,
            DefaultTimeout = 1,
        };

        _connection = new SqliteConnection(builder.ConnectionString);
        try
        {
            _connection.Open();
            ConfigureDatabase(readOnly);
            if (vault is null && !readOnly)
            {
                foreach (string candidate in dbFiles)
                {
                    if (File.Exists(candidate))
                    {
                        StandalonePathSecurity.EnsureSafeExistingFile(candidate, "数据库路径");
                        StandalonePathSecurity.ApplyOwnerOnlyAcl(candidate, isDirectory: false);
                    }
                }
            }
        }
        catch (SqliteException ex)
        {
            _connection.Dispose();
            throw WrapSqliteError(ex, "无法打开任务记录数据库。");
        }
        catch
        {
            _connection.Dispose();
            throw;
        }
    }

    private void ConfigureDatabase(bool readOnly)
    {
        ExecuteNonQuery($"PRAGMA busy_timeout={BusyTimeoutMs}");
        ExecuteNonQuery("PRAGMA foreign_keys=ON");
        if (readOnly)
        {
            return;
        }

        string? journalMode = ExecuteScalarString("PRAGMA journal_mode=WAL");
        if (!string.Equals(journalMode, "wal", StringComparison.OrdinalIgnoreCase))
        {
            throw new DiveError("无法启用任务记录的 WAL 日志模式。");
        }

        ExecuteNonQuery("PRAGMA synchronous=NORMAL");
        ExecuteNonQuery(
            """
            CREATE TABLE IF NOT EXISTS runs (
                id TEXT PRIMARY KEY,
                goal TEXT NOT NULL,
                model TEXT NOT NULL DEFAULT '',
                app TEXT NOT NULL DEFAULT '',
                started REAL NOT NULL,
                state TEXT NOT NULL,
                result TEXT NOT NULL DEFAULT '',
                note TEXT NOT NULL DEFAULT ''
            )
            """);
        ExecuteNonQuery(
            """
            CREATE TABLE IF NOT EXISTS events (
                seq INTEGER PRIMARY KEY AUTOINCREMENT,
                run_id TEXT NOT NULL REFERENCES runs(id) ON DELETE CASCADE,
                text TEXT NOT NULL,
                detail TEXT NOT NULL,
                icon TEXT NOT NULL,
                ms INTEGER NOT NULL
            )
            """);
        ExecuteNonQuery("CREATE INDEX IF NOT EXISTS ix_events_run_seq ON events(run_id, seq)");
        ExecuteNonQuery(
            """
            CREATE TABLE IF NOT EXISTS tasks (
                id TEXT PRIMARY KEY,
                run_id TEXT NOT NULL DEFAULT '',
                title TEXT NOT NULL,
                state TEXT NOT NULL,
                priority INTEGER NOT NULL DEFAULT 0,
                created REAL NOT NULL
            )
            """);
        ExecuteNonQuery(
            """
            CREATE TABLE IF NOT EXISTS notes (
                id TEXT PRIMARY KEY,
                task_id TEXT NOT NULL DEFAULT '',
                path TEXT NOT NULL DEFAULT '',
                contents TEXT NOT NULL,
                touched REAL NOT NULL
            )
            """);
        ExecuteNonQuery(
            """
            CREATE TABLE IF NOT EXISTS state (
                singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                steering_rev INTEGER NOT NULL DEFAULT 0,
                last_run_id TEXT NOT NULL DEFAULT '',
                updated REAL NOT NULL
            )
            """);
        ExecuteNonQuery(
            """
            CREATE TABLE IF NOT EXISTS rtc_reservation (
                singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                id TEXT NOT NULL,
                pid INTEGER NOT NULL,
                endpoint TEXT NOT NULL,
                model TEXT NOT NULL,
                created REAL NOT NULL
            )
            """);
        ExecuteNonQuery(
            """
            CREATE TABLE IF NOT EXISTS memories (
                id TEXT PRIMARY KEY,
                category TEXT NOT NULL,
                content TEXT NOT NULL,
                hits INTEGER NOT NULL DEFAULT 1,
                updated REAL NOT NULL
            )
            """);
        ExecuteNonQuery(
            "UPDATE runs SET state='stopped', result='上次退出时任务尚未结束，未自动重放。' WHERE state='running'");
    }

    // -------------------------------------------------------------------------
    // Runs & Events CRUD
    // -------------------------------------------------------------------------

    /// <summary>Inserts a new running entry in the <c>runs</c> table with redacted goal text.</summary>
    public void StartRun(string id, string goal, string model, string app)
    {
        EnsureWritable();
        double started = ToUnixSeconds(_clock.UtcNow);
        ExecuteWithLock(
            "INSERT INTO runs(id, goal, model, app, started, state, result, note) VALUES($id, $goal, $model, $app, $started, 'running', '', '')",
            ("$id", RequireId(id, nameof(id))),
            ("$goal", SecretRedactor.Redact(goal)),
            ("$model", SecretRedactor.Redact(model)),
            ("$app", SecretRedactor.Redact(app)),
            ("$started", started));
    }

    /// <summary>Marks a run as completed/stopped/failed/question with a redacted result summary.</summary>
    public void FinishRun(string id, RunState state, string result)
    {
        EnsureWritable();
        ExecuteWithLock(
            "UPDATE runs SET state=$state, result=$result WHERE id=$id",
            ("$state", SerializeRunState(state)),
            ("$result", SecretRedactor.Redact(result)),
            ("$id", RequireId(id, nameof(id))));
    }

    /// <summary>Updates the user note attached to a run (redacted, capped at 5000 chars).</summary>
    public void SetRunNote(string id, string note)
    {
        EnsureWritable();
        string redacted = TextRedaction.TruncateCharacters(SecretRedactor.Redact(note), 5000);
        ExecuteWithLock(
            "UPDATE runs SET note=$note WHERE id=$id",
            ("$note", redacted),
            ("$id", RequireId(id, nameof(id))));
    }

    /// <summary>Lists recent runs ordered newest-first (capped to 1..500).</summary>
    public IReadOnlyList<RunRecord> ListRuns(int limit = 300)
    {
        int capped = Math.Clamp(limit, 1, 500);
        return QueryWithLock(
            "SELECT id, goal, model, app, started, state, result, note FROM runs ORDER BY started DESC LIMIT $limit",
            r => new RunRecord(
                Id: r.GetString(0),
                Goal: r.GetString(1),
                Model: r.GetString(2),
                App: r.GetString(3),
                Time: FromUnixSeconds(r.GetDouble(4)),
                State: ParseRunState(r.GetString(5)),
                Result: r.GetString(6),
                Note: r.GetString(7)),
            ("$limit", capped));
    }

    /// <summary>Deletes a run and cascades to its trace events.</summary>
    public void DeleteRun(string id)
    {
        EnsureWritable();
        ExecuteWithLock("DELETE FROM runs WHERE id=$id", ("$id", RequireId(id, nameof(id))));
    }

    /// <summary>Appends a redacted trace event linked to <paramref name="runId"/>.</summary>
    public void AppendEvent(string runId, TraceEntry entry)
    {
        ArgumentNullException.ThrowIfNull(entry);
        EnsureWritable();
        ExecuteWithLock(
            "INSERT INTO events(run_id, text, detail, icon, ms) VALUES($runId, $text, $detail, $icon, $ms)",
            ("$runId", RequireId(runId, nameof(runId))),
            ("$text", SecretRedactor.Redact(entry.Text)),
            ("$detail", SecretRedactor.Redact(entry.Detail)),
            ("$icon", SecretRedactor.Redact(entry.Symbol)),
            ("$ms", Math.Max(0, entry.ElapsedMs)));
    }

    /// <summary>Returns ordered trace events for <paramref name="runId"/>.</summary>
    public IReadOnlyList<TraceEntry> ListEvents(string runId)
    {
        return QueryWithLock(
            "SELECT text, detail, icon, ms FROM events WHERE run_id=$runId ORDER BY seq ASC",
            r => new TraceEntry(
                Id: Guid.NewGuid(),
                Text: r.GetString(0),
                Detail: r.GetString(1),
                Symbol: r.GetString(2),
                ElapsedMs: r.GetInt32(3)),
            ("$runId", RequireId(runId, nameof(runId))));
    }

    // -------------------------------------------------------------------------
    // Tasks CRUD
    // -------------------------------------------------------------------------

    /// <summary>Inserts or updates a redacted task row in the <c>tasks</c> table.</summary>
    public void UpsertTask(TaskRecord task)
    {
        ArgumentNullException.ThrowIfNull(task);
        EnsureWritable();
        string title = TextRedaction.TruncateCharacters(SecretRedactor.Redact(task.Title), 500);
        ExecuteWithLock(
            """
            INSERT INTO tasks(id, run_id, title, state, priority, created)
            VALUES($id, $runId, $title, $state, $priority, $created)
            ON CONFLICT(id) DO UPDATE SET
                run_id=excluded.run_id,
                title=excluded.title,
                state=excluded.state,
                priority=excluded.priority
            """,
            ("$id", RequireId(task.Id, nameof(task))),
            ("$runId", SecretRedactor.Redact(task.RunId)),
            ("$title", title),
            ("$state", SerializeRunState(task.State)),
            ("$priority", task.Priority),
            ("$created", ToUnixSeconds(task.Created)));
    }

    /// <summary>Lists tasks ordered by priority descending, then creation time descending.</summary>
    public IReadOnlyList<TaskRecord> ListTasks(int limit = 100)
    {
        int capped = Math.Clamp(limit, 1, 500);
        return QueryWithLock(
            "SELECT id, run_id, title, state, priority, created FROM tasks ORDER BY priority DESC, created DESC LIMIT $limit",
            r => new TaskRecord(
                Id: r.GetString(0),
                RunId: r.GetString(1),
                Title: r.GetString(2),
                State: ParseRunState(r.GetString(3)),
                Priority: r.GetInt32(4),
                Created: FromUnixSeconds(r.GetDouble(5))),
            ("$limit", capped));
    }

    /// <summary>Deletes a task row by ID.</summary>
    public void DeleteTask(string id)
    {
        EnsureWritable();
        ExecuteWithLock("DELETE FROM tasks WHERE id=$id", ("$id", RequireId(id, nameof(id))));
    }

    // -------------------------------------------------------------------------
    // Notes CRUD
    // -------------------------------------------------------------------------

    /// <summary>Inserts or updates a redacted note row in the <c>notes</c> table.</summary>
    public void UpsertNote(NoteRecord note)
    {
        ArgumentNullException.ThrowIfNull(note);
        EnsureWritable();
        string path = TextRedaction.TruncateCharacters(SecretRedactor.Redact(note.Path), 240);
        string contents = TextRedaction.TruncateCharacters(SecretRedactor.Redact(note.Contents), 8000);
        ExecuteWithLock(
            """
            INSERT INTO notes(id, task_id, path, contents, touched)
            VALUES($id, $taskId, $path, $contents, $touched)
            ON CONFLICT(id) DO UPDATE SET
                task_id=excluded.task_id,
                path=excluded.path,
                contents=excluded.contents,
                touched=excluded.touched
            """,
            ("$id", RequireId(note.Id, nameof(note))),
            ("$taskId", SecretRedactor.Redact(note.TaskId ?? string.Empty)),
            ("$path", path),
            ("$contents", contents),
            ("$touched", ToUnixSeconds(note.Touched)));
    }

    /// <summary>Lists notes optionally filtered by <paramref name="taskId"/>.</summary>
    public IReadOnlyList<NoteRecord> ListNotes(string? taskId = null, int limit = 300)
    {
        int capped = Math.Clamp(limit, 1, 500);
        if (!string.IsNullOrEmpty(taskId))
        {
            return QueryWithLock(
                "SELECT id, task_id, path, contents, touched FROM notes WHERE task_id=$taskId ORDER BY touched DESC LIMIT $limit",
                ReadNote,
                ("$taskId", taskId),
                ("$limit", capped));
        }

        return QueryWithLock(
            "SELECT id, task_id, path, contents, touched FROM notes ORDER BY touched DESC LIMIT $limit",
            ReadNote,
            ("$limit", capped));

        static NoteRecord ReadNote(SqliteDataReader r)
        {
            string rawTaskId = r.GetString(1);
            return new NoteRecord(
                Id: r.GetString(0),
                TaskId: string.IsNullOrEmpty(rawTaskId) ? null : rawTaskId,
                Path: r.GetString(2),
                Contents: r.GetString(3),
                Touched: FromUnixSeconds(r.GetDouble(4)));
        }
    }

    /// <summary>Deletes a note row by ID.</summary>
    public void DeleteNote(string id)
    {
        EnsureWritable();
        ExecuteWithLock("DELETE FROM notes WHERE id=$id", ("$id", RequireId(id, nameof(id))));
    }

    // -------------------------------------------------------------------------
    // State singleton CRUD
    // -------------------------------------------------------------------------

    /// <summary>Persists steering revision and last run ID into the singleton <c>state</c> table.</summary>
    public void SaveSteeringState(int revision, string lastRunId)
    {
        EnsureWritable();
        ExecuteWithLock(
            """
            INSERT INTO state(singleton, steering_rev, last_run_id, updated)
            VALUES(1, $rev, $runId, $updated)
            ON CONFLICT(singleton) DO UPDATE SET
                steering_rev=excluded.steering_rev,
                last_run_id=excluded.last_run_id,
                updated=excluded.updated
            """,
            ("$rev", revision),
            ("$runId", SecretRedactor.Redact(lastRunId)),
            ("$updated", ToUnixSeconds(_clock.UtcNow)));
    }

    /// <summary>Loads the singleton steering state row, or <c>null</c> if absent.</summary>
    public SteeringStateRecord? LoadSteeringState()
    {
        IReadOnlyList<SteeringStateRecord> rows = QueryWithLock(
            "SELECT steering_rev, last_run_id, updated FROM state WHERE singleton=1",
            r => new SteeringStateRecord(r.GetInt32(0), r.GetString(1), FromUnixSeconds(r.GetDouble(2))));
        return rows.Count > 0 ? rows[0] : null;
    }

    // -------------------------------------------------------------------------
    // RTC Reservation singleton CRUD
    // -------------------------------------------------------------------------

    /// <summary>Saves the active pre-reserved realtime session descriptor.</summary>
    public void SaveRtcReservation(RtcReservationRecord reservation)
    {
        ArgumentNullException.ThrowIfNull(reservation);
        EnsureWritable();
        ExecuteWithLock(
            """
            INSERT INTO rtc_reservation(singleton, id, pid, endpoint, model, created)
            VALUES(1, $id, $pid, $endpoint, $model, $created)
            ON CONFLICT(singleton) DO UPDATE SET
                id=excluded.id,
                pid=excluded.pid,
                endpoint=excluded.endpoint,
                model=excluded.model,
                created=excluded.created
            """,
            ("$id", SecretRedactor.Redact(reservation.Id)),
            ("$pid", reservation.ProcessId),
            ("$endpoint", SecretRedactor.RedactUrl(reservation.Endpoint)),
            ("$model", SecretRedactor.Redact(reservation.Model)),
            ("$created", ToUnixSeconds(reservation.Created)));
    }

    /// <summary>Loads the active realtime reservation record, or <c>null</c> if none exists.</summary>
    public RtcReservationRecord? LoadRtcReservation()
    {
        IReadOnlyList<RtcReservationRecord> rows = QueryWithLock(
            "SELECT id, pid, endpoint, model, created FROM rtc_reservation WHERE singleton=1",
            r => new RtcReservationRecord(
                Id: r.GetString(0),
                ProcessId: r.GetInt32(1),
                Endpoint: r.GetString(2),
                Model: r.GetString(3),
                Created: FromUnixSeconds(r.GetDouble(4))));
        return rows.Count > 0 ? rows[0] : null;
    }

    /// <summary>Clears any saved realtime reservation.</summary>
    public void ClearRtcReservation()
    {
        EnsureWritable();
        ExecuteWithLock("DELETE FROM rtc_reservation WHERE singleton=1");
    }

    // -------------------------------------------------------------------------
    // Memories CRUD
    // -------------------------------------------------------------------------

    /// <summary>Inserts or updates a redacted memory row in <c>memories</c>.</summary>
    public void UpsertMemory(StoredMemoryRecord memory)
    {
        ArgumentNullException.ThrowIfNull(memory);
        EnsureWritable();
        string redacted = TextRedaction.TruncateCharacters(SecretRedactor.Redact(memory.Content), 240);
        if (string.IsNullOrWhiteSpace(redacted))
        {
            return;
        }

        ExecuteWithLock(
            """
            INSERT INTO memories(id, category, content, hits, updated)
            VALUES($id, $category, $content, $hits, $updated)
            ON CONFLICT(id) DO UPDATE SET
                category=excluded.category,
                content=excluded.content,
                hits=excluded.hits,
                updated=excluded.updated
            """,
            ("$id", RequireId(memory.Id, nameof(memory))),
            ("$category", SecretRedactor.Redact(memory.Category)),
            ("$content", redacted),
            ("$hits", Math.Max(1, memory.Hits)),
            ("$updated", ToUnixSeconds(memory.UpdatedAt)));
    }

    /// <summary>Lists recent stored preference memories.</summary>
    public IReadOnlyList<StoredMemoryRecord> ListMemories(int limit = 64)
    {
        int capped = Math.Clamp(limit, 1, 100);
        return QueryWithLock(
            "SELECT id, category, content, hits, updated FROM memories ORDER BY updated DESC LIMIT $limit",
            r => new StoredMemoryRecord(
                Id: r.GetString(0),
                Category: r.GetString(1),
                Content: r.GetString(2),
                Hits: Math.Max(1, r.GetInt32(3)),
                UpdatedAt: FromUnixSeconds(r.GetDouble(4))),
            ("$limit", capped));
    }

    /// <summary>Deletes a single memory row.</summary>
    public void DeleteMemory(string id)
    {
        EnsureWritable();
        ExecuteWithLock("DELETE FROM memories WHERE id=$id", ("$id", RequireId(id, nameof(id))));
    }

    /// <summary>Clears all stored memory rows.</summary>
    public void ClearMemories()
    {
        EnsureWritable();
        ExecuteWithLock("DELETE FROM memories");
    }

    /// <summary>Flushes WAL pages via passive checkpoint when writable.</summary>
    public void Flush()
    {
        lock (_gate)
        {
            if (_disposed || IsReadOnly)
            {
                return;
            }
            ExecuteNonQuery("PRAGMA wal_checkpoint(PASSIVE)");
        }
    }

    /// <inheritdoc />
    public void Dispose()
    {
        lock (_gate)
        {
            if (_disposed)
            {
                return;
            }
            _disposed = true;
            _connection.Dispose();
        }
    }

    // -------------------------------------------------------------------------
    // Internal helpers
    // -------------------------------------------------------------------------

    private void EnsureWritable()
    {
        if (IsReadOnly)
        {
            throw new DiveError("本机历史记录为只读，无法写入。");
        }
    }

    private void EnsureNotDisposed()
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
    }

    private void ExecuteWithLock(string sql, params (string Name, object Value)[] parameters)
    {
        lock (_gate)
        {
            EnsureNotDisposed();
            try
            {
                using SqliteCommand cmd = _connection.CreateCommand();
                cmd.CommandText = sql;
                foreach (var (name, value) in parameters)
                {
                    cmd.Parameters.AddWithValue(name, value);
                }
                cmd.ExecuteNonQuery();
            }
            catch (SqliteException ex)
            {
                throw WrapSqliteError(ex, "无法写入本机历史记录。");
            }
        }
    }

    private List<T> QueryWithLock<T>(
        string sql,
        Func<SqliteDataReader, T> map,
        params (string Name, object Value)[] parameters)
    {
        lock (_gate)
        {
            EnsureNotDisposed();
            try
            {
                using SqliteCommand cmd = _connection.CreateCommand();
                cmd.CommandText = sql;
                foreach (var (name, value) in parameters)
                {
                    cmd.Parameters.AddWithValue(name, value);
                }
                using SqliteDataReader reader = cmd.ExecuteReader();
                var results = new List<T>();
                while (reader.Read())
                {
                    results.Add(map(reader));
                }
                return results;
            }
            catch (SqliteException ex)
            {
                throw WrapSqliteError(ex, "无法读取本机任务记录。");
            }
        }
    }

    private void ExecuteNonQuery(string sql)
    {
        using SqliteCommand cmd = _connection.CreateCommand();
        cmd.CommandText = sql;
        cmd.ExecuteNonQuery();
    }

    private string? ExecuteScalarString(string sql)
    {
        using SqliteCommand cmd = _connection.CreateCommand();
        cmd.CommandText = sql;
        object? value = cmd.ExecuteScalar();
        return value is null or DBNull ? null : Convert.ToString(value, CultureInfo.InvariantCulture);
    }

    private static string RequireId(string? id, string paramName)
    {
        string trimmed = TextRedaction.Trimmed(id);
        if (trimmed.Length == 0)
        {
            throw new ArgumentException("Identifier must not be empty.", paramName);
        }
        return SecretRedactor.Redact(trimmed);
    }

    private static string SerializeRunState(RunState state) => state switch
    {
        RunState.Running => "running",
        RunState.Completed => "completed",
        RunState.Stopped => "stopped",
        RunState.Failed => "failed",
        RunState.Question => "question",
        _ => "stopped",
    };

    private static RunState ParseRunState(string raw) => raw switch
    {
        "running" => RunState.Running,
        "completed" => RunState.Completed,
        "stopped" => RunState.Stopped,
        "failed" => RunState.Failed,
        "question" => RunState.Question,
        _ => RunState.Stopped,
    };

    private static double ToUnixSeconds(DateTimeOffset dt) =>
        dt == default ? 0.0 : dt.ToUnixTimeMilliseconds() / 1000.0;

    private static DateTimeOffset FromUnixSeconds(double seconds)
    {
        if (!double.IsFinite(seconds) || seconds <= 0.0)
        {
            return DateTimeOffset.UnixEpoch;
        }
        double ms = seconds * 1000.0;
        if (ms > DateTimeOffset.MaxValue.ToUnixTimeMilliseconds())
        {
            return DateTimeOffset.MaxValue;
        }
        return DateTimeOffset.FromUnixTimeMilliseconds((long)ms);
    }

    private static DiveError WrapSqliteError(SqliteException ex, string fallback) => ex.SqliteErrorCode switch
    {
        5 or 6 => new DiveError("本机任务数据库正忙，请稍后重试。", ex),
        8 => new DiveError("本机历史记录为只读，无法写入。", ex),
        _ => new DiveError(fallback, ex),
    };

}

/// <summary>
/// Thin adapter implementing <see cref="ILongTermMemoryPersistence"/> and
/// <see cref="IDualBrainPersistence"/> over <see cref="RunStore"/>.
/// </summary>
public sealed class RunStoreMemoryAdapter(RunStore store) : ILongTermMemoryPersistence, IDualBrainPersistence
{
    private readonly RunStore _store = store ?? throw new ArgumentNullException(nameof(store));

    /// <inheritdoc />
    public IReadOnlyList<MemoryRecord> ListMemories(int limit)
    {
        IReadOnlyList<StoredMemoryRecord> rows = _store.ListMemories(limit);
        var result = new List<MemoryRecord>(rows.Count);
        foreach (StoredMemoryRecord row in rows)
        {
            LongTermMemoryCategory category = LongTermMemoryCategoryExtensions.TryFromWireName(row.Category, out LongTermMemoryCategory parsed)
                ? parsed
                : LongTermMemoryCategory.WorkflowStyle;
            result.Add(new MemoryRecord(row.Id, category, row.Content, row.Hits, row.UpdatedAt));
        }
        return result;
    }

    /// <inheritdoc />
    public void UpsertMemory(MemoryRecord record)
    {
        ArgumentNullException.ThrowIfNull(record);
        _store.UpsertMemory(new StoredMemoryRecord(
            record.Id,
            record.Category.ToWireName(),
            record.Content,
            record.Hits,
            record.Updated));
    }

    /// <inheritdoc />
    public void DeleteMemory(string id) => _store.DeleteMemory(id);

    /// <inheritdoc />
    public void ClearMemories() => _store.ClearMemories();

    /// <inheritdoc />
    public void UpsertTask(TaskRecord task) => _store.UpsertTask(task);

    /// <inheritdoc />
    public void UpsertNote(NoteRecord note) => _store.UpsertNote(note);
}

internal static partial class StandalonePathSecurity
{
    private const uint FileAttributeReparsePoint = 0x00000400;

    public static void EnsureSafeDirectory(string directoryPath, bool createIfMissing)
    {
        string fullPath = Path.GetFullPath(directoryPath);
        EnsureNoReparseAncestors(fullPath, "存储路径");
        if (createIfMissing && !Directory.Exists(fullPath))
        {
            Directory.CreateDirectory(fullPath);
        }
        if (Directory.Exists(fullPath))
        {
            FileAttributes attrs = File.GetAttributes(fullPath);
            if ((attrs & FileAttributes.ReparsePoint) != 0)
            {
                throw new DiveError("存储目录不得为符号链接或重解析点。");
            }
            if (createIfMissing)
            {
                ApplyOwnerOnlyAcl(fullPath, isDirectory: true);
            }
        }
    }

    public static void EnsureSafeExistingFile(string filePath, string label)
    {
        string fullPath = Path.GetFullPath(filePath);
        EnsureNoReparseAncestors(Path.GetDirectoryName(fullPath), label);
        if (!File.Exists(fullPath))
        {
            return;
        }
        FileAttributes attrs = File.GetAttributes(fullPath);
        if ((attrs & FileAttributes.ReparsePoint) != 0)
        {
            throw new DiveError($"{label}不得为符号链接或重解析点。");
        }
        if (OperatingSystem.IsWindows())
        {
            VerifyWindowsFileHandle(fullPath, label);
        }
    }

    public static void EnsureNoReparseAncestors(string? path, string label)
    {
        if (string.IsNullOrWhiteSpace(path))
        {
            return;
        }
        string? current = Path.GetFullPath(path);
        while (!string.IsNullOrEmpty(current))
        {
            if (Directory.Exists(current) || File.Exists(current))
            {
                FileAttributes attrs = File.GetAttributes(current);
                if ((attrs & FileAttributes.ReparsePoint) != 0)
                {
                    throw new DiveError($"{label}或其父目录不得为符号链接或重解析点。");
                }
            }
            string? parent = Path.GetDirectoryName(current);
            if (string.Equals(parent, current, StringComparison.Ordinal))
            {
                break;
            }
            current = parent;
        }
    }

    public static void ApplyOwnerOnlyAcl(string path, bool isDirectory)
    {
        try
        {
            if (OperatingSystem.IsWindows())
            {
                using WindowsIdentity identity = WindowsIdentity.GetCurrent();
                SecurityIdentifier? sid = identity.User;
                if (sid is null)
                {
                    return;
                }
                if (isDirectory)
                {
                    var dirInfo = new DirectoryInfo(path);
                    var sec = new DirectorySecurity();
                    sec.SetAccessRuleProtection(isProtected: true, preserveInheritance: false);
                    sec.SetOwner(sid);
                    sec.AddAccessRule(new FileSystemAccessRule(
                        sid,
                        FileSystemRights.FullControl,
                        InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit,
                        PropagationFlags.None,
                        AccessControlType.Allow));
                    FileSystemAclExtensions.SetAccessControl(dirInfo, sec);
                }
                else
                {
                    var fileInfo = new FileInfo(path);
                    var sec = new FileSecurity();
                    sec.SetAccessRuleProtection(isProtected: true, preserveInheritance: false);
                    sec.SetOwner(sid);
                    sec.AddAccessRule(new FileSystemAccessRule(
                        sid,
                        FileSystemRights.FullControl,
                        AccessControlType.Allow));
                    FileSystemAclExtensions.SetAccessControl(fileInfo, sec);
                }
            }
            else
            {
                UnixFileMode mode = isDirectory
                    ? UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute
                    : UnixFileMode.UserRead | UnixFileMode.UserWrite;
                File.SetUnixFileMode(path, mode);
            }
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or PlatformNotSupportedException)
        {
            // Best-effort hardening when standalone mode lacks ACL privileges.
        }
    }

    private static void VerifyWindowsFileHandle(string fullPath, string label)
    {
        using SafeFileHandle handle = File.OpenHandle(
            fullPath,
            FileMode.Open,
            FileAccess.Read,
            FileShare.ReadWrite | FileShare.Delete,
            FileOptions.OpenForBackupIntent);
        if (!GetFileInformationByHandle(handle, out ByHandleFileInformation info))
        {
            return;
        }
        if ((info.FileAttributes & FileAttributeReparsePoint) != 0)
        {
            throw new DiveError($"{label}不得为符号链接或重解析点。");
        }
        if (info.NumberOfLinks > 1)
        {
            throw new DiveError($"{label}不得存在多个硬链接。");
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct FileTime
    {
        public uint LowDateTime;
        public uint HighDateTime;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct ByHandleFileInformation
    {
        public uint FileAttributes;
        public FileTime CreationTime;
        public FileTime LastAccessTime;
        public FileTime LastWriteTime;
        public uint VolumeSerialNumber;
        public uint FileSizeHigh;
        public uint FileSizeLow;
        public uint NumberOfLinks;
        public uint FileIndexHigh;
        public uint FileIndexLow;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetFileInformationByHandle(
        SafeFileHandle hFile,
        out ByHandleFileInformation lpFileInformation);
}
