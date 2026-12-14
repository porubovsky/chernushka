import SwiftUI
import Foundation

struct ServiceReport {
    var state: String
    var models: [String] = []
    var limits: [String] = []
    var cached = false
    var preset = false
    var cacheAllowed = true

    static var unavailable:String { tr("Проверка не удалась","Check failed") }
    static var signedIn:String { tr("Вход выполнен","Signed in") }
    static var signedOut:String { tr("Вход не выполнен","Signed out") }

    static func quotas(_ json:[String:Any]) -> [String] {
        func number(_ value:Any?) -> Double? {
            guard let n=value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else {return nil}
            return n.doubleValue
        }
        let groups=json["rateLimitsByLimitId"] as? [String:[String:Any]] ?? [:]
        let buckets=groups.isEmpty ? ["":json["rateLimits"] as? [String:Any] ?? json] : groups
        var rows=[String]()
        for key in buckets.keys.sorted() {
            guard let bucket=buckets[key] else {continue}
            for name in ["primary","secondary"] {
                guard let window=bucket[name] as? [String:Any], let used=number(window["usedPercent"]),
                      used.isFinite, used >= 0, used <= 100 else {continue}
                let minutes=window["windowDurationMins"] as? Int
                let label=minutes == 10080 ? tr("Неделя","Week") : minutes == 300 ? tr("5 часов","5 hours") :
                    minutes.map{String($0)+tr(" мин"," min")} ?? name
                let prefix=buckets.count>1 ? key+" · ":""
                var line=prefix+label+" · "+tr("осталось ","remaining ")+String(format:"%g%%",100-used)
                if let ts=number(window["resetsAt"]), ts>0,ts<253402300800 {
                    line+=tr(" · сброс "," · resets ")+Date(timeIntervalSince1970:ts).formatted(date:.abbreviated,time:.shortened)
                }
                rows.append(line)
            }
        }
        if json["ordinaryUsageAllowed"] as? Bool == false {rows.append(tr("Обычные запросы недоступны","Ordinary usage unavailable"))}
        return rows
    }

    static func inspect(_ engine:Engine, path:String)->Self {
        if engine == .codex {
            return (try? CodexConnection.report(executable:path)) ?? Self(state:unavailable)
        }
        func run(_ args:[String])->(Bool,String) {
            let task=Process(), pipe=Pipe()
            task.executableURL=URL(fileURLWithPath:path)
            task.currentDirectoryURL=FileManager.default.homeDirectoryForCurrentUser
            task.environment=engine.environment(key:"",account:true)
            task.arguments=args
            task.standardInput=FileHandle.nullDevice
            task.standardOutput=pipe
            task.standardError=pipe
            do {try task.run()} catch {return (false,"")}
            let timer=DispatchWorkItem { if task.isRunning {kill(task.processIdentifier,SIGKILL)} }
            DispatchQueue.global().asyncAfter(deadline:.now()+10,execute:timer)
            defer {timer.cancel()}
            let data=pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            return (task.terminationStatus==0,String(decoding:data,as:UTF8.self))
        }
        let flags=["--settings",#"{"modelProvider":""}"#]
        let (ok,output)=run(engine == .claude ? ["auth","status","--json"] : flags+["usage","--json"])
        let json=(try? JSONSerialization.jsonObject(with:Data(output.utf8))) as? [String:Any]
        if engine == .claude {
            let login=json?["loggedIn"] as? Bool
            return Self(state:login.map{$0 ? signedIn:signedOut} ?? unavailable, models:engine.presets,preset:true)
        }
        let error=output.lowercased()
        if !ok && (error.contains("not currently available in your location") || error.contains("user location is not supported")) {
            return Self(state:tr("Аккаунт недоступен в этом регионе","Account unavailable in this region"),cacheAllowed:false)
        }
        if !ok && ["not logged in","not signed in","please log in","please sign in","unauthenticated","run agy login"].contains(where:error.contains) {
            return Self(state:signedOut,cacheAllowed:false)
        }
        let (loaded,raw)=run(flags+["models"])
        let models=loaded ? ModelChoice.catalog(raw).map(\.selector) : []
        return Self(state:ok && json != nil ? signedIn:tr("Вход не подтверждён","Login unconfirmed"),
                    models:models,limits:ok ? quotas(json ?? [:]):[])
    }
}

struct ConnectionStatusView:View {
    let paths:[Engine:String]
    let api:[(String,String,[String])]
    @State private var reports:[Engine:ServiceReport]=[:]
    @State private var revision=0
    @State private var busy=true
    @State private var updated:Date?
    @Environment(\.dismiss) private var dismiss
    private let engines:[Engine]=[.codex,.claude,.gemini]

    private func refresh() async {
        busy=true
        reports=[:]
        await withTaskGroup(of:(Engine,ServiceReport).self) { group in
            for engine in engines {
                guard let path=paths[engine] else {continue}
                group.addTask { (engine,ServiceReport.inspect(engine,path:path)) }
            }
            for await (engine,result) in group {
                if Task.isCancelled {return}
                var report=result
                let key="statusModels."+engine.rawValue
                if !report.cacheAllowed {UserDefaults.standard.removeObject(forKey:key)}
                else if !report.preset {
                    if !report.models.isEmpty {UserDefaults.standard.set(report.models,forKey:key)}
                    else if let saved=UserDefaults.standard.stringArray(forKey:key),!saved.isEmpty {
                        report.models=saved
                        report.cached=true
                    }
                }
                reports[engine]=report
            }
        }
        updated=Date()
        busy=false
    }
    private func card(_ name:String,_ detail:String,_ report:ServiceReport)->some View {
        VStack(alignment:.leading,spacing:7) {
            Text(name).font(.headline)
            Text(detail).foregroundStyle(.secondary)
            if !report.state.isEmpty {Text(report.state)}
            if report.limits.isEmpty {Text(tr("Остаток лимита неизвестен","Remaining quota unknown")).foregroundStyle(.secondary)}
            ForEach(report.limits,id:\.self){Text($0).monospacedDigit()}
            if report.models.isEmpty {Text(tr("Нет данных о моделях","No model data")).font(.caption)}
            else {
                let title=report.cached ? tr("Каталог из кэша","Cached catalog") : report.preset ? tr("Настроенные модели","Configured models") : tr("Каталог CLI","CLI catalog")
                DisclosureGroup(title+" · "+String(report.models.count)){
                    Text(report.models.joined(separator:"\n")).frame(maxWidth:.infinity,alignment:.leading).textSelection(.enabled)
                }
            }
        }.frame(maxWidth:.infinity,alignment:.leading).padding(13).background(.quaternary.opacity(0.55),in:RoundedRectangle(cornerRadius:12))
    }
    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Text(tr("Состояние подключений","Connection status")).font(.title2.bold())
                Spacer()
                if busy {ProgressView().controlSize(.small)}
                else if let updated {Text(updated,style:.time).foregroundStyle(.secondary)}
                Button(tr("Обновить","Refresh")){revision+=1}.disabled(busy)
                Button(tr("Готово","Done")){dismiss()}.keyboardShortcut(.cancelAction)
            }
            ScrollView {
                VStack(alignment:.leading,spacing:10) {
                    forCLI
                    Text(tr("Ключи и сторонние API","Keys and external APIs")).font(.headline)
                    Text(tr("Показаны настройки. Ключи не отправляются на проверку.","Configuration only. Keys are not sent for validation.")).font(.caption)
                    ForEach(api.indices,id:\.self){i in
                        card(api[i].0,api[i].1,ServiceReport(state:"",models:api[i].2,preset:true))
                    }
                }
            }
        }.padding(20).frame(width:610,height:580).task(id:revision){await refresh()}
    }
    private var forCLI:some View {
        ForEach(engines,id:\.self){ engine in
            let installed=paths[engine] != nil
            card(engine.rawValue,engine.binary+" · "+(installed ? tr("CLI установлен","CLI installed"):tr("CLI не найден","CLI missing")),
                 reports[engine] ?? ServiceReport(state:installed ? tr("Проверяю…","Checking…"):""))
        }
    }
}
