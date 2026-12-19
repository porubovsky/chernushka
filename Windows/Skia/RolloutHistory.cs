using System.Text.Json;

static class RolloutHistory
{
    internal static LocalTurn[] Read(string folder,string id,CancellationToken cancel,string? root=null)
    {
        if(!Guid.TryParseExact(id,"D",out _))return [];
        root??=Path.Combine(Environment.GetEnvironmentVariable("CODEX_HOME")??
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),".codex"),"sessions");
        if(!Directory.Exists(root))return [];
        var opts=new EnumerationOptions { RecurseSubdirectories=true,AttributesToSkip=FileAttributes.ReparsePoint,IgnoreInaccessible=true };
        foreach(var file in Directory.EnumerateFiles(root,"rollout-*-"+id+".jsonl",opts)) {
            var turns=new Queue<LocalTurn>();
            string question="",answer="",phase="",summary="";
            bool valid=false;
            void Flush() {
                if(question.Length+answer.Length>0) {
                    turns.Enqueue(new LocalTurn(folder,"Codex","",id,question,answer,summary));
                    if(turns.Count>150)turns.Dequeue();
                }
                question=answer=phase=summary="";
            }
            static string Field(JsonElement x,string name)=> x.ValueKind==JsonValueKind.Object && x.TryGetProperty(name,out var v) && v.ValueKind==JsonValueKind.String?v.GetString()??"":"";
            using var stream=new FileStream(file,FileMode.Open,FileAccess.Read,FileShare.ReadWrite|FileShare.Delete);
            using var reader=new StreamReader(stream);
            while(reader.ReadLine() is string line) {
                cancel.ThrowIfCancellationRequested();
                if(line.Length>4*1024*1024 || (!line.Contains("item_completed") && !line.Contains("session_meta")))continue;
                try {
                    using var doc=JsonDocument.Parse(line);
                    var row=doc.RootElement;
                    if(row.ValueKind!=JsonValueKind.Object || !row.TryGetProperty("payload",out var p))continue;
                    if(Field(row,"type")=="session_meta") {
                        valid=Field(p,"id")==id && string.Equals(Path.TrimEndingDirectorySeparator(Field(p,"cwd")),Path.TrimEndingDirectorySeparator(folder),StringComparison.OrdinalIgnoreCase);
                        continue;
                    }
                    if(!valid || Field(row,"type")!="event_msg" || Field(p,"type")!="item_completed" || !p.TryGetProperty("item",out var item))continue;
                    var kind=Field(item,"type");
                    if(kind=="Reasoning" && item.TryGetProperty("summary",out var parts) && parts.ValueKind==JsonValueKind.Array) {
                        summary+=string.Join("\n",parts.EnumerateArray().Where(b=>b.ValueKind==JsonValueKind.String).Select(b=>b.GetString()));
                        if(summary.Length>65536)summary=summary[..65536];
                    }
                    if(kind is not ("UserMessage" or "AgentMessage") || !item.TryGetProperty("content",out var content) || content.ValueKind!=JsonValueKind.Array)continue;
                    var text=string.Join("\n",content.EnumerateArray().Where(b=>Field(b,"type") is "Text" or "text").Select(b=>Field(b,"text")));
                    if(kind=="UserMessage") {
                        foreach(var value in CodexSessions.VisiblePrompts(text)){Flush();question=value;}
                        if(text.Length==0 && content.EnumerateArray().Any(b=>Field(b,"type") is "image" or "local_image")){Flush();question=L10n.T("Изображение","Image");}
                    } else if(text.Length>0) {
                        string next=Field(item,"phase");
                        if(phase=="final_answer" && phase!=next)Flush();
                        if(next=="final_answer" && phase!=next)answer="";
                        answer+=(answer.Length==0?"":"\n\n")+text;phase=next;
                    }
                } catch(JsonException){}
            }
            Flush();
            if(valid && turns.Count>0)return turns.ToArray();
        }
        return [];
    }
}
