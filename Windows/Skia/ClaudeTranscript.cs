using System.Text.Json;

static class ClaudeTranscript
{
    internal static LocalTurn[] Read(string folder, string id, string? home=null)
    {
        if (!Guid.TryParseExact(id,"D",out _)) return [];
        home ??= Environment.GetEnvironmentVariable("CLAUDE_CONFIG_DIR") ??
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),".claude");
        string projects=Path.Combine(home,"projects");
        if (!Directory.Exists(projects)) return [];
        foreach (var dir in new DirectoryInfo(projects).EnumerateDirectories())
        {
            if(dir.Attributes.HasFlag(FileAttributes.ReparsePoint)) continue;
            var file=new FileInfo(Path.Combine(dir.FullName,id+".jsonl"));
            if(!file.Exists || file.Length>32*1024*1024 || file.Attributes.HasFlag(FileAttributes.ReparsePoint)) continue;
            var turns=new List<LocalTurn>();
            string prompt="",answer="";
            void Flush() {
                if(prompt.Length!=0) turns.Add(new LocalTurn(folder,"Claude Code","",id,prompt,answer,""));
                prompt=answer="";
            }
            foreach(var line in File.ReadLines(file.FullName)) {
                try {
                    using var doc=JsonDocument.Parse(line);
                    var row=doc.RootElement;
                    static string Field(JsonElement element,string name) =>
                        element.ValueKind==JsonValueKind.Object && element.TryGetProperty(name,out var v)
                        && v.ValueKind==JsonValueKind.String ? v.GetString()??"" : "";
                    if(Field(row,"sessionId")!=id || !string.Equals(Field(row,"cwd"),folder,StringComparison.OrdinalIgnoreCase) ||
                        row.TryGetProperty("isSidechain",out var side) && side.ValueKind==JsonValueKind.True ||
                        !row.TryGetProperty("message",out var message) || message.ValueKind!=JsonValueKind.Object ||
                        !message.TryGetProperty("content",out var content)) continue;
                    var text=content.ValueKind==JsonValueKind.Array ? string.Join("\n",content.EnumerateArray()
                        .Where(x=>Field(x,"type")=="text").Select(x=>Field(x,"text"))) : Field(message,"content");
                    if(text.Length==0)continue;
                    if(Field(message,"role")=="user") { Flush();prompt=text; }
                    else if(Field(message,"role")=="assistant")answer+=(answer==""?"":"\n")+text;
                } catch(JsonException) {}
            }
            Flush();
            if(turns.Count>0)return turns.TakeLast(150).ToArray();
        }
        return [];
    }
}
