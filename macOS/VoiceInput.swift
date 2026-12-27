import SwiftUI
import Speech
import AVFoundation

@MainActor
final class DictationSession: ObservableObject {
    @Published var text = ""
    @Published var message = ""
    @Published var recording = false
    @Published var busy = false
    @Published var seconds = 0
    private var recorder: AVAudioRecorder?
    private var recognition: SFSpeechRecognitionTask?
    private var process: Process?
    private var timer: Task<Void,Never>?
    private var directory: URL?
    private var generation = UUID()
    private var recognizer: SFSpeechRecognizer?
    private var local = false

    nonisolated static let voiceFolder=NSHomeDirectory()+"/Library/Application Support/Chernushka/Voice/"
    static var whisper: String? {
        [voiceFolder+"whisper-cli","/opt/homebrew/bin/whisper-cli","/usr/local/bin/whisper-cli",NSHomeDirectory()+"/.local/bin/whisper-cli"]
            .first { FileManager.default.isExecutableFile(atPath:$0) }
    }

    func close() {
        generation=UUID()
        timer?.cancel()
        recorder?.stop()
        recorder=nil
        recognition?.cancel()
        recognition=nil
        if let process, process.isRunning { process.terminate() }
        process=nil
        if let directory { try? FileManager.default.removeItem(at:directory) }
        directory=nil
        busy=false
        recording=false
    }

    func start(language:String, model:String, useWhisper:Bool, offline:Bool) async {
        guard !busy && !recording else {return}
        let id=generation
        busy=true
        message=""
        local=offline
        if useWhisper {
            guard Self.whisper != nil, !model.isEmpty, FileManager.default.isReadableFile(atPath:model) else {
                finish(nil,tr("Нужны whisper-cli и модель .bin.","Install whisper-cli and select a .bin model.")); return
            }
        } else {
            let auth = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning:$0) }
            }
            guard generation==id else {return}
            guard auth == .authorized, let speech=SFSpeechRecognizer(locale:Locale(identifier:language)), speech.isAvailable,
                  !offline || speech.supportsOnDeviceRecognition else {
                finish(nil,tr("Проверьте доступ к распознаванию речи и наличие языка на Mac.","Check speech recognition permission and on-device language availability."));return
            }
            recognizer=speech
        }
        let granted=await AVCaptureDevice.requestAccess(for:.audio)
        guard generation==id else {return}
        guard granted else {finish(nil,tr("Разрешите микрофон в настройках macOS.","Allow microphone access in macOS Settings."));return}
        do {
            let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
            directory=dir
            let audio=try AVAudioRecorder(url:dir.appendingPathComponent("speech.wav"),settings:[
                AVFormatIDKey:kAudioFormatLinearPCM, AVSampleRateKey:16000, AVNumberOfChannelsKey:1,
                AVLinearPCMBitDepthKey:16,AVLinearPCMIsFloatKey:false,AVLinearPCMIsBigEndianKey:false])
            guard audio.record(forDuration:55) else {throw CocoaError(.fileWriteUnknown)}
            recorder=audio
            busy=false
            recording=true
            seconds=0
            timer=Task { [weak self] in
                for n in 1...55 {
                    try? await Task.sleep(nanoseconds:1_000_000_000)
                    guard !Task.isCancelled, self?.generation==id else {return}
                    self?.seconds=n
                }
                self?.stop(language:language,model:model,useWhisper:useWhisper)
            }
        } catch {finish(nil,error.localizedDescription)}
    }

    func stop(language:String,model:String,useWhisper:Bool) {
        guard recording, let url=recorder?.url else {return}
        let id=generation
        timer?.cancel()
        recorder?.stop()
        recorder=nil
        recording=false
        busy=true
        message=tr("Распознаю…","Transcribing…")
        timer=Task { [weak self] in
            try? await Task.sleep(nanoseconds:120_000_000_000)
            guard !Task.isCancelled, self?.generation==id else {return}
            self?.finish(nil,tr("Истекло время распознавания.","Transcription timed out."))
        }
        if useWhisper {
            guard let executable=Self.whisper else {finish(nil,"whisper-cli");return}
            let job=Process()
            job.executableURL=URL(fileURLWithPath:executable)
            job.arguments=["-m",model,"-l",String(language.prefix(2)),"-f",url.path,"-otxt","-of",url.path]
            job.standardOutput=FileHandle.nullDevice
            job.standardError=FileHandle.nullDevice
            job.terminationHandler={ [weak self] child in
                Task { @MainActor in
                    guard let self, self.generation==id else {return}
                    let result=try? String(contentsOf:url.appendingPathExtension("txt"),encoding:.utf8)
                    self.finish(child.terminationStatus==0 ? result:nil,nil)
                }
            }
            process=job
            do {try job.run()} catch {finish(nil,error.localizedDescription)}
        } else {
            let request=SFSpeechURLRecognitionRequest(url:url)
            request.requiresOnDeviceRecognition=local
            request.shouldReportPartialResults=false
            recognition=recognizer?.recognitionTask(with:request) { [weak self] result,error in
                guard result?.isFinal==true || error != nil else {return}
                Task { @MainActor in
                    guard let self, self.generation==id else {return}
                    self.finish(result?.bestTranscription.formattedString,error?.localizedDescription)
                }
            }
        }
    }

    private func finish(_ value:String?,_ error:String?) {
        close()
        let clean=value?.trimmingCharacters(in:.whitespacesAndNewlines) ?? ""
        if clean.isEmpty {message=error ?? tr("Не удалось распознать речь.","Could not transcribe speech.")}
        else {text += (text.isEmpty ? "" : " ")+clean;message=""}
    }
}

struct VoiceInput: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var voice=DictationSession()
    @AppStorage("voiceLocale") private var language=AppLanguage.current=="ru" ? "ru-RU":"en-US"
    @AppStorage("voiceWhisper") private var whisper=FileManager.default.isExecutableFile(atPath:DictationSession.voiceFolder+"whisper-cli") && FileManager.default.isReadableFile(atPath:DictationSession.voiceFolder+"ggml-tiny.bin")
    @AppStorage("voiceOffline") private var offline=true
    @AppStorage("voiceModel") private var model=FileManager.default.isReadableFile(atPath:DictationSession.voiceFolder+"ggml-tiny.bin") ? DictationSession.voiceFolder+"ggml-tiny.bin" : ""
    let insert:(String)->Void
    var body:some View {
        VStack(alignment:.leading,spacing:14) {
            Label(tr("Голосовой ввод","Voice input"),systemImage:"waveform").font(.title2.bold())
            Group {
                Picker("",selection:$language) {Text("Русский").tag("ru-RU"); Text("English").tag("en-US")}.labelsHidden().pickerStyle(.segmented)
                Picker("",selection:$whisper) {Text("Apple Speech").tag(false); Text("whisper.cpp").tag(true)}.labelsHidden().pickerStyle(.segmented)
                if whisper {
                    Button(model.isEmpty ? tr("Выбрать модель .bin","Select .bin model"):URL(fileURLWithPath:model).lastPathComponent) {
                        let dialog=NSOpenPanel()
                        if dialog.runModal() == .OK, let url=dialog.url, url.pathExtension=="bin" { model=url.path }
                    }
                    if DictationSession.whisper==nil {Text(tr("Установите whisper-cli, например через brew install whisper-cpp.","Install whisper-cli, e.g. brew install whisper-cpp.")).font(.caption)}
                } else {
                    Toggle(tr("Только на этом Mac","On this Mac only"),isOn:$offline)
                    if !offline {Text(tr("Аудио может передаваться Apple.","Audio may be sent to Apple.")).font(.caption)}
                }
            }.disabled(voice.recording || voice.busy)
            Button {
                if voice.recording {voice.stop(language:language,model:model,useWhisper:whisper)}
                else {Task {await voice.start(language:language,model:model,useWhisper:whisper,offline:offline)}}
            } label: {
                Label(voice.recording ? tr("Остановить","Stop")+" · \(voice.seconds) / 55 "+tr("с","s"):tr("Записать фразу","Record a phrase"),systemImage:voice.recording ? "stop.circle.fill":"mic.fill")
            }.disabled(voice.busy)
            if !voice.message.isEmpty {Text(voice.message).font(.callout)}
            TextEditor(text:$voice.text).font(.body).frame(height:100).padding(6).overlay(RoundedRectangle(cornerRadius:8).stroke(.secondary.opacity(0.4)))
            HStack {
                Button(tr("Отмена","Cancel")) {voice.close();dismiss()}.keyboardShortcut(.cancelAction)
                Spacer()
                Button(tr("Вставить в запрос","Insert into draft")) {insert(voice.text);dismiss()}
                    .disabled(voice.recording || voice.busy || voice.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
            }
        }.padding(20).frame(width:430).onDisappear {voice.close()}
    }
}
