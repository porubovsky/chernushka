import Foundation
import SwiftUI

struct TeamItem: Identifiable {
    let id: String
    let group: String
    let name: String
    let model: String
    var title: String { group+" · "+name }
}

struct TeamChooser: View {
    let items: [TeamItem]
    let leader: String?
    @Binding var helpers: [String]
    let choose: (String)->Void
    @State private var search=""
    @State private var pickingLeader=true
    @State private var expanded=Set<String>()
    private var groups:[String:[TeamItem]] {
        let term=search.trimmingCharacters(in:.whitespacesAndNewlines)
        let visible=items.filter { term.isEmpty || $0.title.localizedCaseInsensitiveContains(term) || $0.model.localizedCaseInsensitiveContains(term) }
        return Dictionary(grouping:visible,by: \.group)
    }
    private func row(_ item:TeamItem)->some View {
        let selected=pickingLeader ? leader==item.id : helpers.contains(item.id)
        return Button {
            if pickingLeader {
                choose(item.id)
                pickingLeader=false
            } else if selected {
                helpers.removeAll{$0==item.id}
            } else {helpers.append(item.id)}
        } label:{
            HStack {
                Image(systemName:selected ? "checkmark.circle.fill":"circle")
                    .foregroundStyle(selected ? Color.accentColor:Color.secondary)
                Text(item.name).lineLimit(1).truncationMode(.middle)
                Spacer()
                if !pickingLeader && leader==item.id {Image(systemName:"crown")}
            }.contentShape(Rectangle()).padding(.vertical,3)
        }.buttonStyle(.plain).disabled(!pickingLeader && leader==item.id).help(item.model)
    }
    var body:some View {
        let sections=groups
        VStack(alignment:.leading,spacing:10) {
            Picker("",selection:$pickingLeader) {
                Text(tr("Оркестратор","Orchestrator")).tag(true)
                Text(tr("Субагенты","Subagents")+" · "+String(helpers.count)).tag(false)
            }.labelsHidden().pickerStyle(.segmented)
            Text(items.first{$0.id==leader}?.title ?? tr("Выберите главную модель","Choose a lead model"))
                .font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
            if !helpers.isEmpty {
                ScrollView(.horizontal,showsIndicators:false) {
                    HStack {
                        ForEach(helpers,id:\.self) { key in
                            Button {helpers.removeAll{$0==key}} label:{
                                Label(items.first{$0.id==key}?.title ?? tr("Недоступен","Unavailable"),systemImage:"xmark.circle")
                            }.font(.caption)
                        }
                    }
                }
            }
            TextField(tr("Найти движок или модель","Find an engine or model"),text:$search)
            ScrollView {
                LazyVStack(alignment:.leading,spacing:8) {
                    ForEach(sections.keys.sorted(),id:\.self) { group in
                        let open=expanded.contains(group) || !search.isEmpty
                        Button {
                            if !expanded.insert(group).inserted {expanded.remove(group)}
                        } label:{
                            HStack {
                                Image(systemName:open ? "chevron.down":"chevron.right").frame(width:12)
                                Text(group).fontWeight(.medium)
                                Spacer()
                                Text(String(sections[group]?.count ?? 0)).foregroundStyle(.secondary)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain).padding(.vertical,3)
                        if open { ForEach(sections[group] ?? []) { item in row(item).padding(.leading,18) } }
                    }
                    if sections.isEmpty { Text(tr("Нет доступных моделей","No available models")).foregroundStyle(.secondary) }
                }
            }
            Divider()
            Text(tr("Оркестратор решает, кому передать подзадачи. Выбранные сервисы могут получить текст задания. API оплачивается отдельно.","The lead decides which helpers to use. Selected services may receive task text. API usage is billed separately."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }.padding(16).frame(width:400,height:430)
        .onChange(of:pickingLeader) { _ in search="" }
    }
}

enum TeamPlan {
    struct Job: Decodable, Equatable { let slot:Int; let task:String }
    struct Plan: Decodable { let tasks:[Job] }
    static func parse(_ raw:String,count:Int)->[Job] {
        var s=raw.trimmingCharacters(in:.whitespacesAndNewlines)
        if s.hasPrefix("```"),s.hasSuffix("```") {s=s.components(separatedBy:"\n").dropFirst().dropLast().joined(separator:"\n")}
        guard let plan=try? JSONDecoder().decode(Plan.self,from:Data(s.utf8)) else{return []}
        var seen=Set<Int>()
        return plan.tasks.filter {
            $0.slot>0 && $0.slot<=count && !$0.task.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty &&
            $0.task.utf8.count<=4096 && !$0.task.contains("Bearer ") && !$0.task.contains("sk-") &&
            seen.insert($0.slot).inserted
        }
    }
    static func prompt(_ task:String,workers:[String],plan:Bool)->String {
        let list=workers.enumerated().map{"\($0.offset+1) \($0.element)"}.joined(separator:"\n")
        return """
        You coordinate a team. Only allocate tasks now. Return exactly {"tasks":[{"slot":1,"task":"short self-contained assignment"}]} or {"tasks":[]} for solo. Prefer solo for small or coupled tasks. Choose the fewest useful independent workers. No secrets, private data or history in assignments. Only slots marked read-only may inspect project files. Workers can only return text. \(plan ? "Analysis only." : "They can propose source code.")
        Available slots:
        \(list)
        Current request:
        \(String(task.prefix(12000)))
        """
    }
}

struct TeamEndpoint {
    let title:String
    let engine:Engine
    let model:String
    let account:Bool
    let executable:String
    let base:String
    let connection:Connection?
    let key:String

    var readsProject: Bool { engine == .compatible && connection?.projectFiles == true }

    @MainActor func submit(_ text:String,to child:Runner,folder:String,timeout:Int?,projectFolder:String = "") {
        if engine == .compatible || (engine == .deepseek && executable.isEmpty) {
            child.chat(base:base,key:key,model:model,prompt:text,original:text,folder:folder,timeout:timeout,
                       directDeepSeek:engine == .deepseek,connection:connection,
                       tools:readsProject && !projectFolder.isEmpty ? DeepSeekTools(folder:projectFolder,writable:false){_,_ in false} : nil)
        } else {
            child.start(engine:engine,path:executable,folder:folder,key:key,model:model,effort:"",
                        mode:"plan",timeout:timeout,prompt:text,account:account,isolated:true)
        }
    }
}
