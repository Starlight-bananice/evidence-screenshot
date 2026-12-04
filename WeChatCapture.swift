import AppKit
import ScreenCaptureKit

enum LinkPlatform {
    case web, wechatArticle, wechatVideo, tencentStock

    init(_ url: URL?) {
        switch url?.host?.lowercased() {
        case "mp.weixin.qq.com": self = .wechatArticle
        case "channels.weixin.qq.com": self = .wechatVideo
        case "gu.qq.com": self = .tencentStock
        default: self = .web
        }
    }

    var needsWeChat: Bool { self == .wechatArticle || self == .wechatVideo }
    var weChatInstructions: String {
        switch self {
        case .wechatVideo:
            return "打开微信「搜一搜」窗口的顶部搜索栏，粘贴链接并回车。视频号在新标签打开后，请切到视频播放器画面，再返回保存。"
        default:
            return "打开微信「搜一搜」窗口的顶部搜索栏，粘贴链接并回车。文章正文出现后再返回保存。"
        }
    }
}

struct WeChatDeferred: LocalizedError {
    let errorDescription: String? = "微信待截图"
}

private struct WeChatArticleFrame {
    private static let width = 96
    private static let height = 72
    private let pixels: [UInt8]

    init(_ image: CGImage) throws {
        // Ignore the window's rounded outer corners and compare a small copy of the article area.
        let width = Self.width
        let height = Self.height
        let inset = CGRect(x: 0, y: 0, width: image.width, height: image.height).insetBy(dx: 12, dy: 8)
        guard let content = image.cropping(to: inset),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let bytes = context.data else { throw Failure("无法检查微信文章画面") }
        context.interpolationQuality = .high
        context.draw(content, in: CGRect(x: 0, y: 0, width: width, height: height))
        pixels = Array(UnsafeBufferPointer(start: bytes.assumingMemoryBound(to: UInt8.self), count: width * height))
    }

    var hasContent: Bool {
        let background = Int(pixels[Self.width * (Self.height / 2) + 4])
        return pixels.count(where: { abs(Int($0) - background) >= 24 }) >= 18
    }

    func isStable(comparedTo previous: Self) -> Bool {
        // Allow small changes such as a cursor or a status icon without accepting a large new image.
        let changed = zip(pixels, previous.pixels).count(where: { abs(Int($0.0) - Int($0.1)) >= 14 })
        return changed <= pixels.count / 100
    }
}

@MainActor
final class WeChatCapture: NSObject, SCContentSharingPickerObserver {
    static let bundleID = "com.tencent.xinWeChat"
    private let picker = SCContentSharingPicker.shared
    private var selection: CheckedContinuation<SCContentFilter, Error>?
    private var windowFilter: SCContentFilter?

    static func ownsWindow(_ identifier: String) -> Bool {
        identifier == bundleID || identifier.hasPrefix(bundleID + ".") ||
            identifier == "com.tencent.flue.WeChatAppEx" ||
            identifier.hasPrefix("com.tencent.flue.WeChatAppEx.")
    }

    func activateWeChat(includingAllWindows: Bool = false) async throws {
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).first {
            if NSApp.isActive { NSApp.yieldActivation(to: running) }
            running.activate(options: includingAllWindows ? [.activateAllWindows] : [])
            return
        }
        guard let installed = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleID) else {
            throw Failure("未找到电脑版微信。请先打开微信。")
        }
        _ = try await NSWorkspace.shared.openApplication(at: installed, configuration: .init())
    }

    func copyAndOpen(_ url: URL) async throws {
        try await activateWeChat()
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.setString(url.absoluteString, forType: .string) else {
            throw Failure("无法复制链接到剪贴板")
        }
    }

    func capture(reselect: Bool, platform: LinkPlatform) async throws -> NSImage {
        if reselect { windowFilter = nil }
        let filter = try await selectedWindow()
        do {
            if platform == .wechatVideo { try await Task.sleep(for: .seconds(1)) }
            let frame = try await rawFrame(filter)
            let toolbar = try ToolbarPixels(frame, scale: max(CGFloat(filter.pointPixelScale), 1))
            return try Self.contentImage(frame, toolbar: toolbar)
        } catch {
            windowFilter = nil
            throw error
        }
    }

    func selectedWindow() async throws -> SCContentFilter {
        if let windowFilter { return windowFilter }
        let filter = try await selectWindow()
        windowFilter = filter
        return filter
    }

    func rawFrame(_ filter: SCContentFilter) async throws -> CGImage {
        let size = filter.contentRect.size
        let scale = max(CGFloat(filter.pointPixelScale), 1)
        guard size.width >= 160, size.height >= 120 else {
            throw Failure("微信内容窗口已关闭或最小化，请重新选择。")
        }
        let configuration = SCStreamConfiguration()
        configuration.width = Int((size.width * scale).rounded())
        configuration.height = Int((size.height * scale).rounded())
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        let retryDelays: [Duration] = [.milliseconds(350), .milliseconds(900)]
        var delays = retryDelays.makeIterator()
        while true {
            try Task.checkCancellation()
            do {
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
                try Task.checkCancellation()
                return image
            } catch let error as SCStreamError where
                error.code == .internalError || error.code == .failedToStart ||
                error.code == .failedApplicationConnectionInterrupted {
                guard let delay = delays.next() else {
                    throw Failure("macOS 截取微信窗口失败，已自动重试两次。\(error.localizedDescription)")
                }
                try await Task.sleep(for: delay)
            }
        }
    }

    func settledFrame(_ filter: SCContentFilter, platform: LinkPlatform, scale: CGFloat) async throws -> CGImage {
        if platform == .wechatVideo {
            try await Task.sleep(for: .seconds(1))
            return try await rawFrame(filter)
        }
        let deadline = ContinuousClock.now + .seconds(14)
        try await Task.sleep(for: .seconds(5))
        var previous: WeChatArticleFrame?
        while ContinuousClock.now < deadline {
            let frame = try await rawFrame(filter)
            let toolbar = try ToolbarPixels(frame, scale: scale)
            let sample = try WeChatArticleFrame(Self.contentFrame(frame, toolbar: toolbar))
            if let previous, sample.hasContent, sample.isStable(comparedTo: previous) { return frame }
            previous = sample.hasContent ? sample : nil
            try await Task.sleep(for: .seconds(1))
        }
        throw WeChatAutomationPause(message: "还没确认微信文章正文加载完成。请等内容显示后手动截图。")
    }

    func resetWindow() { windowFilter = nil }

    static func contentImage(_ image: CGImage, toolbar: ToolbarPixels) throws -> NSImage {
        NSImage(cgImage: try contentFrame(image, toolbar: toolbar), size: .zero)
    }

    private static func contentFrame(_ image: CGImage, toolbar: ToolbarPixels) throws -> CGImage {
        let strip = Int((toolbar.layout.heightInPoints * toolbar.scale).rounded())
        guard image.height > strip,
              let cropped = image.cropping(to: CGRect(x: 0, y: strip, width: image.width, height: image.height - strip))
        else { throw Failure("无法截取微信窗口内容") }
        return cropped
    }

    private func selectWindow() async throws -> SCContentFilter {
        let excluded = NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier)
            .filter { !Self.ownsWindow($0) }
        var configuration = SCContentSharingPickerConfiguration()
        configuration.allowedPickerModes = [.singleWindow]
        configuration.excludedBundleIDs = Array(Set(excluded))
        picker.defaultConfiguration = configuration
        picker.add(self)
        picker.isActive = true
        defer {
            picker.remove(self)
            picker.isActive = false
        }
        return try await withCheckedThrowingContinuation { continuation in
            selection = continuation
            picker.present(using: .window)
        }
    }

    private func complete(_ result: Result<SCContentFilter, Error>) {
        let continuation = selection
        selection = nil
        continuation?.resume(with: result)
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor in self.complete(.failure(Failure("已取消选择微信窗口。"))) }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        Task { @MainActor in
            if #available(macOS 15.2, *) {
                let windows = filter.includedWindows
                let owner = windows.first?.owningApplication?.bundleIdentifier
                guard windows.count == 1, let owner, Self.ownsWindow(owner) else {
                    self.complete(.failure(Failure("请选择微信里的文章或视频内容窗口。")))
                    return
                }
            }
            self.complete(.success(filter))
        }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor in self.complete(.failure(error)) }
    }
}
