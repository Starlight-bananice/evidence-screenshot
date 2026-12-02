import AppKit
import Darwin

@main
enum UpdateInstaller {
    static func main() {
        let arguments = CommandLine.arguments
        guard arguments.count == 5 || arguments.count == 6,
              let parent = pid_t(arguments[1]), parent > 1 else { return }

        let installed = URL(fileURLWithPath: arguments[3]).standardizedFileURL
        let directory = URL(fileURLWithPath: arguments[4]).standardizedFileURL
        let staged = directory.appendingPathComponent("取证截图.app")
        let prefix = ".LinkWord-update-"
        guard directory.deletingLastPathComponent().path == installed.deletingLastPathComponent().path,
              directory.lastPathComponent.hasPrefix(prefix),
              UUID(uuidString: String(directory.lastPathComponent.dropFirst(prefix.count))) != nil,
              (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else { return }
        let workbook = arguments.count == 6 ? arguments[5] : nil
        var cleanUp = true
        defer { if cleanUp { try? FileManager.default.removeItem(at: directory) } }

        let deadline = ProcessInfo.processInfo.systemUptime + 30
        while kill(parent, 0) == 0 && ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard kill(parent, 0) != 0 && errno == ESRCH else {
            show("取证截图尚未退出，更新暂未安装。")
            return
        }

        // Do not overwrite a different version that was installed while we were waiting.
        guard let bundle = Bundle(url: installed), bundle.bundleIdentifier == "local.linkword.mac",
              bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == arguments[2] else {
            show("应用已移动或版本已变化，请重新检查更新。")
            return
        }
        guard swap(installed, staged) else {
            _ = open(installed, workbook: workbook)
            show("无法替换取证截图。请确认安装目录可写，或从 GitHub 下载后手动安装。")
            return
        }
        if !open(installed, workbook: workbook) {
            if swap(installed, staged) {
                _ = open(installed, workbook: workbook)
                show("新版无法启动，已恢复原版本。")
            } else {
                cleanUp = false
                show("新版无法启动，原版本保留在 \(staged.path)。")
            }
        }
    }

    private static func swap(_ installed: URL, _ staged: URL) -> Bool {
        renamex_np(installed.path, staged.path, UInt32(RENAME_SWAP)) == 0
    }

    private static func open(_ app: URL, workbook: String?) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-n", app.path] + (workbook.map { ["--args", "--resume-workbook", $0] } ?? [])
        do { try process.run() }
        catch { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    private static func show(_ message: String) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.activate()
        let alert = NSAlert()
        alert.messageText = "取证截图更新"
        alert.informativeText = message
        alert.runModal()
    }
}
