import CryptoKit
import Foundation
import MachO
import SwiftUI

enum ReleaseUpdater {
    static let releasesURL = URL(string: "https://github.com/porubovsky/chernushka/releases")!
    private static let latestURL = URL(string: "https://api.github.com/repos/porubovsky/chernushka/releases/latest")!
    private static let downloadPrefix = "/porubovsky/chernushka/releases/download/"

    struct Version: Equatable, Comparable {
        let parts: [Int]

        init?(_ string: String) {
            let value = string.hasPrefix("v") ? string.dropFirst() : string[...]
            let components = value.split(separator: ".", omittingEmptySubsequences: false)
            let numbers = components.compactMap { part -> Int? in
                guard !part.isEmpty, part.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
                return Int(part)
            }
            guard (1...3).contains(components.count), components.count == numbers.count else { return nil }
            parts = numbers + Array(repeating: 0, count: 3 - numbers.count)
        }

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.parts.lexicographicallyPrecedes(rhs.parts) }
    }

    struct Asset: Decodable {
        let name: String
        let size: Int64
        let digest: String?
        let browser_download_url: URL

        var checksum: String? {
            guard let digest, digest.hasPrefix("sha256:") else { return nil }
            let hash = digest.dropFirst(7).lowercased()
            return hash.count == 64 && hash.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } ? hash : nil
        }

        var architecture: String? {
            let name = name.lowercased()
            if name.contains("universal") { return "universal" }
            if ["arm64", "aarch64", "apple-silicon", "applesilicon"].contains(where: name.contains) { return "arm64" }
            if ["intel", "x86_64", "x64", "amd64"].contains(where: name.contains) { return "x86_64" }
            return nil
        }
    }

    struct Release: Decodable {
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]

        func update(after current: Version, architectures: [String]) throws -> Update? {
            guard !draft, !prerelease, let version = Version(tag_name), version > current else { return nil }
            let priority = Array(architectures.prefix(1)) + ["universal"] + Array(architectures.dropFirst()) + ["unspecified"]
            let candidates = assets.filter { asset in
                asset.name.lowercased().hasSuffix(".dmg") && asset.name.localizedCaseInsensitiveContains("macos")
                    && (1...1_000_000_000).contains(asset.size)
                    && asset.checksum != nil
                    && asset.browser_download_url.scheme == "https"
                    && asset.browser_download_url.host == "github.com"
                    && asset.browser_download_url.path == downloadPrefix + tag_name + "/" + asset.name
            }
            guard let asset = priority.lazy.compactMap({ architecture in
                candidates.first { ($0.architecture ?? "unspecified") == architecture }
            }).first else {
                throw Failure(tr("Для этого Mac нет подходящего DMG с контрольной суммой.", "No compatible DMG with a checksum was found for this Mac."))
            }
            return Update(tag: tag_name, version: version, asset: asset)
        }
    }

    struct Update {
        let tag: String
        let version: Version
        let asset: Asset
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private final class GitHubDownloads: NSObject, URLSessionTaskDelegate {
        static func permitted(_ url: URL?) -> Bool {
            guard let url, url.scheme == "https", let host = url.host else { return false }
            return ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"].contains(host)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(Self.permitted(request.url) ? request : nil)
        }
    }

    static var currentVersion: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "" }

    private static var supportedArchitectures: [String] {
        var supportsArm: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let arm = sysctlbyname("hw.optional.arm64", &supportsArm, &size, nil, 0) == 0 && supportsArm == 1
        #if arch(x86_64)
        return arm ? ["arm64", "x86_64"] : ["x86_64"]
        #else
        return ["arm64"]
        #endif
    }

    static func check() async throws -> Update? {
        guard let current = Version(currentVersion) else {
            throw Failure(tr("Не удалось определить установленную версию.", "Could not identify the installed version."))
        }
        var request = URLRequest(url: latestURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              response.url == latestURL else {
            throw Failure(tr("GitHub не вернул данные о последнем релизе.", "GitHub did not return the latest release."))
        }
        let release = try JSONDecoder().decode(Release.self, from: data)
        return try release.update(after: current, architectures: supportedArchitectures)
    }

    static func prepare(_ update: Update, installedAt installed: URL = Bundle.main.bundleURL) async throws -> Prepared {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 600
        let session = URLSession(configuration: configuration, delegate: GitHubDownloads(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (download, response) = try await session.download(from: update.asset.browser_download_url)
        defer { try? FileManager.default.removeItem(at: download) }
        guard (response as? HTTPURLResponse)?.statusCode == 200, GitHubDownloads.permitted(response.url) else {
            throw Failure(tr("Не удалось скачать обновление с GitHub.", "Could not download the update from GitHub."))
        }
        return try await Task.detached {
            try stage(download, update: update, installedAt: installed)
        }.value
    }

    static func stage(_ download: URL, update: Update, installedAt installed: URL) throws -> Prepared {
        let files = FileManager.default
        let attributes = try files.attributesOfItem(atPath: download.path)
        guard (attributes[.size] as? NSNumber)?.int64Value == update.asset.size,
              try sha256(download) == update.asset.checksum else {
            throw Failure(tr("Контрольная сумма DMG не совпала с релизом на GitHub.", "The DMG checksum did not match the GitHub release."))
        }

        let app = installed.resolvingSymlinksInPath()
        let parent = app.deletingLastPathComponent()
        guard app.pathExtension == "app", files.isWritableFile(atPath: parent.path),
              let expectedID = Bundle(url: app)?.bundleIdentifier else {
            throw Failure(tr("Перенеси Chernushka в папку, где разрешена запись, например в «Программы».", "Move Chernushka to a writable folder such as Applications."))
        }
        let staging = parent.appendingPathComponent(".porubot-update-\(UUID().uuidString)", isDirectory: true)
        let mount = staging.appendingPathComponent("mount", isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var keepStaging = false
        defer {
            if !keepStaging { try? files.removeItem(at: staging) }
        }
        try files.createDirectory(at: mount, withIntermediateDirectories: false)
        try command("/usr/bin/hdiutil", ["attach", download.path, "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path])
        var mounted = true
        defer {
            if mounted {
                do { try command("/usr/bin/hdiutil", ["detach", mount.path, "-force"]) }
                catch { keepStaging = true }
            }
        }

        let entries = try files.contentsOfDirectory(at: mount, includingPropertiesForKeys: [.isSymbolicLinkKey])
        guard let source = entries.first(where: {
            $0.pathExtension == "app" && (try? $0.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false
                && Bundle(url: $0)?.bundleIdentifier == expectedID
        }), let bundle = Bundle(url: source),
            let displayVersion = bundle.infoDictionary?["CFBundleShortVersionString"] as? String,
            Version(displayVersion) == update.version,
            let architectures = bundle.executableArchitectures,
            supportedArchitectures.contains(where: {
                architectures.contains(NSNumber(value: $0 == "arm64" ? CPU_TYPE_ARM64 : CPU_TYPE_X86_64))
            }) else {
            throw Failure(tr("В DMG нет Chernushka нужной версии и архитектуры.", "The DMG lacks Chernushka for this version and architecture."))
        }
        if let minimum = bundle.infoDictionary?["LSMinimumSystemVersion"] as? String,
           let required = Version(minimum) {
            let os = ProcessInfo.processInfo.operatingSystemVersion
            if let running = Version("\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"), running < required {
                throw Failure(tr("Новый релиз требует macOS \(minimum) или новее.", "The new release requires macOS \(minimum) or later."))
            }
        }
        let replacement = staging.appendingPathComponent(app.lastPathComponent, isDirectory: true)
        try command("/usr/bin/ditto", [source.path, replacement.path])
        try command("/usr/bin/codesign", ["--verify", "--deep", "--strict", "--all-architectures", replacement.path])
        try command("/usr/bin/hdiutil", ["detach", mount.path])
        mounted = false
        keepStaging = true
        return Prepared(app: app, replacement: replacement, staging: staging, version: update.version)
    }

    struct Prepared {
        let app: URL
        let replacement: URL
        let staging: URL
        let version: Version

        func discard() { try? FileManager.default.removeItem(at: staging) }

        func swapBundles() throws {
            guard renameatx_np(AT_FDCWD, app.path, AT_FDCWD, replacement.path, UInt32(RENAME_SWAP)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }

        func installAndRelaunch() throws {
            let plist = app.appendingPathComponent("Contents/Info.plist")
            let data = try Data(contentsOf: plist)
            let info = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
            guard let value = info?["CFBundleShortVersionString"] as? String,
                  let installed = Version(value), installed < version else {
                throw Failure(tr("Установленная версия уже не старее скачанного релиза.", "The installed version is already as new as the downloaded release."))
            }
            let helper = Process()
            helper.executableURL = URL(fileURLWithPath: "/bin/sh")
            helper.arguments = ["-c", """
                for attempt in $(/usr/bin/seq 1 150); do
                    if ! kill -0 "$1" 2>/dev/null; then
                        /usr/bin/open -n "$2" && /bin/rm -rf -- "$3"
                        exit
                    fi
                    /bin/sleep 0.2
                done
                """, "porubot-relaunch", String(ProcessInfo.processInfo.processIdentifier), app.path, staging.path]
            helper.standardInput = FileHandle.nullDevice
            helper.standardOutput = FileHandle.nullDevice
            helper.standardError = FileHandle.nullDevice
            try helper.run()
            do {
                try swapBundles()
            } catch {
                helper.terminate()
                throw error
            }
        }
    }

    private static func sha256(_ url: URL) throws -> String {
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        var hash = SHA256()
        while let bytes = try reader.read(upToCount: 1_048_576), !bytes.isEmpty { hash.update(data: bytes) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func command(_ executable: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure(tr("Не удалось проверить или распаковать DMG.", "Could not verify or unpack the DMG."))
        }
    }
}

struct ReleaseUpdateView: View {
    private enum Phase {
        case checking
        case current
        case available(ReleaseUpdater.Update)
        case installing
        case failed(String)
    }

    @Environment(\.dismiss) private var dismiss
    @State private var phase = Phase.checking
    @State private var checkCount = 0

    private var installing: Bool {
        if case .installing = phase { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(tr("Обновление Chernushka", "Chernushka update")).font(.headline)
            Text(tr("Установлена версия \(ReleaseUpdater.currentVersion)", "Installed version \(ReleaseUpdater.currentVersion)"))
                .foregroundStyle(.secondary)
            switch phase {
            case .checking:
                ProgressView(tr("Проверяю релизы на GitHub…", "Checking GitHub releases…"))
            case .current:
                Text(tr("Установлена последняя версия.", "You have the latest version."))
            case .available(let update):
                Text(tr("Доступен релиз \(update.tag).", "Release \(update.tag) is available."))
            case .installing:
                ProgressView(tr("Скачиваю и проверяю обновление…", "Downloading and verifying the update…"))
            case .failed(let message):
                Text(message).foregroundStyle(.secondary)
            }
            HStack {
                Link(tr("Релизы на GitHub", "GitHub releases"), destination: ReleaseUpdater.releasesURL)
                Spacer()
                Button(tr("Закрыть", "Close")) { dismiss() }.keyboardShortcut(.cancelAction)
                if case .available(let update) = phase {
                    Button(tr("Обновить и перезапустить", "Update and relaunch")) { install(update) }
                        .buttonStyle(.borderedProminent)
                } else if case .failed = phase {
                    Button(tr("Проверить снова", "Check again")) { checkCount += 1 }
                }
            }.disabled(installing)
        }
        .padding(20).frame(width: 490)
        .interactiveDismissDisabled(installing)
        .task(id: checkCount) {
            phase = .checking
            do {
                let update = try await ReleaseUpdater.check()
                guard !Task.isCancelled else { return }
                phase = update.map(Phase.available) ?? .current
            } catch {
                if !Task.isCancelled { phase = .failed(error.localizedDescription) }
            }
        }
    }

    private func install(_ update: ReleaseUpdater.Update) {
        phase = .installing
        Task { @MainActor in
            do {
                let prepared = try await ReleaseUpdater.prepare(update)
                do { try prepared.installAndRelaunch() }
                catch { prepared.discard(); throw error }
                NSApplication.shared.terminate(nil)
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }
}
