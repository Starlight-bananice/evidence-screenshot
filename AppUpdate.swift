import CryptoKit
import Foundation

struct AppUpdate {
    static let releasesURL = URL(string: "https://github.com/Starlight-bananice/evidence-screenshot/releases/latest")!
    static let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    private static let endpoint = URL(string: "https://api.github.com/repos/Starlight-bananice/evidence-screenshot/releases/latest")!
    private static let appName = "取证截图.app"
    private static let bundleID = "local.linkword.mac"
    private static let assetLimit = 200 * 1024 * 1024
    #if arch(arm64)
    private static let architecture = "arm64"
    private static let cpuType = CPU_TYPE_ARM64
    #else
    private static let architecture = "x86_64"
    private static let cpuType = CPU_TYPE_X86_64
    #endif

    struct Release {
        let version: String
        let assetURL: URL
        let digest: String
        let size: Int
    }

    private struct GitHubRelease: Decodable {
        let tagName: String
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]

        struct Asset: Decodable {
            let name: String
            let size: Int
            let digest: String?
            let browserDownloadUrl: URL
        }
    }

    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    private static func versionParts(_ string: String) -> [Int]? {
        let pieces = string.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = pieces.compactMap { part in
            part.utf8.allSatisfy { (48...57).contains($0) } ? Int(part) : nil
        }
        return pieces.count == 3 && numbers.count == 3 ? numbers : nil
    }

    func latest(after currentVersion: String = Self.currentVersion) async throws -> Release? {
        var request = URLRequest(url: Self.endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse, response.statusCode == 200,
              response.url == Self.endpoint else {
            throw Failure("暂时无法读取 GitHub 发布版本。")
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let release = try decoder.decode(GitHubRelease.self, from: data)
        guard !release.draft, !release.prerelease, release.tagName.hasPrefix("v") else { return nil }
        let version = String(release.tagName.dropFirst())
        guard let current = Self.versionParts(currentVersion), let newer = Self.versionParts(version) else {
            throw Failure("无法识别发布版本号。")
        }
        guard current.lexicographicallyPrecedes(newer) else { return nil }

        let name = "EvidenceScreenshot-\(version)-macOS-\(Self.architecture).zip"
        let asset = release.assets.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        guard let asset, asset.size > 0, asset.size <= Self.assetLimit,
              let digest = asset.digest, digest.hasPrefix("sha256:"), digest.count == 71,
              digest.dropFirst(7).utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              asset.browserDownloadUrl.scheme == "https", asset.browserDownloadUrl.host == "github.com",
              asset.browserDownloadUrl.path == "/Starlight-bananice/evidence-screenshot/releases/download/\(release.tagName)/\(asset.name)",
              asset.browserDownloadUrl.query == nil, asset.browserDownloadUrl.fragment == nil,
              asset.browserDownloadUrl.user == nil, asset.browserDownloadUrl.password == nil else {
            throw Failure("GitHub 发布页没有适用于这台 Mac 且可校验的更新包。")
        }
        return Release(version: version, assetURL: asset.browserDownloadUrl, digest: String(digest.dropFirst(7)), size: asset.size)
    }

    func download(_ release: Release, replacing installedApp: URL) async throws -> URL {
        let files = FileManager.default
        // Keep the replacement on the same volume as the installed app for the atomic swap.
        let directory = installedApp.deletingLastPathComponent()
            .appendingPathComponent(".LinkWord-update-" + UUID().uuidString, isDirectory: true)
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: false,
                                      attributes: [.posixPermissions: 0o700])
        } catch {
            throw Failure("当前安装目录不可写。请将取证截图移到可写的「应用程序」目录，或从 GitHub 下载新版。")
        }
        var prepared = false
        defer { if !prepared { try? files.removeItem(at: directory) } }

        let request = URLRequest(url: release.assetURL, timeoutInterval: 120)
        let (temporary, response) = try await session.download(for: request)
        defer { try? files.removeItem(at: temporary) }
        guard let response = response as? HTTPURLResponse, response.statusCode == 200,
              let url = response.url, url.scheme == "https", let host = url.host,
              ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"].contains(host),
              try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize == release.size else {
            throw Failure("GitHub 返回的更新包不完整。")
        }

        let archive = directory.appendingPathComponent("update.zip")
        try files.moveItem(at: temporary, to: archive)
        guard try await Self.archiveDigest(archive) == release.digest else {
            throw Failure("更新包校验失败，请重新下载。")
        }
        _ = try await Command.run(URL(fileURLWithPath: "/usr/bin/ditto"), ["-x", "-k", archive.path, directory.path],
                                  timeout: .seconds(60), cancellable: true)
        let stagedApp = directory.appendingPathComponent(Self.appName, isDirectory: true)
        guard try stagedApp.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
              let bundle = Bundle(url: stagedApp), bundle.bundleIdentifier == Self.bundleID,
              bundle.executableArchitectures?.contains(NSNumber(value: Self.cpuType)) == true,
              bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == release.version else {
            throw Failure("更新包内的应用版本或架构与发布信息不符。")
        }
        _ = try await Command.run(URL(fileURLWithPath: "/usr/bin/codesign"),
                                  ["--verify", "--strict", "--deep", stagedApp.path],
                                  timeout: .seconds(30), cancellable: true)
        try Task.checkCancellation()
        try files.removeItem(at: archive)
        prepared = true
        return directory
    }

    private static func archiveDigest(_ url: URL) async throws -> String {
        try await Task.detached {
            try SHA256.hash(data: Data(contentsOf: url, options: [.mappedIfSafe]))
                .map { String(format: "%02x", $0) }.joined()
        }.value
    }

    func install(from directory: URL, replacing installedApp: URL, resumeWorkbook: URL?) throws {
        let installer = installedApp.appendingPathComponent("Contents/Helpers/UpdateInstaller")
        let process = Process()
        process.executableURL = installer
        process.arguments = [String(ProcessInfo.processInfo.processIdentifier), Self.currentVersion,
                             installedApp.path, directory.path] + (resumeWorkbook.map { [$0.path] } ?? [])
        try process.run()
    }
}
