using System.Runtime.InteropServices;
using System.Text.Json;

static class AntigravityHistory
{
    private static string IndexPath => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
        ".gemini", "antigravity-cli", "conversation_summaries.db");

    internal static IReadOnlyList<SavedSession> Sessions()
    {
        const string query = """
            SELECT conversation_id, substr(coalesce(nullif(trim(title), ''), trim(preview)),1,160), workspace_uris
            FROM conversation_summaries WHERE trim(title) != '' OR trim(preview) != ''
            ORDER BY last_modified_time DESC LIMIT 200
            """;
        var sessions = new List<SavedSession>();
        foreach (var row in Read(query, 3))
        {
            if (!Guid.TryParse(row[0], out _)) continue;
            try
            {
                foreach (string value in JsonSerializer.Deserialize<string[]>(row[2]) ?? [])
                    if (Uri.TryCreate(value, UriKind.Absolute, out var uri) && uri.IsFile && Directory.Exists(uri.LocalPath))
                        sessions.Add(new SavedSession(row[0], Engine.All.First(item => item.Gemini).Name, uri.LocalPath, row[1]));
            }
            catch (JsonException) { }
        }
        return sessions;
    }

    internal static LocalTurn[] Transcript(string folder, string id)
    {
        if (!Guid.TryParse(id, out var parsed)) return [];
        return Read($"""
            SELECT substr(user_body,1,2000), substr(agent_body,1,5000)
            FROM conversations_fts WHERE conversation_id = '{parsed:D}'
            ORDER BY CAST(chunk_index AS INTEGER) DESC LIMIT 5
            """, 2).AsEnumerable().Reverse()
            .Select(row => new LocalTurn(folder, Engine.All.First(item => item.Gemini).Name, "", id, row[0], row[1], "")).ToArray();
    }

    private static List<string[]> Read(string query, int columns)
    {
        var rows = new List<string[]>();
        if (!OperatingSystem.IsWindows() || !File.Exists(IndexPath)) return rows;
        IntPtr db = IntPtr.Zero;
        IntPtr statement = IntPtr.Zero;
        try
        {
            if (sqlite3_open_v2(IndexPath, out db, 1, IntPtr.Zero) != 0 ||
                sqlite3_prepare_v2(db, query, -1, out statement, IntPtr.Zero) != 0)
                return rows;
            while (sqlite3_step(statement) == 100)
            {
                var values = new string[columns];
                for (int i = 0; i < columns; i++)
                    values[i] = Marshal.PtrToStringUTF8(sqlite3_column_text(statement, i)) ?? "";
                rows.Add(values);
            }
            return rows;
        }
        finally
        {
            if (statement != IntPtr.Zero) sqlite3_finalize(statement);
            if (db != IntPtr.Zero) sqlite3_close(db);
        }
    }

    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    private static extern int sqlite3_open_v2([MarshalAs(UnmanagedType.LPUTF8Str)] string path, out IntPtr db, int flags, IntPtr vfs);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    private static extern int sqlite3_prepare_v2(IntPtr db, [MarshalAs(UnmanagedType.LPUTF8Str)] string sql,
        int length, out IntPtr statement, IntPtr tail);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    private static extern int sqlite3_step(IntPtr statement);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    private static extern IntPtr sqlite3_column_text(IntPtr statement, int index);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    private static extern int sqlite3_finalize(IntPtr statement);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    private static extern int sqlite3_close(IntPtr db);
}
