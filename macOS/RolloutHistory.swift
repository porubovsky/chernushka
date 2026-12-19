import Foundation

enum RolloutHistory {
    // Limit memory even on rollouts containing base64 images and long tool results.
    static func read(id:String,workspace:String,root:URL?=nil) -> CodexConnection.Conversation? {
        guard UUID(uuidString:id) != nil else {return nil}
        let fm=FileManager.default
        let home=ProcessInfo.processInfo.environment["CODEX_HOME"].map{URL(fileURLWithPath:$0)} ?? fm.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        let sessions=root ?? home.appendingPathComponent("sessions")
        guard let files=fm.enumerator(at:sessions,includingPropertiesForKeys:[.isRegularFileKey,.isSymbolicLinkKey],options:[.skipsHiddenFiles]) else {return nil}
        for case let file as URL in files {
            if Task.isCancelled {return nil}
            guard file.lastPathComponent.hasSuffix("-"+id+".jsonl"),
                  let info=try? file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey]),
                  info.isRegularFile==true,info.isSymbolicLink != true,
                  let handle=try? FileHandle(forReadingFrom:file) else {continue}
            defer {try? handle.close()}
            var verified=false, line=Data(), drop=false, turns=[CodexConnection.Conversation.Turn]()
            var question="", answer="", summary="", lastPhase=""
            func flush() {
                if !question.isEmpty || !answer.isEmpty {
                    turns.append(.init(prompt:question,response:answer,thinking:summary))
                    if turns.count>150 {turns.removeFirst()}
                }
                question="";answer="";summary="";lastPhase=""
            }
            func consume() {
                guard line.count>0,let row=try? JSONSerialization.jsonObject(with:line) as? [String:Any],
                      let p=row["payload"] as? [String:Any] else {return}
                if row["type"] as? String=="session_meta" {
                    verified = (p["id"] as? String)==id && (p["cwd"] as? String).map(SavedSession.workspace)==workspace
                    return
                }
                guard verified,row["type"] as? String=="event_msg",p["type"] as? String=="item_completed",
                      let item=p["item"] as? [String:Any],let kind=item["type"] as? String else {return}
                if kind=="Reasoning" {
                    if let parts=item["summary"] as? [String] { summary=String((summary+parts.joined(separator:"\n")).prefix(65536)) }
                    return
                }
                guard kind=="UserMessage" || kind=="AgentMessage" else {return}
                let content=item["content"] as? [[String:Any]] ?? []
                let text=content.filter{($0["type"] as? String)?.lowercased()=="text"}.compactMap{$0["text"] as? String}.joined(separator:"\n")
                if kind=="UserMessage" {
                    var prompts=CodexConnection.visiblePrompts(text)
                    if prompts.isEmpty && content.contains(where:{["image","local_image"].contains($0["type"] as? String ?? "")}) {prompts=[tr("Изображение","Image")]}
                    for value in prompts {flush();question=value}
                } else if !text.isEmpty {
                    let phase=item["phase"] as? String ?? ""
                    if lastPhase=="final_answer" && phase != lastPhase {flush()}
                    if phase=="final_answer" && lastPhase != phase {answer=""}
                    answer += (answer.isEmpty ? "" : "\n\n")+text
                    lastPhase=phase
                }
            }
            do {
                while let data=try handle.read(upToCount:65536), !data.isEmpty {
                    if Task.isCancelled {return nil}
                    var start=data.startIndex
                    while start<data.endIndex {
                        let end=data[start...].firstIndex(of:10) ?? data.endIndex
                        if !drop && line.count+end-start<=4*1024*1024 {line.append(data[start..<end])} else {drop=true}
                        if end<data.endIndex {
                            if !drop {consume()}
                            line.removeAll(keepingCapacity:true);drop=false
                        }
                        start=end+1
                    }
                }
                if !drop { consume() }
                flush()
                if verified,let last=turns.last {return .init(response:last.response,thinking:last.thinking,turns:turns)}
            } catch {continue}
        }
        return nil
    }
}
