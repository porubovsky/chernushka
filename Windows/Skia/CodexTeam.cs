using System.Text.RegularExpressions;
using static L10n;

sealed record CodexTeam(string Astra,string Luna,string Sol)
{
    internal static readonly string[] Options=["-c","agents.enabled=true","-c","agents.max_concurrent_threads_per_session=2","-c","agents.max_depth=1"];
    internal static CodexTeam? From(IEnumerable<string> catalog)
    {
        var ids = catalog.Where(id=>Regex.IsMatch(id,@"\Agpt-[0-9]+(?:\.[0-9]+)?-(?:astra|luna|sol)\z")).ToArray();
        string? Latest(string role) => ids.Where(id=>id.EndsWith("-"+role,StringComparison.Ordinal))
            .OrderByDescending(id=>Version.TryParse(id.Split('-')[1]+(id.Contains('.')?"":".0"),out var version)?version:null)
            .FirstOrDefault();
        return Latest("astra") is string a && Latest("luna") is string l && Latest("sol") is string s ? new(a,l,s) : null;
    }

    internal string Request(string text,bool plan)
    {
        var policy=plan ? "Plan: inspect only, no edits or side effects." :
            "Build: only you may apply edits after review. Respect project permissions and approvals.";
        return $"""
            For this request only, coordinate the task as Astra. {policy}
            For trivial questions answer directly. Otherwise use native Codex subagents for independent subtasks.
            Explicitly choose {Luna} for focused discovery or edge cases and {Sol} for independent technical analysis or test design. Run both in parallel when useful. Give each a narrow, read-only assignment. No nested delegation, writes, external actions or secrets for either helper.
            Wait for all started helpers. Verify their conclusions against evidence yourself, resolve disagreements and check the final result. If tools or requested models are unavailable, continue solo and disclose this. Never claim unconfirmed delegation. Briefly summarize actual contributions and your checks in the user's language.

            {text}
            """;
    }

    internal static string? Progress(string tool,bool completed,string status)
    {
        if(completed && status=="failed")return T("Ошибка вызова субагента","Subagent call failed");
        return tool switch {
            "spawn_agent" when !completed => T("Астра запускает помощника…","Astra is starting a helper…"),
            "spawn_agent" when status=="completed" => T("Помощник запущен","Helper started"),
            "wait" or "wait_agent" => completed ? T("Ожидание завершено","Wait finished") : T("Ожидаю помощников…","Waiting for helpers…"),
            "send_input" or "send_message" when !completed => T("Уточняю задание…","Clarifying assignment…"),
            _ => null
        };
    }
}
