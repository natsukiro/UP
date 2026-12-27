import AppKit
import Foundation

/// Checks GitHub Releases once a week for a newer UP! build and tracks the live League of Legends patch.
@MainActor
@Observable
final class AppUpdater {
    struct ReleaseInfo: Equatable, Sendable {
        var tagName: String
        var version: String
        var name: String
        var body: String
        var htmlURL: URL
        var zipAssetURL: URL?
        var dmgAssetURL: URL?
        var publishedAt: String?
    }

    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case available(ReleaseInfo)
        case downloading(Double)
        case installing
        case failed(String)
    }

    static let checkInterval: TimeInterval = 7 * 24 * 60 * 60
    private static let pollInterval: Duration = .seconds(24 * 60 * 60)

    private(set) var state: State = .idle
    private(set) var liveLoLPatch: String?
    private var loopTask: Task<Void, Never>?

    var currentVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? PatchInfo.appVersion
    }

    var bundledPatch: String {
        (Bundle.main.object(forInfoDictionaryKey: "UPPatchVersion") as? String) ?? PatchInfo.displayPatch
    }

    var hasUpdate: Bool {
        if case .available = state { return true }
        return false
    }

    var availableRelease: ReleaseInfo? {
        if case let .available(info) = state { return info }
        return nil
    }

    var isBusy: Bool {
        switch state {
        case .checking, .downloading, .installing: true
        default: false
        }
    }

    func effectiveRepo(settings: AppSettings) -> String {
        let custom = settings.updateRepo.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty { return custom }
        return (Bundle.main.object(forInfoDictionaryKey: "UPGitHubRepo") as? String) ?? "natsukiro/UP"
    }

    func startAutomaticLoop(settings: AppSettings, onUpdateFound: @escaping @MainActor (ReleaseInfo) -> Void) {
        guard loopTask == nil else { return }
        loopTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            while !Task.isCancelled {
                guard let self else { return }
                if settings.autoCheckUpdates {
                    let elapsed = Date().timeIntervalSince1970 - settings.lastUpdateCheck
                    if elapsed >= Self.checkInterval {
                        await self.checkNow(settings: settings, silent: true)
                        if let release = self.availableRelease {
                            onUpdateFound(release)
                        }
                    }
                }
                try? await Task.sleep(for: Self.pollInterval)
            }
        }
    }

    func checkNow(settings: AppSettings, silent: Bool = false) async {
        guard !isBusy else { return }
        state = .checking

        async let livePatchTask = Self.fetchLiveLoLPatch()
        let repo = effectiveRepo(settings: settings)
        let releaseURL = URL(string: "https://api.github.com/repos/\(repo)/releases/latest")

        guard let url = releaseURL else {
            liveLoLPatch = await livePatchTask
            state = .failed(tr("Invalid GitHub repository: %@", repo))
            return
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("UP-macOS/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            liveLoLPatch = await livePatchTask
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0

            if status == 404 {
                settings.lastUpdateCheck = Date().timeIntervalSince1970
                state = silent ? .upToDate : .failed(tr("No published release found yet on %@.", repo))
                return
            }
            guard status == 200 else {
                state = .failed(tr("Update check failed (HTTP %d).", status))
                return
            }

            let payload = try JSONDecoder().decode(GitHubRelease.self, from: data)
            let release = payload.toReleaseInfo()
            settings.lastUpdateCheck = Date().timeIntervalSince1970

            if let release, Self.isVersionNewer(release.version, than: currentVersion) {
                state = .available(release)
            } else {
                state = .upToDate
            }
        } catch {
            liveLoLPatch = await livePatchTask
            if silent {
                state = .idle
            } else {
                state = .failed(error.localizedDescription)
            }
        }
    }

    func installUpdate(_ release: ReleaseInfo) async {
        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension == "app", let zipURL = release.zipAssetURL else {
            NSWorkspace.shared.open(release.dmgAssetURL ?? release.htmlURL)
            return
        }

        state = .downloading(0)
        do {
            var request = URLRequest(url: zipURL)
            request.timeoutInterval = 120
            request.setValue("UP-macOS/\(currentVersion)", forHTTPHeaderField: "User-Agent")
            let (downloadedURL, response) = try await URLSession.shared.download(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                state = .failed(tr("Update download failed (HTTP %d).", (response as? HTTPURLResponse)?.statusCode ?? 0))
                return
            }
            state = .downloading(1)

            let fm = FileManager.default
            let workDir = fm.temporaryDirectory.appendingPathComponent("up-update-\(UUID().uuidString)", isDirectory: true)
            let zipPath = workDir.appendingPathComponent("update.zip")
            let extractDir = workDir.appendingPathComponent("extracted", isDirectory: true)
            try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
            try fm.moveItem(at: downloadedURL, to: zipPath)

            state = .installing
            guard Self.runProcess("/usr/bin/ditto", ["-x", "-k", zipPath.path, extractDir.path]) == 0 else {
                try? fm.removeItem(at: workDir)
                state = .failed(tr("Could not unpack the downloaded update."))
                return
            }

            let appName = "UP!.app"
            let candidate = Self.findAppBundle(named: appName, in: extractDir)
            guard let newApp = candidate,
                  fm.isExecutableFile(atPath: newApp.appendingPathComponent("Contents/MacOS/UP").path) else {
                try? fm.removeItem(at: workDir)
                state = .failed(tr("The update archive does not contain a valid UP!.app bundle."))
                return
            }

            let pid = ProcessInfo.processInfo.processIdentifier
            let scriptURL = workDir.appendingPathComponent("apply-update.sh")
            let script = """
            #!/bin/zsh
            set -euo pipefail
            TARGET="\(Self.shellEscape(bundleURL.path))"
            SOURCE="\(Self.shellEscape(newApp.path))"
            WORKDIR="\(Self.shellEscape(workDir.path))"
            PID=\(pid)

            while kill -0 "$PID" 2>/dev/null; do
              sleep 0.2
            done

            rm -rf "$TARGET"
            mv "$SOURCE" "$TARGET"
            xattr -dr com.apple.quarantine "$TARGET" 2>/dev/null || true
            open "$TARGET"
            rm -rf "$WORKDIR"
            """
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = [scriptURL.path]
            try process.run()
            NSApp.terminate(nil)
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    nonisolated static func fetchLiveLoLPatch() async -> String? {
        guard let url = URL(string: "https://ddragon.leagueoflegends.com/api/versions.json"),
              let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let versions = try? JSONDecoder().decode([String].self, from: data),
              let latest = versions.first else { return nil }
        return formatDisplayPatch(from: latest)
    }

    nonisolated static func formatDisplayPatch(from ddragon: String) -> String {
        let parts = ddragon.split(separator: ".")
        guard parts.count >= 2, let major = Int(parts[0]), let minor = Int(parts[1]) else { return ddragon }
        let displayMajor = major >= 15 ? major + 10 : major
        return "\(displayMajor).\(minor) (\(ddragon))"
    }

    nonisolated static func isVersionNewer(_ candidate: String, than current: String) -> Bool {
        let a = versionComponents(candidate)
        let b = versionComponents(current)
        let count = max(a.count, b.count)
        for i in 0..<count {
            let lhs = i < a.count ? a[i] : 0
            let rhs = i < b.count ? b[i] : 0
            if lhs != rhs { return lhs > rhs }
        }
        return false
    }

    private nonisolated static func versionComponents(_ raw: String) -> [Int] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let noPrefix = trimmed.hasPrefix("v") || trimmed.hasPrefix("V") ? String(trimmed.dropFirst()) : trimmed
        let base = noPrefix.split(separator: "-", maxSplits: 1).first.map(String.init) ?? noPrefix
        return base.split(separator: ".").compactMap { Int($0) }
    }

    private nonisolated static func runProcess(_ path: String, _ args: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        } catch {
            return -1
        }
    }

    private nonisolated static func findAppBundle(named name: String, in directory: URL) -> URL? {
        let fm = FileManager.default
        let direct = directory.appendingPathComponent(name, isDirectory: true)
        if fm.fileExists(atPath: direct.path) { return direct }
        guard let enumerator = fm.enumerator(at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return nil
        }
        for case let url as URL in enumerator where url.lastPathComponent == name {
            return url
        }
        return nil
    }

    private nonisolated static func shellEscape(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "$", with: "\\$")
            .replacingOccurrences(of: "`", with: "\\`")
    }
}

private struct GitHubRelease: Decodable, Sendable {
    struct Asset: Decodable, Sendable {
        var name: String
        var browser_download_url: String
    }

    var tag_name: String
    var name: String?
    var body: String?
    var html_url: String
    var published_at: String?
    var assets: [Asset]

    func toReleaseInfo() -> AppUpdater.ReleaseInfo? {
        guard let htmlURL = URL(string: html_url) else { return nil }
        let version = tag_name.hasPrefix("v") || tag_name.hasPrefix("V") ? String(tag_name.dropFirst()) : tag_name
        let zipAsset = assets.first { $0.name.lowercased().hasSuffix(".zip") }.flatMap { URL(string: $0.browser_download_url) }
        let dmgAsset = assets.first { $0.name.lowercased().hasSuffix(".dmg") }.flatMap { URL(string: $0.browser_download_url) }
        return AppUpdater.ReleaseInfo(
            tagName: tag_name,
            version: version,
            name: name ?? tag_name,
            body: body ?? "",
            htmlURL: htmlURL,
            zipAssetURL: zipAsset,
            dmgAssetURL: dmgAsset,
            publishedAt: published_at
        )
    }
}
