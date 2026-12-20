import Foundation
import SwiftUI

struct Provider: Codable, Identifiable {
    let id, name, `protocol`, baseURL: String
    static let presets: [Provider] = {
        let url = Bundle.main.url(forResource:"providers",withExtension:"json") ?? URL(fileURLWithPath:"Shared/providers.json")
        return (try? JSONDecoder().decode([Provider].self,from:Data(contentsOf:url))) ?? []
    }()
}
struct Route: Hashable {
    let connectionID, modelID: String
}
struct Connection: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var provider = "openai", title = "OpenAI", `protocol` = "openai", baseURL = "https://api.openai.com/v1"
    var auth = "key", models: [String] = [], modelSource = "manual", capabilities: [String] = []
    var projectFiles: Bool { capabilities.contains("tools") || capabilities.contains("files") }
    var rates: TokenRates?
    struct TokenRates: Codable, Equatable {
        let input, cached, output: Double
        var valid: Bool { [input,cached,output].allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1e9 } }
        var reference: Double? { valid ? (1000*input + 300*output)/1e6 : nil }
        func estimate(_ usage: Usage) -> Double? {
            guard valid, let fresh = usage.input_tokens, let generated = usage.output_tokens else { return nil }
            let hit = usage.cache_read_input_tokens ?? 0
            let write = usage.cache_creation_input_tokens ?? 0
            guard fresh > 0 || generated > 0 || hit > 0 || write > 0 else { return nil }
            return ((Double(fresh)+Double(write))*input + Double(hit)*cached + Double(generated)*output)/1e6
        }
    }
    var tierOverride: String?
    var enabled = true
    var maxTokens: Int?
    var deviceID: String?
    var tokenLimit: Int { min(16384,max(256,maxTokens ?? (`protocol` == "gateway" ? 4096 : 16384))) }
    var local: Bool { ["127.0.0.1","localhost","[::1]","::1"].contains(URL(string:baseURL)?.host?.lowercased() ?? "") }
    var valid: Bool {
        guard ["openai","anthropic","gateway"].contains(`protocol`), auth=="key",
              let u=URL(string:baseURL), let host=u.host, !host.isEmpty, u.user==nil, u.password==nil, u.query==nil, u.fragment==nil,
              u.scheme=="https" || (local && u.scheme=="http") else { return false }
        return `protocol`=="gateway" ? AppsGateway.valid(baseURL) : host.lowercased() != "script.google.com"
    }
    func accepts(_ key:String)->Bool {
        valid && !key.contains(where:{$0.isWhitespace}) && (local || !key.isEmpty) && (`protocol` != "gateway" || key.count>=32)
    }
    var scope:String { id + ":" + AppsGateway.scope(endpoint,token:`protocol`) }
    var entry: KeychainEntry { KeychainEntry(service:"local.antigravity.tasks.connection",account:id) }
    var endpoint: String {
        if provider=="openrouter" && `protocol`=="anthropic" && baseURL.hasSuffix("/api") { return baseURL+"/v1" }
        return baseURL
    }
    func catalog(_ key:String) async throws -> ([String],[String]) {
        guard accepts(key), let url=URL(string:endpoint) else {throw APIProblem("config")}
        if `protocol`=="gateway" { return try await AppsGateway.list(baseURL,key:key,device:deviceID) }
        var req=URLRequest(url:url.appendingPathComponent("models"),timeoutInterval:30)
        if `protocol`=="anthropic" && provider != "openrouter" {
            req.setValue(key,forHTTPHeaderField:"x-api-key")
            req.setValue("2023-06-01",forHTTPHeaderField:"anthropic-version")
        } else if !key.isEmpty { req.setValue("Bearer "+key,forHTTPHeaderField:"Authorization") }
        let session=URLSession(configuration:.ephemeral,delegate:DirectChatDelegate(),delegateQueue:nil)
        defer { session.invalidateAndCancel() }
        let (data,response)=try await session.data(for:req)
        let code=(response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {throw APIProblem(http:code)}
        guard let json=try? JSONSerialization.jsonObject(with:data) as? [String:Any],let rows=json["data"] as? [[String:Any]] else { throw APIProblem("protocol") }
        return (Array(Set(rows.compactMap{$0["id"] as? String}.filter{!$0.isEmpty && (key.isEmpty || !$0.contains(key))})).sorted(),[])
    }
}
enum RegistryFile {
    struct Contents: Codable { var version=2; var connections:[Connection] }
    static func read(_ url:URL) throws -> [Connection] {
        let data=try Data(contentsOf:url)
        let contents:Contents
        do {contents=try JSONDecoder().decode(Contents.self,from:data)}
        catch {
            if (try? JSONSerialization.jsonObject(with:data)) == nil {
                try FileManager.default.moveItem(at:url,to:url.deletingPathExtension().appendingPathExtension(UUID().uuidString+".bak"))
            }
            throw error
        }
        guard contents.version==2,Set(contents.connections.map(\.id)).count==contents.connections.count else {throw APIProblem("config")}
        return contents.connections
    }
}
@MainActor final class ConnectionStore:ObservableObject {
    static let shared=ConnectionStore()
    @Published private(set) var rows:[Connection]=[]
    @Published var note=""
    @Published var states:[String:String]=[:]
    private var secrets:[String:String]=[:]
    private let file=AppFiles.directory.appendingPathComponent("connections.json")
    private var blocked=false
    init() {
        if FileManager.default.fileExists(atPath:file.path) {
            do {rows=try RegistryFile.read(file)}
            catch { note="Не удалось загрузить connections.json. Проверьте файл или резервную копию.";blocked=FileManager.default.fileExists(atPath:file.path) }
        }
        for row in rows where row.enabled && row.valid {
            secrets[row.id]=try? row.entry.read().get()
        }
        if !blocked && !FileManager.default.fileExists(atPath:file.path) && note.isEmpty {
            for engine in Engine.allCases where engine != .compatible {
                guard let secret=try? KeychainEntry.porubot(engine.keyName).read().get() else {continue}
                let router=engine == .router
                let row=Connection(id:"legacy-"+engine.keyName,provider:router ? "openrouter":engine.rawValue,title:engine.rawValue,protocol:router ? "anthropic":"native",baseURL:router ? "https://openrouter.ai/api":"",models:router ? [] : engine.presets,modelSource:router ? "catalog":"presets")
                do {try row.entry.save(secret).get();rows.append(row);secrets[row.id]=secret} catch {note="Проверьте доступ к Связке ключей"}
            }
            do {try persist(rows)} catch {note="Не удалось сохранить подключения"}
        }
    }
    private func persist(_ list:[Connection]) throws {
        guard !blocked else {throw APIProblem("config")}
        try FileManager.default.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
        try JSONEncoder().encode(RegistryFile.Contents(connections:list)).write(to:file,options:.atomic)
        rows=list
    }
    func enabled(_ engine:Engine, account:Bool, legacy:Bool)->Bool {
        Self.enabled(rows,engine,account:account,legacy:legacy)
    }
    static func enabled(_ rows:[Connection],_ engine:Engine, account:Bool, legacy:Bool)->Bool {
        let id=engine.nativeID(account)
        return rows.first{$0.id==id}?.enabled ?? (!account || legacy)
    }
    func setEnabled(_ engine:Engine, account:Bool, enabled:Bool) {
        let id=engine.nativeID(account)
        var next=rows
        if let i=next.firstIndex(where:{$0.id==id}) { next[i].enabled=enabled }
        else {
            next.append(Connection(id:id,provider:engine.rawValue,title:engine.rawValue,
                protocol:"native",baseURL:"",auth:account ? "account":"key",
                models:account ? []:engine.presets,modelSource:account ? "cli":"presets",enabled:enabled))
        }
        do {try persist(next)} catch {note="Проверьте connections.json"}
    }
    func nativeEntry(_ engine:Engine)->KeychainEntry {
        KeychainEntry(service:"local.antigravity.tasks.connection",account:"legacy-"+engine.keyName)
    }
    func remember(_ engine:Engine) {
        let id="legacy-"+engine.keyName
        guard !rows.contains(where:{$0.id==id}) else {return}
        let row=Connection(id:id,provider:engine.rawValue,title:engine.rawValue,protocol:"native",baseURL:"",models:engine.presets,modelSource:"presets")
        do {try persist(rows+[row])} catch {note="Проверьте connections.json"}
    }
    func key(_ row:Connection)->String {secrets[row.id] ?? ""}
    var available:[Connection] { rows.filter{$0.enabled && $0.accepts(key($0))} }
    func save(_ row:Connection,_ key:String) throws {
        guard row.accepts(key), !row.title.isEmpty, row.deviceID?.range(of:#"^[a-zA-Z0-9_-]{1,48}$"#,options:.regularExpression) != nil || row.deviceID==nil,
              key.isEmpty || !(row.title+row.baseURL+row.models.joined()+(row.deviceID ?? "")).contains(key) else {throw APIProblem("config")}
        let old=secrets[row.id]
        if key.isEmpty {try row.entry.remove()} else {try row.entry.save(key).get()}
        do {try persist(rows.filter{$0.id != row.id}+[row])}
        catch {if let old {try row.entry.save(old).get()} else {try row.entry.remove()};throw error}
        secrets[row.id]=key
    }
    func toggle(_ row:Connection) throws {
        var next=row;next.enabled.toggle()
        if next.enabled { secrets[row.id]=try? row.entry.read().get() }
        try persist(rows.map{$0.id==row.id ? next:$0})
    }
    func delete(_ row:Connection) throws {
        let previous=rows
        try persist(rows.filter{$0.id != row.id})
        do {try row.entry.remove()} catch {try persist(previous);throw error}
        secrets.removeValue(forKey:row.id)
    }
}

extension Connection {
    static func legacyTurns(_ turns:[HistoryEntry], group:UUID?, folder:String, model:String, scope:String)->[HistoryEntry] {
        guard let group else {return []}
        return turns.filter { !$0.isImage && $0.engine==Engine.compatible.rawValue && $0.conversationID==group &&
            $0.connectionID==nil && $0.model==model && SavedSession.workspace($0.folder)==SavedSession.workspace(folder)
        }.suffix(12).map { old in var copy=old;copy.connectionID=scope;return copy }
    }
    static func context(_ turns:[HistoryEntry], group:UUID?, folder:String, id:String) -> [[String:Any]] {
        guard let group else {return []}
        var bytes=0, seen=Set<UUID>()
        var result:[[String:Any]]=[]
        for turn in turns.reversed() where !turn.isImage && turn.conversationID==group &&
            turn.connectionID==id && SavedSession.workspace(turn.folder)==SavedSession.workspace(folder) &&
            !turn.response.isEmpty && seen.insert(turn.id).inserted {
            bytes += turn.prompt.utf8.count + turn.response.utf8.count
            if bytes>96000 || result.count>=24 {break}
            result.append(["role":"assistant","content":turn.response])
            result.append(["role":"user","content":turn.prompt])
        }
        return result.reversed()
    }
    static func textModel(_ id:String)->Bool {
        !id.isEmpty && !["embedding","-image","-tts","-audio","-video","-realtime"].contains(where:id.lowercased().contains)
    }
    static func tier(_ id:String,_ override:String?)->LocalRouting.Quality {
        if let known=LocalRouting.gatewayQuality(id) ?? LocalRouting.quality(provider:.codex,id:id) ?? LocalRouting.quality(provider:.claude,id:id) ?? LocalRouting.quality(provider:.deepseek,id:id) { return known }
        if override=="economical" {return .economical}
        if override=="premium" {return .premium}
        if override=="standard" {return .standard}
        let name=id.lowercased()
        if ["mini","nano","flash","haiku","-lite"].contains(where:name.contains) {return .economical}
        if ["-pro","opus","large"].contains(where:name.contains) {return .premium}
        return .standard
    }
}

struct ProviderEditor:View {
    @ObservedObject var store:ConnectionStore
    var use:(Connection)->Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft=Connection()
    @State private var secret=""
    @State private var modelList=""
    @State private var notice=""
    @State private var reveal=false
    @State private var confirm=false
    @State private var busy=false
    @State private var prices = ["","",""]
    @State private var tier="auto"
    private func capability(_ name:String) -> Binding<Bool> {
        Binding(get:{draft.capabilities.contains(name)},set:{ enabled in
            draft.capabilities.removeAll { $0 == name }
            if enabled { draft.capabilities.append(name) }
        })
    }
    private func load(_ row:Connection) {
        prices = row.rates.map { [String($0.input),String($0.cached),String($0.output)] } ?? ["","",""]
        draft=row; secret=store.key(row); tier=row.tierOverride ?? "auto"
        modelList=row.models.joined(separator:", "); notice="";reveal=false
    }
    private func save() {
        var row=draft
        if row.protocol != "openai" {row.capabilities.removeAll { ["json","reasoning"].contains($0) }}
        row.rates=nil
        if prices.contains(where: { !$0.isEmpty }) {
            let values = prices.compactMap { Double($0.trimmingCharacters(in:.whitespaces).replacingOccurrences(of:",",with:".")) }
            guard values.count == 3 else { notice="Заполните все три цены или оставьте их пустыми"; return }
            row.rates = .init(input:values[0],cached:values[1],output:values[2])
            guard row.rates?.valid == true else { notice="Проверьте цены"; return }
        }
        row.models=LocalRouting.savedModels(modelList.split(whereSeparator:{$0=="," || $0.isWhitespace}).enumerated().map{(key:String(format:"%06d",$0.offset),model:String($0.element))})
        row.tierOverride=tier=="auto" ? nil:tier
        do {
            try store.save(row,secret)
            if row.enabled && !row.models.isEmpty {use(row);dismiss()} else { notice="Сохранено" }
        } catch {notice=error.localizedDescription}
    }
    var body:some View {
        VStack(alignment:.leading,spacing:10) {
            HStack { Text("Провайдеры").font(.title2);Spacer();Button("Готово"){dismiss()} }
            Text("Нативные · Codex, Antigravity, DeepSeek, Claude Code").foregroundStyle(.secondary)
            HStack {Text("Сторонние API").bold();Spacer();Button("+ Добавить"){load(Connection())} }
            ScrollView {
                ForEach(store.rows.filter{$0.protocol != "native"}) { row in
                    HStack {
                        Button(row.title){load(row)}
                        Text(!row.enabled ? "Выключено" : !row.valid ? "Адрес или протокол недоступен" : store.states[row.id] ?? "Не проверено").font(.caption)
                        Spacer()
                        Button(row.enabled ? "Выключить":"Включить"){
                            do {try store.toggle(row);if row.id==draft.id {draft.enabled.toggle()}} catch {notice=error.localizedDescription}
                        }
                    }
                }
            }.frame(height:82)
            Divider()
            HStack {
                Picker("Сервис",selection:Binding(get:{draft.provider},set:{ id in
                    if let p=Provider.presets.first(where:{$0.id==id}) {load(Connection(provider:id,title:p.name,protocol:p.protocol,baseURL:p.baseURL))}
                })) { ForEach(Provider.presets){Text($0.name).tag($0.id)} }
                Picker("Протокол",selection:$draft.protocol) {
                    ForEach(["openai","anthropic","gateway"],id:\.self){Text($0).tag($0)}
                }
            }
            TextField("Название",text:$draft.title)
            TextField("Base URL",text:Binding(get:{draft.baseURL},set:{ next in
                if draft.baseURL != next {secret="";draft.capabilities=[];draft.baseURL=next}
            }))
            if draft.protocol=="gateway" {
                Text("Владелец скрипта и Google видят запросы, ответы и файлы. Провайдер видит IP Google. Обход региональных ограничений может нарушать условия Google.").font(.caption)
                TextField("ID устройства (необязательно)",text:Binding(get:{draft.deviceID ?? ""},set:{draft.deviceID=$0.isEmpty ? nil:$0}))
            }
            HStack {
                if reveal {TextField("Ключ",text:$secret)} else {SecureField("Ключ",text:$secret)}
                Button("Показать 5 с"){reveal=true;DispatchQueue.main.asyncAfter(deadline:.now()+5){reveal=false}}
            }
            TextField("Модели через запятую",text:$modelList).lineLimit(2)
            HStack {
                Picker("Класс",selection:$tier) {
                    Text("Авто").tag("auto");Text("Экономный").tag("economical")
                    Text("Стандартный").tag("standard");Text("Премиум").tag("premium")
                }
                Stepper("Токены · \(draft.tokenLimit)",value:Binding(get:{draft.tokenLimit},set:{draft.maxTokens=$0}),in:256...16384,step:256)
            }
            HStack {
                Text("USD за 1 млн токенов")
                TextField("Ввод",text:$prices[0])
                TextField("Кэш",text:$prices[1])
                TextField("Вывод",text:$prices[2])
            }
            Toggle("Файлы проекта",isOn:Binding(get:{draft.projectFiles},set:{ enabled in
                draft.capabilities.removeAll { $0 == "files" || $0 == "tools" }
                if enabled { draft.capabilities.append("files") }
            }))
            if draft.projectFiles {
                Text("Модель и её субагенты с этим подключением могут читать файлы выбранной папки. Правки в Build требуют подтверждения.").font(.caption)
                Toggle("Команды с подтверждением",isOn:Binding(get:{draft.capabilities.contains("tools")},set:{ enabled in
                    draft.capabilities.removeAll { $0 == "files" || $0 == "tools" }
                    draft.capabilities.append(enabled ? "tools" : "files")
                }))
            }
            if draft.protocol == "openai" {
                HStack {
                    Toggle("Ответ в JSON",isOn:capability("json"))
                    Toggle("Усиленные рассуждения",isOn:capability("reasoning"))
                }.help("Только для моделей с поддержкой response_format и reasoning_effort соответственно")
            }
            Text(notice.isEmpty ? store.note:notice).font(.caption)
            HStack {
                Button("Проверить и загрузить модели"){
                    busy=true
                    let row=draft, key=secret
                    Task {
                        defer {busy=false}
                        do {
                            let (models,warnings)=try await row.catalog(key)
                            guard row.id==draft.id, row.baseURL==draft.baseURL, secret==key else {return}
                            if !models.isEmpty {modelList=models.joined(separator:", ");draft.modelSource="catalog"}
                            notice="OK · \(models.count) моделей "+warnings.joined(separator:", ")
                        } catch {notice=APIProblem.describe(error)}
                        store.states[row.id]=notice
                    }
                }.disabled(busy)
                Button("Удалить",role:.destructive){confirm=true}.disabled(!store.rows.contains(where:{$0.id==draft.id}))
                Spacer()
                Button("Сохранить",action:save).disabled(busy)
            }
        }.padding(18).frame(width:610).alert("Удалить подключение и ключ?",isPresented:$confirm) {
            Button("Удалить",role:.destructive){do {try store.delete(draft);load(Connection())} catch {notice=error.localizedDescription}}
            Button("Отмена",role:.cancel){}
        }
    }
}


extension Engine {
    func authMode(for scope:String?)->Bool? {
        guard supportsAccount else {return nil}
        if scope==nativeID(true) {return true}
        if scope==nativeID(false) {return false}
        return nil
    }
    func nativeID(_ account:Bool)->String { (account ? "cli-" : "legacy-")+keyName }
}
