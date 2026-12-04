import Foundation

struct ChromeUnavailable: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct ChromeSessionInterrupted: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct CommandTimeout: LocalizedError {
    let errorDescription: String? = "命令执行超时，请重试。"
}

struct CommandFailure: LocalizedError {
    let errorDescription: String?
    let code: String?
    let message: String?

    init(output: String, diagnostics: String) {
        let envelope = [output, diagnostics].lazy.compactMap { text -> [String: Any]? in
            guard let first = text.firstIndex(of: "{"), let last = text.lastIndex(of: "}"), first <= last,
                  let object = try? JSONSerialization.jsonObject(with: Data(text[first...last].utf8)) as? [String: Any]
            else { return nil }
            return object["error"] as? [String: Any]
        }.first
        code = (envelope?["code"] as? String)?.lowercased()
        message = envelope?["message"] as? String
        let combined = [output, diagnostics].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        errorDescription = message ?? (combined.isEmpty ? "命令执行失败" : combined)
    }
}

struct Command {
    static func run(_ executable: URL, _ arguments: [String], environment: [String: String]? = nil,
                    timeout: Duration? = nil, cancellable: Bool = false) async throws -> Data {
        let worker = Task.detached {
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            process.environment = environment
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LinkWord-process-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let outputPath = directory.appendingPathComponent("stdout")
            let errorPath = directory.appendingPathComponent("stderr")
            try Data().write(to: outputPath)
            try Data().write(to: errorPath)
            let output = try FileHandle(forWritingTo: outputPath)
            let diagnostics = try FileHandle(forWritingTo: errorPath)
            defer {
                try? output.close()
                try? diagnostics.close()
            }
            process.standardOutput = output
            process.standardError = diagnostics
            try Task.checkCancellation()
            try process.run()
            let deadline = timeout.map { ContinuousClock.now + $0 }
            do {
                while process.isRunning {
                    if let deadline, ContinuousClock.now >= deadline { throw CommandTimeout() }
                    try await Task.sleep(for: .milliseconds(100))
                }
            } catch {
                if process.isRunning { process.terminate() }
                throw error
            }
            try Task.checkCancellation()
            let result = try Data(contentsOf: outputPath)
            guard process.terminationStatus == 0 else {
                let stderr = try Data(contentsOf: errorPath)
                throw CommandFailure(output: String(decoding: result, as: UTF8.self),
                                     diagnostics: String(decoding: stderr, as: UTF8.self))
            }
            return result
        }
        if !cancellable { return try await worker.value }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }
}

struct BrowserShot {
    let url: String
    let width: Double
    let viewportHeight: Double
    let scrollX: Double
    let scrollY: Double
    let matched: Bool
    let contentReady: Bool
    let accessBlocked: Bool
    let pageMissing: Bool
    let redactions: [CGRect]

    init(dictionary: [String: Any]) throws {
        guard let url = dictionary["url"] as? String, let width = dictionary["width"] as? Double,
              let viewportHeight = dictionary["viewportHeight"] as? Double,
              let x = dictionary["scrollX"] as? Double, let y = dictionary["scrollY"] as? Double,
              let matched = dictionary["matched"] as? Bool,
              let redactions = dictionary["redactions"] as? [[String: Double]],
              width > 0, viewportHeight > 0 else {
            throw Failure("网页未返回有效的截图范围")
        }
        self.url = url
        self.width = width
        self.viewportHeight = viewportHeight
        self.scrollX = x
        self.scrollY = y
        self.matched = matched
        contentReady = dictionary["contentReady"] as? Bool ?? false
        self.accessBlocked = dictionary["accessBlocked"] as? Bool ?? false
        self.pageMissing = dictionary["pageMissing"] as? Bool ?? false
        self.redactions = redactions.compactMap { box in
            guard let x = box["x"], let y = box["y"],
                  let width = box["width"], let height = box["height"],
                  width > 0, height > 0 else { return nil }
            return CGRect(x: x, y: y, width: width, height: height)
        }
    }

    func checkSameViewport(_ other: Self) throws {
        guard url == other.url, abs(width - other.width) <= 1, abs(viewportHeight - other.viewportHeight) <= 1,
              abs(scrollX - other.scrollX) <= 2, abs(scrollY - other.scrollY) <= 2 else {
            throw Failure("截图时网页位置发生变化，可以在当前页重试")
        }
    }
}

@MainActor
final class Chrome {
    private var session = "linkword-" + UUID().uuidString.prefix(8)
    private var sessionStarted = false
    private var tab: String?
    private let executable: URL?
    private var environment = ProcessInfo.processInfo.environment

    init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let versions = home.appendingPathComponent(".nvm/versions/node", isDirectory: true)
        let nodeDirs = (try? FileManager.default.contentsOfDirectory(at: versions, includingPropertiesForKeys: nil)) ?? []
        let binDirs = nodeDirs.sorted { $0.lastPathComponent.compare($1.lastPathComponent, options: .numeric) == .orderedDescending }
            .map { $0.appendingPathComponent("bin").path }
        let userDirs = [home.appendingPathComponent(".local/bin").path, home.appendingPathComponent("bin").path]
        let path = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let candidates = path + binDirs + userDirs + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        executable = candidates.map { URL(fileURLWithPath: $0).appendingPathComponent("opencli") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
        let cliDir = executable.map { [$0.deletingLastPathComponent().path] } ?? []
        environment["PATH"] = (cliDir + candidates).joined(separator: ":")
        environment["OPENCLI_WINDOW"] = "foreground"
        environment["OPENCLI_BROWSER_CONNECT_TIMEOUT"] = "9"
        environment["OPENCLI_BROWSER_COMMAND_TIMEOUT"] = "22"
        environment["NODE_NO_WARNINGS"] = "1"
    }

    private var tabOption: [String] { tab.map { ["--tab", $0] } ?? [] }
    var hasTab: Bool { tab != nil }
    var hasSession: Bool { sessionStarted }
    var isInstalled: Bool { executable != nil }

    private func command(_ args: [String], timeout: Duration = .seconds(32)) async throws -> Data {
        guard let executable else {
            throw ChromeUnavailable("找不到 OpenCLI，可切换到内置浏览器。")
        }
        do {
            let result = try await Command.run(executable, ["browser", session] + args, environment: environment,
                                               timeout: timeout, cancellable: true)
            try Task.checkCancellation()
            return result
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as CommandFailure {
            let code = error.code ?? ""
            let message = error.localizedDescription.lowercased()
            if ["extension_not_connected", "browser_not_connected", "profile_not_connected"].contains(code)
                || message.contains("browser bridge extension not connected")
                || message.contains("browser bridge extension is not connected")
                || message.contains("browser profile") && message.contains("not connected") {
                throw ChromeUnavailable("Chrome 未连接。请打开已安装 OpenCLI 扩展的 Chrome 窗口后重试。")
            }
            let invalidTarget = message.contains("target tab ") &&
                (message.contains("is not part of the current browser session") ||
                 message.contains("could not be validated in the current browser session"))
            if invalidTarget || ["attach_failed", "detached_mid_command", "target_closed", "tab_not_found",
                "tab_closed", "stale_tab", "session_not_found"].contains(code)
                || message.contains("detached while handling command") || message.contains("no tab with id")
                || message.contains("attach failed: cannot access") {
                tab = nil
                throw ChromeSessionInterrupted("当前 Chrome 取证标签已失效，请重新打开网页。")
            }
            if code == "timeout" || message.contains("timed out") { throw CommandTimeout() }
            throw Failure(error.localizedDescription)
        }
    }

    private func object(_ data: Data) throws -> [String: Any] {
        let output = String(decoding: data, as: UTF8.self)
        guard let start = output.firstIndex(of: "{"), let end = output.lastIndex(of: "}"), start <= end,
              let obj = try JSONSerialization.jsonObject(with: Data(output[start...end].utf8)) as? [String: Any] else {
            throw Failure("OpenCLI 未返回 Chrome 页面信息")
        }
        return obj
    }

    func open(_ url: URL) async throws -> String {
        sessionStarted = true
        let result = try await object(command(["open", url.absoluteString] + tabOption))
        guard let page = result["page"] as? String, let url = result["url"] as? String, site(url) != nil else {
            throw Failure("Chrome 未打开有效网页")
        }
        tab = page
        return url
    }

    func evaluate(_ expression: String) async throws -> [String: Any] {
        guard hasTab else { throw ChromeSessionInterrupted("当前 Chrome 取证标签已失效，请重新打开网页。") }
        return try await object(command(["eval", expression] + tabOption))
    }

    func snapshot(to path: URL) async throws {
        guard hasTab else { throw ChromeSessionInterrupted("当前 Chrome 取证标签已失效，请重新打开网页。") }
        _ = try await command(["screenshot", path.path] + tabOption)
    }

    func close() async {
        guard sessionStarted else { return }
        _ = try? await command(["close"], timeout: .seconds(4))
        sessionStarted = false
        tab = nil
        session = "linkword-" + UUID().uuidString.prefix(8)
    }

    func reconnect(after error: Error) async throws {
        if error is ChromeSessionInterrupted { await close() }
        try await Task.sleep(for: .milliseconds(650))
    }
}
