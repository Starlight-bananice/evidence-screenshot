import AppKit
import WebKit
import UniformTypeIdentifiers
import Vision

struct Record: Codable {
    let row: Int
    let platform: String
    let author: String
    let title: String
    let url: String
    var image: String?
    var keyword: String? = nil
    var status: String? = nil
    var unavailableReason: String? = nil
}

struct UnavailableLink: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private enum DeletionNotice {
    static let headings: Set<String> = [
        "此内容因违规无法查看", "此内容已被发布者删除", "此内容已被作者删除",
        "此内容已被删除", "此内容已删除", "该内容已删除", "该内容已被发布者删除", "内容已被删除",
        "内容已被作者删除", "内容已被发布者删除", "该内容不存在", "此内容不存在",
        "视频已被作者删除", "视频已被删除", "视频已删除", "该视频已被删除",
        "此视频已被删除", "该视频已删除", "视频已下架", "该视频因违规无法播放",
        "该文章已删除", "文章已被删除", "文章已被作者删除", "文章已被发布者删除",
        "根据作者隐私设置无法查看该内容", "根据作者隐私设置无法查看此内容",
        "根据作者隐私设置无法查看该视频"
    ]

    static func appears(in path: String) throws -> Bool {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.minimumTextHeight = 0.009
        request.regionOfInterest = CGRect(x: 0.18, y: 0.18, width: 0.64, height: 0.81)
        try VNImageRequestHandler(url: URL(fileURLWithPath: path)).perform([request])
        let lines = request.results ?? []
        // A deletion page shows a short, centered heading. Avoid matching a passage in an article.
        guard lines.count <= 14 else { return false }
        return lines.contains { line in
            guard abs(line.boundingBox.midX - 0.5) <= 0.13,
                  let candidate = line.topCandidates(1).first else { return false }
            return headings.contains(candidate.string.filter { !$0.isWhitespace && !$0.isPunctuation })
        }
    }
}

func site(_ value: String) -> URL? {
    guard let url = URL(string: value), let host = url.host, !host.isEmpty,
          url.user == nil, url.password == nil,
          ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
    return url
}

@MainActor
final class AddressBar: NSView {
    var address = "" { didSet { needsDisplay = true } }

    private var text: NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byCharWrapping
        return NSAttributedString(string: address.isEmpty ? "网页地址" : address, attributes: [
            .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.black, .paragraphStyle: style
        ])
    }

    func size(for width: CGFloat) -> CGFloat {
        ceil(text.boundingRect(with: NSSize(width: max(1, width - 38), height: 10000),
                               options: [.usesLineFragmentOrigin, .usesFontLeading]).height) + 14
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setFill()
        bounds.fill()
        NSColor(calibratedWhite: 0.94, alpha: 1).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 7, dy: 3), xRadius: 9, yRadius: 9).fill()
        text.draw(with: bounds.insetBy(dx: 19, dy: 7), options: [.usesLineFragmentOrigin, .usesFontLeading])
    }

}

@main
@MainActor
final class LinkWord: NSObject, NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate,
                      WKNavigationDelegate, WKUIDelegate, NSWindowDelegate, NSTextFieldDelegate {
    let browser = WKWebView()
    let chrome = Chrome()
    let wechat = WeChatCapture()
    lazy var wechatAutomation = WeChatAutomation(capture: wechat)
    let autoWeChat = NSButton(checkboxWithTitle: "微信自动截图", target: nil, action: nil)
    let chromePreview = NSImageView()
    let browserMode = NSPopUpButton()
    let queueFilter = NSPopUpButton()
    let selectionLabel = NSTextField(labelWithString: "未勾选")
    let completionLabel = NSTextField(labelWithString: "0 / 0")
    let progressBar = NSProgressIndicator()
    let emptyTitle = NSTextField(labelWithString: "从 Excel 开始")
    let emptyDetail = NSTextField(labelWithString: "导入有平台、作者、标题和链接的工作簿。")
    var emptyPreview: NSView!
    var visibleIndexes: [Int] = []
    let address = AddressBar()
    let list = NSTableView()
    let keyword = NSTextField(string: "")
    let notice = NSTextField(labelWithString: "请选择 Excel 文件。")
    let sourceLabel = NSTextField(labelWithString: "未选择文件")
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1450, height: 775),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("LinkWord-" + UUID().uuidString)
    lazy var script = (try? String(contentsOf: resource("keyword", "js"), encoding: .utf8)) ?? ""
    var rows: [Record] = []
    var removedRows: [Record] = []
    var checkedRows: Set<Int> = []
    var previewingSaved = false
    var sourceURL: URL?
    var progress: CaptureProgress?
    var activeRow: Int?
    var activeUsesChrome = true
    var articleURL: String?
    var navigation: WKNavigation?
    var navError: String?
    var responseError: String?
    var observedURL: NSKeyValueObservation?
    var task: Task<Void, Never>?
    var closingChrome = false
    var fileButton: NSButton!
    var batchButton: NSButton!
    var rerunButton: NSButton!
    var rerunCheckedButton: NSButton!
    var checkUnavailableButton: NSButton!
    var checkUndeletedButton: NSButton!
    var removeButton: NSButton!
    var undoRemoveButton: NSButton!
    var openButton: NSButton!
    var retryButton: NSButton!
    var importButton: NSButton!
    var stopButton: NSButton!
    var exportButton: NSButton!
    var exportCheckedButton: NSButton!
    var addressHeight: NSLayoutConstraint!
    let updater = AppUpdate()
    var availableUpdate: AppUpdate.Release?
    var checkingUpdate = false
    var updateButton: NSButton!

    func resource(_ name: String, _ ext: String) -> URL {
        Bundle.main.url(forResource: name, withExtension: ext)!
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        do { try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true) }
        catch { alert(error.localizedDescription) }
        buildWindow()
        observedURL = browser.observe(\.url, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                if let self, !self.activeUsesChrome, !self.previewingSaved {
                    self.address.address = self.browser.url?.absoluteString ?? ""
                    self.updateAddress()
                }
            }
        }
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.count == 3, arguments[1] == "--resume-workbook" {
            let workbook = URL(fileURLWithPath: arguments[2])
            start { try await self.loadWorkbook(workbook) }
        }
        let lastCheck = UserDefaults.standard.object(forKey: "lastSuccessfulUpdateCheck") as? Date ?? .distantPast
        if Date().timeIntervalSince(lastCheck) >= 24 * 60 * 60 {
            checkUpdates(interactive: false)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard chrome.hasSession, !closingChrome else { return .terminateNow }
        closingChrome = true
        task?.cancel()
        Task {
            await chrome.close()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        try? FileManager.default.removeItem(at: temp)
    }

    func buildWindow() {
        let appMenu = NSMenu()
        let appItem = NSMenuItem()
        appItem.submenu = appMenu
        appMenu.addItem(withTitle: "退出取证截图", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "编辑")
        editItem.submenu = edit
        for (title, action, key) in [("撤销","undo:","z"),("剪切","cut:","x"),
                                     ("复制","copy:","c"),("粘贴","paste:","v"),("全选","selectAll:","a")] {
            edit.addItem(withTitle: title, action: NSSelectorFromString(action), keyEquivalent: key)
        }
        NSApp.mainMenu = NSMenu()
        NSApp.mainMenu?.addItem(appItem)
        NSApp.mainMenu?.addItem(editItem)

        window.title = "取证截图"
        window.appearance = NSAppearance(named: .aqua)
        window.minSize = NSSize(width: 990, height: 650)
        window.delegate = self
        let content = panel(surface)
        window.contentView = content

        fileButton = button("导入 Excel", #selector(chooseFile), symbol: "tray.and.arrow.down")
        fileButton.keyEquivalent = "o"
        fileButton.keyEquivalentModifierMask = [.command]
        batchButton = button("截图未完成", #selector(runBatch), symbol: "viewfinder", primary: true)
        rerunButton = button("重跑", #selector(rerunVisible), symbol: "arrow.clockwise")
        rerunButton.toolTip = "重新截图当前列表中的链接，包括已有截图的条目。成功后用新截图替换旧截图。"
        rerunCheckedButton = button("截图勾选", #selector(runChecked))
        checkUnavailableButton = button("勾选不可用", #selector(checkUnavailable))
        checkUndeletedButton = button("勾选未删除", #selector(checkUndeleted))
        checkUndeletedButton.toolTip = "检查当前关键词的已保存截图，勾选未显示删除或失效提示的条目。"
        removeButton = button("移除", #selector(removeChecked))
        undoRemoveButton = button("恢复移除", #selector(restoreRemoved))
        openButton = button("打开网页", #selector(openSelected), symbol: "arrow.up.right.square")
        retryButton = button("截取当前页", #selector(retrySelected), symbol: "camera")
        importButton = button("补传图片", #selector(importScreenshot), symbol: "photo.badge.plus")
        stopButton = button("停止", #selector(stopBatch), symbol: "stop.fill")
        exportButton = button("导出 Word", #selector(exportWord), symbol: "square.and.arrow.up")
        exportCheckedButton = button("导出勾选", #selector(exportCheckedWord))
        exportButton.keyEquivalent = "e"
        exportButton.keyEquivalentModifierMask = [.command]

        browserMode.addItems(withTitles: ["日常 Chrome", "内置浏览器"])
        let preferences = UserDefaults.standard
        let defaultMode = chrome.isInstalled ? 0 : 1
        browserMode.selectItem(at: chrome.isInstalled ? (preferences.object(forKey: "browserMode") as? Int ?? defaultMode) : 1)
        browserMode.target = self
        browserMode.action = #selector(changeBrowser)
        browserMode.toolTip = "日常 Chrome 需要 OpenCLI Browser Bridge，可使用已有的登录状态。"
        browserMode.widthAnchor.constraint(equalToConstant: 132).isActive = true
        keyword.placeholderString = "可选，例如 芯片/研发"
        keyword.toolTip = "用 / 表示任一词，用 + 要求各组同时出现。"
        keyword.delegate = self
        keyword.font = .systemFont(ofSize: 13)
        keyword.heightAnchor.constraint(equalToConstant: 26).isActive = true
        let icon = NSImageView(image: Bundle.main.url(forResource: "AppIcon", withExtension: "icns")
            .flatMap { NSImage(contentsOf: $0) } ?? NSApp.applicationIconImage)
        icon.widthAnchor.constraint(equalToConstant: 46).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 46).isActive = true
        let title = heading("取证截图", size: 22)
        let version = NSTextField(labelWithString: "v" + AppUpdate.currentVersion)
        version.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        version.textColor = .secondaryLabelColor
        version.toolTip = "当前版本 " + AppUpdate.currentVersion
        let brand = NSStackView(views: [horizontal([title, version], gap: 8), sourceLabel])
        brand.orientation = .vertical
        brand.alignment = .leading
        brand.spacing = 2
        sourceLabel.font = .systemFont(ofSize: 11)
        sourceLabel.textColor = .secondaryLabelColor
        sourceLabel.lineBreakMode = .byTruncatingMiddle
        sourceLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 380).isActive = true
        let top = horizontal([icon, brand, NSView(), fileButton, batchButton, rerunButton, stopButton, exportButton], gap: 10)
        top.setHuggingPriority(.defaultLow, for: .horizontal)

        autoWeChat.toolTip = "自动在电脑版微信顶部打开链接。首次运行需授权和标记放大镜。"
        autoWeChat.target = self
        autoWeChat.action = #selector(changeWeChatMode)
        let controls = horizontal([heading("关键词", size: 12), keyword, heading("浏览器", size: 12), browserMode, autoWeChat], gap: 10)
        let shelf = panel(.white)
        shelf.layer?.cornerRadius = 10
        fill(controls, inside: shelf, inset: 12)

        let sidebar = panel(.white)
        sidebar.layer?.cornerRadius = 10
        let filterLabel = heading("链接列表", size: 15)
        queueFilter.addItems(withTitles: ["全部", "待截图", "已截图", "不可用", "微信待截图", "网页待截图"])
        queueFilter.target = self
        queueFilter.action = #selector(changeFilter)
        let filters = horizontal([filterLabel, NSView(), queueFilter], gap: 8)
        selectionLabel.textColor = .secondaryLabelColor
        selectionLabel.font = .systemFont(ofSize: 11)
        let rowActions = horizontal([checkUnavailableButton, checkUndeletedButton, rerunCheckedButton, removeButton], gap: 5)
        let compactActions: [NSButton] = [checkUnavailableButton, checkUndeletedButton, rerunCheckedButton,
                                          removeButton, undoRemoveButton, exportCheckedButton]
        for button in compactActions { button.controlSize = .small }
        let selectionActions = horizontal([selectionLabel, NSView(), exportCheckedButton, undoRemoveButton], gap: 8)

        for (id, name, width) in [("checked","选",34),("record","链接 / 来源",235),("status","状态",99)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = name
            column.width = CGFloat(width)
            column.resizingMask = id == "record" ? .autoresizingMask : []
            list.addTableColumn(column)
        }
        list.delegate = self
        list.dataSource = self
        list.rowHeight = 44
        list.style = .plain
        list.doubleAction = #selector(openSelected)
        list.target = self
        list.usesAlternatingRowBackgroundColors = true
        list.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        let scroll = NSScrollView()
        scroll.documentView = list
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay

        let detail = panel(.white)
        detail.layer?.cornerRadius = 10
        let previewControls = horizontal([heading("截图预览", size: 15), NSView(), openButton, retryButton, importButton], gap: 7)
        let previewWell = panel(NSColor(srgbRed: 0.959, green: 0.967, blue: 0.977, alpha: 1))
        previewWell.layer?.cornerRadius = 8
        browser.navigationDelegate = self
        browser.uiDelegate = self
        chromePreview.imageScaling = .scaleProportionallyUpOrDown
        chromePreview.imageAlignment = .alignCenter
        chromePreview.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        chromePreview.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let guideIcon = NSImageView(image: NSImage(systemSymbolName: "viewfinder", accessibilityDescription: nil)!)
        guideIcon.symbolConfiguration = .init(pointSize: 32, weight: .light)
        guideIcon.contentTintColor = accent
        emptyTitle.font = .systemFont(ofSize: 18, weight: .semibold)
        emptyDetail.textColor = .secondaryLabelColor
        let empty = NSStackView(views: [guideIcon, emptyTitle, emptyDetail])
        empty.orientation = .vertical
        empty.alignment = .centerX
        empty.spacing = 10
        emptyPreview = empty

        notice.font = .systemFont(ofSize: 11)
        notice.textColor = .secondaryLabelColor
        notice.lineBreakMode = .byTruncatingTail
        completionLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        completionLabel.textColor = accent
        progressBar.maxValue = 100
        progressBar.isIndeterminate = false
        progressBar.controlSize = .small
        progressBar.style = .bar
        progressBar.widthAnchor.constraint(equalToConstant: 94).isActive = true
        updateButton = button("检查更新", #selector(checkForUpdates))
        updateButton.controlSize = .small
        let footer = horizontal([notice, NSView(), updateButton, progressBar, completionLabel], gap: 10)
        footer.setHuggingPriority(.defaultLow, for: .horizontal)

        add([top, shelf, sidebar, detail, footer], to: content)
        add([filters, rowActions, selectionActions, scroll], to: sidebar)
        add([previewControls, address, previewWell], to: detail)
        fill(browser, inside: previewWell, inset: 0)
        fill(chromePreview, inside: previewWell, inset: 9)
        add([empty], to: previewWell)
        addressHeight = address.heightAnchor.constraint(equalToConstant: 32)
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            top.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            top.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            top.heightAnchor.constraint(equalToConstant: 48),
            shelf.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 12),
            shelf.leadingAnchor.constraint(equalTo: top.leadingAnchor),
            shelf.trailingAnchor.constraint(equalTo: top.trailingAnchor),
            shelf.heightAnchor.constraint(equalToConstant: 50),
            sidebar.topAnchor.constraint(equalTo: shelf.bottomAnchor, constant: 12),
            sidebar.leadingAnchor.constraint(equalTo: top.leadingAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: 385),
            sidebar.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -10),
            detail.topAnchor.constraint(equalTo: sidebar.topAnchor),
            detail.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: 12),
            detail.trailingAnchor.constraint(equalTo: top.trailingAnchor),
            detail.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor),
            footer.leadingAnchor.constraint(equalTo: top.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: top.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -8),
            footer.heightAnchor.constraint(equalToConstant: 20),

            filters.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 12),
            filters.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -12),
            filters.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 8),
            filters.heightAnchor.constraint(equalToConstant: 28),
            rowActions.leadingAnchor.constraint(equalTo: filters.leadingAnchor),
            rowActions.topAnchor.constraint(equalTo: filters.bottomAnchor, constant: 3),
            rowActions.heightAnchor.constraint(equalToConstant: 24),
            selectionActions.leadingAnchor.constraint(equalTo: filters.leadingAnchor),
            selectionActions.trailingAnchor.constraint(equalTo: filters.trailingAnchor),
            selectionActions.topAnchor.constraint(equalTo: rowActions.bottomAnchor, constant: 4),
            selectionActions.heightAnchor.constraint(equalToConstant: 23),
            scroll.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: selectionActions.bottomAnchor, constant: 4),
            scroll.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor, constant: -8),

            previewControls.leadingAnchor.constraint(equalTo: detail.leadingAnchor, constant: 12),
            previewControls.trailingAnchor.constraint(equalTo: detail.trailingAnchor, constant: -12),
            previewControls.topAnchor.constraint(equalTo: detail.topAnchor, constant: 8),
            previewControls.heightAnchor.constraint(equalToConstant: 30),
            address.leadingAnchor.constraint(equalTo: previewControls.leadingAnchor),
            address.trailingAnchor.constraint(equalTo: previewControls.trailingAnchor),
            address.topAnchor.constraint(equalTo: previewControls.bottomAnchor, constant: 4),
            addressHeight,
            previewWell.leadingAnchor.constraint(equalTo: previewControls.leadingAnchor),
            previewWell.trailingAnchor.constraint(equalTo: previewControls.trailingAnchor),
            previewWell.topAnchor.constraint(equalTo: address.bottomAnchor, constant: 5),
            previewWell.bottomAnchor.constraint(equalTo: detail.bottomAnchor, constant: -12),
            empty.centerXAnchor.constraint(equalTo: previewWell.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: previewWell.centerYAnchor)
        ])
        changeBrowser()
        refresh()
    }

    let accent = NSColor(srgbRed: 0.05, green: 0.36, blue: 0.33, alpha: 1)
    let surface = NSColor(srgbRed: 0.927, green: 0.944, blue: 0.959, alpha: 1)

    func panel(_ color: NSColor) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = color.cgColor
        return view
    }

    func heading(_ title: String, size: CGFloat) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: size, weight: .semibold)
        label.textColor = NSColor(srgbRed: 0.10, green: 0.17, blue: 0.24, alpha: 1)
        label.setContentHuggingPriority(.required, for: .horizontal)
        return label
    }

    func horizontal(_ views: [NSView], gap: CGFloat) -> NSStackView {
        let view = NSStackView(views: views)
        view.alignment = .centerY
        view.spacing = gap
        return view
    }

    func add(_ views: [NSView], to parent: NSView) {
        for view in views {
            view.translatesAutoresizingMaskIntoConstraints = false
            parent.addSubview(view)
        }
    }

    func fill(_ view: NSView, inside parent: NSView, inset: CGFloat) {
        add([view], to: parent)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: inset),
            view.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -inset),
            view.topAnchor.constraint(equalTo: parent.topAnchor, constant: inset),
            view.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -inset)
        ])
    }

    func button(_ title: String, _ action: Selector, symbol: String? = nil, primary: Bool = false) -> NSButton {
        let control = NSButton(title: title, target: self, action: action)
        control.bezelStyle = .rounded
        if let symbol, let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            control.image = image
            control.imagePosition = .imageLeading
        }
        if primary { control.bezelColor = accent }
        control.setContentHuggingPriority(.required, for: .horizontal)
        control.setContentCompressionResistancePriority(.required, for: .horizontal)
        return control
    }

    func updateAddress() {
        addressHeight.constant = min(180, address.size(for: address.bounds.width))
    }

    var usesChrome: Bool { browserMode.indexOfSelectedItem == 0 }

    @objc func changeBrowser() {
        UserDefaults.standard.set(browserMode.indexOfSelectedItem, forKey: "browserMode")
        activeRow = nil
        articleURL = nil
        showBrowser(useChrome: usesChrome)
        chromePreview.image = nil
        address.address = ""
        updateAddress()
        updateButtons()
    }

    func showBrowser(useChrome: Bool) {
        previewingSaved = false
        activeUsesChrome = useChrome
        browser.isHidden = useChrome
        chromePreview.isHidden = !useChrome
    }

    func windowDidResize(_ notification: Notification) { updateAddress() }
    func controlTextDidChange(_ notification: Notification) { refresh() }
    @objc func focusKeyword() { window.makeFirstResponder(keyword) }

    func numberOfRows(in tableView: NSTableView) -> Int { visibleIndexes.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard visibleIndexes.indices.contains(row) else { return nil }
        let item = rows[visibleIndexes[row]]
        if column?.identifier.rawValue == "checked" {
            let check = NSButton(checkboxWithTitle: "", target: self, action: #selector(toggleChecked(_:)))
            check.tag = item.row
            check.setAccessibilityLabel("勾选 Excel 第 \(item.row) 行")
            check.state = checkedRows.contains(item.row) ? .on : .off
            check.isEnabled = task == nil
            return check
        }
        let first = column?.identifier.rawValue == "record"
        if first {
            let headline = NSTextField(labelWithString: item.title.isEmpty ? item.url : item.title)
            headline.font = .systemFont(ofSize: 12, weight: .medium)
            headline.lineBreakMode = .byTruncatingTail
            let metadata = NSTextField(labelWithString: "\(item.row)  ·  \(item.platform)  ·  \(item.author)")
            metadata.font = .systemFont(ofSize: 10)
            metadata.textColor = .secondaryLabelColor
            metadata.lineBreakMode = .byTruncatingTail
            let cell = NSView()
            add([headline, metadata], to: cell)
            NSLayoutConstraint.activate([
                headline.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 3),
                headline.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                headline.topAnchor.constraint(equalTo: cell.topAnchor, constant: 6),
                metadata.leadingAnchor.constraint(equalTo: headline.leadingAnchor),
                metadata.trailingAnchor.constraint(equalTo: headline.trailingAnchor),
                metadata.topAnchor.constraint(equalTo: headline.bottomAnchor, constant: 2)
            ])
            cell.toolTip = item.title
            return cell
        }
        let current = matchImage(item) != nil
        let outdated = item.image != nil && !current
        let unavailable = unavailability(of: item)
        let pending = linkPlatform(item).needsWeChat ? "微信待截图" : "待处理"
        let detail = current ? item.status ?? "已截图" : (outdated ? "关键词已更改" : unavailable ?? item.status ?? pending)
        let summary: String
        if current && detail == "内置浏览器补截" { summary = "内置补截" }
        else if !current && !outdated && unavailable != nil { summary = "不可用" }
        else if detail.count > 7 { summary = "待重跑" }
        else { summary = detail }
        let label = NSTextField(labelWithString: summary)
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.textColor = current ? accent : (unavailable == nil ? .secondaryLabelColor : .systemOrange)
        label.lineBreakMode = .byTruncatingTail
        label.toolTip = detail
        return label
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateButtons()
        if task == nil { previewSelection() }
    }

    func previewSelection() {
        defer { updatePreviewPlaceholder() }
        let index = selectedIndex
        if rows.indices.contains(index), let path = rows[index].image, let image = NSImage(contentsOfFile: path) {
            previewingSaved = true
            browser.isHidden = true
            chromePreview.isHidden = false
            chromePreview.image = image
            address.address = "Excel 第 \(rows[index].row) 行 · 截图预览"
            updateAddress()
        } else if index == activeRow {
            showBrowser(useChrome: activeUsesChrome)
            chromePreview.image = nil
            address.address = activeUsesChrome ? (articleURL ?? "") : (browser.url?.absoluteString ?? "")
            updateAddress()
        } else {
            previewingSaved = false
            browser.isHidden = true
            chromePreview.isHidden = false
            chromePreview.image = nil
            address.address = ""
            updateAddress()
        }
    }

    var key: String { keyword.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }

    func matchImage(_ item: Record) -> String? {
        item.keyword == key ? item.image : nil
    }

    func unavailability(of item: Record) -> String? {
        guard site(item.url) != nil else { return "无有效网页链接" }
        return linkPlatform(item).needsWeChat ? nil : item.unavailableReason
    }

    func linkPlatform(_ item: Record) -> LinkPlatform { LinkPlatform(site(item.url)) }

    var pendingIndexes: [Int] {
        rows.indices.filter { matchImage(rows[$0]) == nil && unavailability(of: rows[$0]) == nil }
    }

    @objc func toggleChecked(_ sender: NSButton) {
        if sender.state == .on { checkedRows.insert(sender.tag) }
        else { checkedRows.remove(sender.tag) }
        updateButtons()
    }

    @objc func checkUnavailable() {
        let ids = rows.filter { unavailability(of: $0) != nil }.map(\.row)
        checkedRows.formUnion(ids)
        refresh()
        notice.stringValue = "已勾选 \(ids.count) 条失效或不支持网页打开的链接。"
    }

    @objc func checkUndeleted() {
        let candidates = rows.compactMap { item -> (row: Int, image: String)? in
            guard unavailability(of: item) == nil, let image = matchImage(item) else { return nil }
            return (item.row, image)
        }
        guard !candidates.isEmpty else { return }
        start {
            var selected = Set<Int>()
            var unreadable = 0
            for (index, item) in candidates.enumerated() {
                try Task.checkCancellation()
                self.notice.stringValue = "正在检查截图 \(index + 1)/\(candidates.count)"
                do {
                    let deleted = try await Task.detached(priority: .userInitiated) {
                        try DeletionNotice.appears(in: item.image)
                    }.value
                    if !deleted { selected.insert(item.row) }
                } catch { unreadable += 1 }
            }
            try Task.checkCancellation()
            self.checkedRows = selected
            self.refresh()
            let deleted = candidates.count - selected.count - unreadable
            var result = "已勾选 \(selected.count) 条，排除 \(deleted) 条显示删除或失效的截图。"
            if unreadable > 0 { result += "另有 \(unreadable) 张截图未能识别，可手动勾选。" }
            self.notice.stringValue = result
        }
    }

    @objc func removeChecked() {
        guard task == nil else { return }
        let selected = rows.filter { checkedRows.contains($0.row) }
        guard !selected.isEmpty else { return }
        let remaining = rows.filter { !checkedRows.contains($0.row) }
        do {
            try applyRemoval(remaining: remaining, removed: removedRows + selected)
            notice.stringValue = "已从任务和 Word 导出中移除 \(selected.count) 条。可点「恢复已移除」。"
        } catch { notice.stringValue = error.localizedDescription }
    }

    @objc func restoreRemoved() {
        guard task == nil, !removedRows.isEmpty else { return }
        let count = removedRows.count
        do {
            try applyRemoval(remaining: (rows + removedRows).sorted { $0.row < $1.row }, removed: [])
            notice.stringValue = "已恢复 \(count) 条链接。"
        } catch { notice.stringValue = error.localizedDescription }
    }

    func applyRemoval(remaining: [Record], removed: [Record]) throws {
        try progress?.save(remaining, keyword: key, removed: removed)
        list.deselectAll(nil)
        changeBrowser()
        rows = remaining
        removedRows = removed
        checkedRows.removeAll()
        refresh()
    }

    var selectedIndex: Int {
        let selected = list.selectedRow
        return visibleIndexes.indices.contains(selected) ? visibleIndexes[selected] : -1
    }

    func selectIndex(_ index: Int) {
        guard let row = visibleIndexes.firstIndex(of: index) else { return }
        list.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        list.scrollRowToVisible(row)
    }

    @objc func changeFilter() {
        refresh()
        previewSelection()
    }

    func refresh() {
        let selection = selectedIndex
        switch queueFilter.indexOfSelectedItem {
        case 1: visibleIndexes = pendingIndexes
        case 2: visibleIndexes = rows.indices.filter { matchImage(rows[$0]) != nil }
        case 3: visibleIndexes = rows.indices.filter { unavailability(of: rows[$0]) != nil }
        case 4: visibleIndexes = pendingIndexes.filter { linkPlatform(rows[$0]).needsWeChat }
        case 5: visibleIndexes = pendingIndexes.filter { !linkPlatform(rows[$0]).needsWeChat }
        default: visibleIndexes = Array(rows.indices)
        }
        list.reloadData()
        if visibleIndexes.indices.contains(list.selectedRow), selectedIndex != selection {
            list.deselectAll(nil)
        }
        if rows.indices.contains(selection), selectedIndex != selection { selectIndex(selection) }
        updateButtons()
        let count = rows.filter { matchImage($0) != nil }.count
        if let sourceURL { sourceLabel.stringValue = sourceURL.lastPathComponent }
        completionLabel.stringValue = "已截图 \(count) / \(rows.count)"
        progressBar.doubleValue = rows.isEmpty ? 0 : Double(count) / Double(rows.count) * 100
        updatePreviewPlaceholder()
    }

    func updatePreviewPlaceholder() {
        emptyPreview?.isHidden = !browser.isHidden || chromePreview.image != nil
        emptyTitle.stringValue = sourceURL == nil ? "从 Excel 开始" : "选择条目查看截图"
        emptyDetail.stringValue = sourceURL == nil
            ? "导入有平台、作者、标题和链接的工作簿。"
            : "待截图的条目可点击上方「截图未完成」。"
    }

    func updateButtons() {
        selectionLabel.stringValue = checkedRows.isEmpty ? "未勾选" : "已勾选 \(checkedRows.count) 条"
        let idle = task == nil
        updateButton.isEnabled = idle && !checkingUpdate
        fileButton.isEnabled = idle
        keyword.isEnabled = idle
        browserMode.isEnabled = idle
        if #available(macOS 15.2, *) { autoWeChat.isEnabled = idle }
        else { autoWeChat.isEnabled = false }
        queueFilter.isEnabled = idle
        batchButton.isEnabled = idle && visibleIndexes.contains {
            rows.indices.contains($0) && matchImage(rows[$0]) == nil && unavailability(of: rows[$0]) == nil
        }
        batchButton.title = "截图未完成"
        rerunButton.isEnabled = idle && !rerunnableIndexes.isEmpty
        rerunCheckedButton.isEnabled = idle && !checkedRows.isEmpty
        checkUnavailableButton.isEnabled = idle && rows.contains { unavailability(of: $0) != nil }
        checkUndeletedButton.isEnabled = idle && rows.contains { matchImage($0) != nil && unavailability(of: $0) == nil }
        removeButton.isEnabled = idle && !checkedRows.isEmpty
        removeButton.title = "移除"
        undoRemoveButton.isEnabled = idle && !removedRows.isEmpty
        undoRemoveButton.title = removedRows.isEmpty ? "恢复移除" : "恢复移除（\(removedRows.count)）"
        openButton.isEnabled = idle && rows.indices.contains(selectedIndex)
        let selectedIsWeChat = rows.indices.contains(selectedIndex) && linkPlatform(rows[selectedIndex]).needsWeChat
        openButton.title = selectedIsWeChat ? "微信取证" : "打开网页"
        retryButton.isEnabled = idle && !selectedIsWeChat && activeRow != nil && activeRow == selectedIndex
        importButton.isEnabled = idle && rows.indices.contains(selectedIndex)
        exportButton.isEnabled = idle && !rows.isEmpty
        exportCheckedButton.isEnabled = idle && !checkedRows.isEmpty
        stopButton.isEnabled = !idle
    }

    func alert(_ message: String) {
        let dialog = NSAlert()
        dialog.messageText = message
        dialog.beginSheetModal(for: window)
    }

    @objc func checkForUpdates() {
        guard task == nil, window.attachedSheet == nil else { return }
        if let availableUpdate {
            Task { await offerUpdate(availableUpdate) }
        } else {
            checkUpdates(interactive: true)
        }
    }

    private func checkUpdates(interactive: Bool) {
        guard !checkingUpdate else { return }
        checkingUpdate = true
        if interactive { updateButton.title = "正在检查" }
        updateButtons()
        Task {
            defer {
                checkingUpdate = false
                updateButton.title = availableUpdate.map { "更新到 v\($0.version)" } ?? "检查更新"
                updateButtons()
            }
            do {
                availableUpdate = try await updater.latest()
                // Keep checking on next launch until the available update has been installed.
                if availableUpdate == nil {
                    UserDefaults.standard.set(Date(), forKey: "lastSuccessfulUpdateCheck")
                }
                if interactive, task == nil, window.attachedSheet == nil {
                    if let availableUpdate {
                        await offerUpdate(availableUpdate)
                    } else {
                        alert("暂无可用更新，当前版本 v" + AppUpdate.currentVersion)
                    }
                }
            } catch {
                if interactive, window.attachedSheet == nil {
                    let dialog = NSAlert()
                    dialog.messageText = "无法检查更新"
                    dialog.informativeText = error.localizedDescription
                    dialog.addButton(withTitle: "打开 GitHub 发布页")
                    dialog.addButton(withTitle: "关闭")
                    if await dialog.beginSheetModal(for: window) == .alertFirstButtonReturn {
                        NSWorkspace.shared.open(AppUpdate.releasesURL)
                    }
                }
            }
        }
    }

    private func offerUpdate(_ release: AppUpdate.Release) async {
        guard task == nil, window.attachedSheet == nil else { return }
        let dialog = NSAlert()
        dialog.messageText = "取证截图 v\(release.version) 可用"
        dialog.informativeText = "从 GitHub 下载并安装后，应用将重新启动。已保存的工作簿进度可以继续使用。"
        dialog.addButton(withTitle: "下载并安装")
        dialog.addButton(withTitle: "稍后")
        dialog.addButton(withTitle: "打开 GitHub 发布页")
        switch await dialog.beginSheetModal(for: window) {
        case .alertFirstButtonReturn:
            start {
                self.notice.stringValue = "正在下载和校验 v\(release.version)…"
                let installed = Bundle.main.bundleURL.resolvingSymlinksInPath()
                let directory = try await self.updater.download(release, replacing: installed)
                do {
                    try Task.checkCancellation()
                    try self.updater.install(from: directory, replacing: installed, resumeWorkbook: self.sourceURL)
                } catch {
                    try? FileManager.default.removeItem(at: directory)
                    throw error
                }
                NSApp.terminate(nil)
            }
        case .alertThirdButtonReturn:
            NSWorkspace.shared.open(AppUpdate.releasesURL)
        default:
            break
        }
    }

    func office(_ arguments: [String]) async throws -> Data {
        guard let officeTool = Bundle.main.resourceURL?.appendingPathComponent("Office/evidence-office"),
              FileManager.default.isExecutableFile(atPath: officeTool.path) else {
            throw Failure("找不到随应用附带的 Excel / Word 组件，请重新解压发布包。")
        }
        return try await Command.run(officeTool, arguments, timeout: .seconds(180), cancellable: true)
    }

    @objc func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "xlsx")!]
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let path = panel.url else { return }
            self.start { try await self.loadWorkbook(path) }
        }
    }

    func loadWorkbook(_ path: URL) async throws {
        let file = try await office(["read", path.path])
        var loaded = try JSONDecoder().decode([Record].self, from: file)
        let progress = CaptureProgress(workbook: path)
        let restored = try progress.restore(into: &loaded)
        rows = loaded
        removedRows = restored?.removed ?? []
        checkedRows.removeAll()
        queueFilter.selectItem(at: 0)
        sourceURL = path
        self.progress = progress
        if let restored {
            keyword.stringValue = restored.keyword
        } else {
            keyword.stringValue = ""
        }
        browser.stopLoading()
        changeBrowser()
        list.deselectAll(nil)
        refresh()
        if let restored, restored.count > 0 {
            if let pending = pendingIndexes.first {
                selectIndex(pending)
            }
            notice.stringValue = "已恢复 \(restored.count) 张截图。「截图未完成」会处理待截图的网页。"
        } else {
            notice.stringValue = "输入关键词后可批量截图。也可以先选择一条链接查看。"
        }
    }

    func start(_ work: @escaping @MainActor () async throws -> Void) {
        guard task == nil else { return }
        task = Task {
            defer { task = nil; refresh() }
            do { try await work() }
            catch is CancellationError { notice.stringValue = "已停止。已完成的截图可以继续使用。" }
            catch { notice.stringValue = error.localizedDescription }
        }
        refresh()
    }

    func groups() throws -> [[String]] {
        if key.isEmpty { return [] }
        let parsed = key.split(separator: "+", omittingEmptySubsequences: false).map { group in
            group.split(separator: "/", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        guard !parsed.isEmpty, parsed.allSatisfy({ !$0.isEmpty && $0.allSatisfy({ !$0.isEmpty }) }) else {
            throw Failure("请填写关键词。斜杠和加号的两边都需要有词。")
        }
        return parsed
    }

    @objc func runBatch() {
        runCapture(visibleIndexes.filter { matchImage(rows[$0]) == nil && unavailability(of: rows[$0]) == nil })
    }

    private var rerunnableIndexes: [Int] {
        visibleIndexes.filter { rows.indices.contains($0) && site(rows[$0].url) != nil }
    }

    @objc func rerunVisible() {
        runCapture(rerunnableIndexes)
    }

    @objc func runChecked() {
        runCapture(rows.indices.filter { checkedRows.contains(rows[$0].row) })
    }

    @objc func changeWeChatMode() {
        wechatAutomation.reset()
        if autoWeChat.state == .on {
            notice.stringValue = "下次截图微信链接时，会引导你选择内容窗口和标记顶部放大镜。"
        }
    }

    func runCapture(_ pending: [Int]) {
        guard !pending.isEmpty else { return }
        start {
            let hasKeywordPages = pending.contains { self.linkPlatform(self.rows[$0]) == .web }
            let query = hasKeywordPages ? try self.groups() : []
            var failed = 0
            var unavailable = 0
            for (offset, index) in pending.enumerated() {
                try Task.checkCancellation()
                self.selectIndex(index)
                self.notice.stringValue = "处理中 \(offset + 1)/\(pending.count)"
                self.refresh()
                do {
                    try await self.captureBatchRow(index, groups: query)
                } catch is CancellationError { throw CancellationError() }
                catch {
                    let reason = (error as? UnavailableLink)?.errorDescription
                    if reason != nil { unavailable += 1 }
                    else { failed += 1 }
                    if self.rows[index].image == nil { self.rows[index].status = error.localizedDescription }
                    self.rows[index].unavailableReason = reason
                    try self.progress?.save(self.rows, keyword: self.key, removed: self.removedRows)
                    if error is WeChatAutomationPause {
                        NSApp.activate()
                        throw error
                    }
                    if error is ChromeUnavailable {
                        let count = self.rows.filter { self.matchImage($0) != nil }.count
                        throw Failure("Chrome 连接尚未恢复，已保存 \(count) 张。打开 Chrome 后点「截图未完成」可继续。")
                    }
                }
                self.refresh()
            }
            let missing = self.pendingIndexes.count
            var result = ["处理结束。"]
            if unavailable > 0 { result.append("已跳过 \(unavailable) 条不可用链接。") }
            if failed > 0 { result.append("本次有 \(failed) 条未成功。") }
            result.append(missing == 0 ? "可以导出 Word。" : "还有 \(missing) 条可重新尝试。")
            self.notice.stringValue = result.joined()
        }
    }

    func captureBatchRow(_ index: Int, groups: [[String]]) async throws {
        let platform = linkPlatform(rows[index])
        if platform.needsWeChat {
            try await captureWeChatRow(index, platform: platform)
            return
        }
        let query = platform == .tencentStock ? [] : groups
        do {
            try await load(index)
            try await capture(index, groups: query)
        } catch let previous where usesChrome && (previous is ChromeSessionInterrupted || previous is ChromeUnavailable) {
            notice.stringValue = "第 \(rows[index].row) 行的 Chrome 会话中断，正在重连"
            try await chrome.reconnect(after: previous)
            do {
                try await load(index)
                try await capture(index, groups: query)
            } catch is ChromeSessionInterrupted {
                await chrome.close()
                try Task.checkCancellation()
                try await load(index, viaChrome: false)
                try await capture(index, groups: query, status: "内置浏览器补截")
            }
        }
    }

    @objc func openSelected() {
        let index = selectedIndex
        guard rows.indices.contains(index) else { return }
        start {
            let platform = self.linkPlatform(self.rows[index])
            if platform.needsWeChat {
                try await self.captureWeChatRow(index, platform: platform)
                self.previewSelection()
                return
            }
            do {
                try await self.load(index)
            } catch let error as ChromeSessionInterrupted {
                try await self.reopenChromeRow(index, after: error)
            }
            self.notice.stringValue = self.activeUsesChrome
                ? "可在 Chrome 的取证标签上完成登录或验证，再回来点「截取当前页」。"
                : "可在右侧展开正文或登录，再点「截取当前页」。"
        }
    }

    @objc func retrySelected() {
        let index = selectedIndex
        guard index == activeRow else { return }
        start {
            self.showBrowser(useChrome: self.activeUsesChrome)
            let query = self.linkPlatform(self.rows[index]) == .tencentStock ? [] : try self.groups()
            if !self.activeUsesChrome { try await self.waitForPage() }
            do {
                try await self.capture(index, groups: query, allowCurrent: true)
            } catch let error as ChromeSessionInterrupted {
                try await self.reopenChromeRow(index, after: error)
                self.notice.stringValue = "已在 Chrome 重新打开本条链接。请确认画面后，再点「截取当前页」。"
                return
            } catch {
                if !(error is CancellationError), self.rows[index].image == nil {
                    self.rows[index].status = error.localizedDescription
                }
                throw error
            }
            self.notice.stringValue = "第 \(self.rows[index].row) 行截图已保存。\(self.rows[index].status ?? "")"
        }
    }

    private func reopenChromeRow(_ index: Int, after error: ChromeSessionInterrupted) async throws {
        notice.stringValue = "第 \(rows[index].row) 行的 Chrome 标签已失效，正在重新打开。"
        try await chrome.reconnect(after: error)
        try await load(index, viaChrome: true)
    }

    @objc func stopBatch() {
        task?.cancel()
        browser.stopLoading()
    }

    func captureWeChatRow(_ index: Int, platform: LinkPlatform) async throws {
        guard autoWeChat.state == .on else {
            try await captureInWeChat(index, platform: platform)
            return
        }
        activeRow = nil
        let item = rows[index]
        guard let url = site(item.url) else { throw UnavailableLink("无有效网页链接") }
        do {
            try await wechatAutomation.prepare(in: window)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            wechatAutomation.reset()
            throw WeChatAutomationPause(message: error.localizedDescription)
        }
        let captured: WeChatAutomation.Capture
        do {
            captured = try await wechatAutomation.screenshot(url: url, platform: platform)
        } catch let unavailable as UnavailableLink {
            throw unavailable
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            NSApp.activate()
            let sheet = NSAlert()
            sheet.messageText = "微信自动截图暂停 · 第 \(item.row) 行"
            sheet.informativeText = error.localizedDescription
            sheet.addButton(withTitle: "手动处理本条")
            sheet.addButton(withTitle: "跳过本条")
            sheet.addButton(withTitle: "结束批次").keyEquivalent = "\u{1b}"
            let choice = await sheet.beginSheetModal(for: window)
            switch choice {
            case .alertFirstButtonReturn:
                try await captureInWeChat(index, platform: platform)
                return
            case .alertSecondButtonReturn:
                throw WeChatDeferred()
            default:
                throw CancellationError()
            }
        }
        try Task.checkCancellation()
        try storeWeChatImage(captured.image, for: index)
        do {
            try await captured.closeTabs()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            NSApp.activate()
            throw WeChatAutomationPause(message: "第 \(item.row) 行截图已保存。\(error.localizedDescription) 请关掉本条标签后点「截图未完成」。")
        }
        notice.stringValue = "第 \(item.row) 行微信截图已保存。"
    }

    func captureInWeChat(_ index: Int, platform: LinkPlatform) async throws {
        let item = rows[index]
        guard let url = site(item.url) else { throw UnavailableLink("无有效网页链接") }
        activeRow = nil
        var clipboardVersion = NSPasteboard.general.changeCount
        var copied = false
        var feedback = ""
        while true {
            try Task.checkCancellation()
            let sheet = NSAlert()
            sheet.messageText = "微信取证 · Excel 第 \(item.row) 行"
            sheet.informativeText = [item.title, platform.weChatInstructions,
                "如果微信要求登录或验证，请完成后再截图。", feedback]
                .filter { !$0.isEmpty }.joined(separator: "\n\n")
            sheet.addButton(withTitle: copied ? "保存微信截图" : "复制链接并切到微信")
            sheet.addButton(withTitle: copied ? "重新复制并切到微信" : "已打开内容，直接截图")
            sheet.addButton(withTitle: "从剪贴板保存图片")
            sheet.addButton(withTitle: "跳过本条")
            sheet.addButton(withTitle: "停止").keyEquivalent = "\u{1b}"
            let reselect = NSButton(checkboxWithTitle: "重新选择微信内容窗口", target: nil, action: nil)
            reselect.frame.size = reselect.fittingSize
            sheet.accessoryView = reselect
            let choice = await sheet.beginSheetModal(for: window)
            if choice.rawValue == NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + 4
                || choice == .cancel || choice == .abort {
                throw CancellationError()
            }
            if choice.rawValue == NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + 3 {
                throw WeChatDeferred()
            }
            do {
                if (choice == .alertFirstButtonReturn && !copied) || (choice == .alertSecondButtonReturn && copied) {
                    try await wechat.copyAndOpen(url)
                    clipboardVersion = NSPasteboard.general.changeCount
                    copied = true
                    feedback = "链接已复制。请在微信打开本条内容，再返回这个窗口。"
                    continue
                }
                let image: NSImage
                if choice == .alertThirdButtonReturn {
                    let clipboard = NSPasteboard.general
                    guard clipboard.changeCount != clipboardVersion,
                          let photo = clipboard.readObjects(forClasses: [NSImage.self])?.first as? NSImage else {
                        feedback = "剪贴板里还没有本条的新截图。可用 Control + Shift + Command + 4 截取微信内容区域，再点「从剪贴板保存图片」。"
                        continue
                    }
                    image = photo
                } else {
                    image = try await wechat.capture(reselect: reselect.state == .on, platform: platform)
                }
                try storeWeChatImage(image, for: index)
                notice.stringValue = "第 \(item.row) 行微信截图已保存。"
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                feedback = error.localizedDescription
            }
        }
    }

    func storeWeChatImage(_ page: NSImage, for index: Int) throws {
        try savePage(page, for: index, status: "微信截图")
    }

    func load(_ index: Int, viaChrome: Bool? = nil) async throws {
        defer { updatePreviewPlaceholder() }
        activeRow = nil
        articleURL = nil
        guard let url = site(rows[index].url) else { throw UnavailableLink("无有效网页链接") }
        showBrowser(useChrome: viaChrome ?? usesChrome)
        activeRow = index
        notice.stringValue = "正在打开第 \(rows[index].row) 行 · \(rows[index].platform)"
        if activeUsesChrome {
            chromePreview.image = nil
            address.address = ""
            let loadedAddress = try await chrome.open(url)
            try await Task.sleep(for: .milliseconds(450))
            let current = try await chrome.evaluate("({url: location.href})")
            articleURL = current["url"] as? String ?? loadedAddress
            address.address = articleURL ?? loadedAddress
            updateAddress()
            return
        }
        navError = nil
        responseError = nil
        navigation = browser.load(URLRequest(url: url, timeoutInterval: 14))
        try await waitForPage()
        articleURL = browser.url?.absoluteString
    }

    func waitForPage() async throws {
        let deadline = ContinuousClock.now + .seconds(16)
        try await Task.sleep(for: .milliseconds(320))
        while browser.isLoading && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(200))
        }
        if browser.isLoading {
            browser.stopLoading()
            throw Failure("网页加载超时")
        }
        if let problem = navError { throw Failure(problem) }
        guard let url = browser.url, site(url.absoluteString) != nil else { throw Failure("网页未能打开") }
    }

    func capture(_ index: Int, groups: [[String]], allowCurrent: Bool = false, status: String? = nil) async throws {
        guard !script.isEmpty else { throw Failure("找不到关键词查找脚本") }
        let shot: BrowserShot
        let page: NSImage
        notice.stringValue = groups.isEmpty
            ? "正在等待第 \(rows[index].row) 行网页加载"
            : "正在查找第 \(rows[index].row) 行标题和正文中的关键词"
        if activeUsesChrome {
            (shot, page) = try await captureChrome(groups, allowCurrent: allowCurrent)
            chromePreview.image = page
        } else {
            (shot, page) = try await captureWebKit(groups, allowCurrent: allowCurrent, automaticFallback: status != nil)
        }
        address.address = shot.url
        updateAddress()
        try savePage(page, for: index, status: status ?? (shot.matched ? nil : "基础截图"))
    }

    func savePage(_ page: NSImage, for index: Int, status: String?) throws {
        let path = try nextImageURL()
        guard let pixels = page.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let png = NSBitmapImageRep(cgImage: pixels).representation(using: .png, properties: [:]) else {
            throw Failure("无法保存截图")
        }
        try png.write(to: path, options: .atomic)
        try registerImage(path, for: index, status: status)
    }

    func nextImageURL() throws -> URL {
        if let progress { return try progress.makeImageURL() }
        return temp.appendingPathComponent(UUID().uuidString + ".png")
    }

    func registerImage(_ image: URL, for index: Int, status: String?) throws {
        let previous = rows[index]
        rows[index].image = image.path
        rows[index].keyword = key
        rows[index].status = status
        rows[index].unavailableReason = nil
        do {
            try progress?.save(rows, keyword: key, removed: removedRows)
        } catch {
            rows[index] = previous
            try? FileManager.default.removeItem(at: image)
            throw Failure("无法保存截图进度。\(error.localizedDescription)")
        }
        if let path = previous.image { try? FileManager.default.removeItem(atPath: path) }
    }

    func checkAddress(_ url: String?, allowCurrent: Bool) throws {
        func withoutFragment(_ value: String?) -> String? {
            value.map { String($0.prefix { $0 != "#" }) }
        }
        guard let url, site(url) != nil else { throw Failure("当前页面没有可截图的网址") }
        if !allowCurrent && withoutFragment(url) != withoutFragment(articleURL) {
            throw Failure("网页地址刚发生变化，可以在当前页重试")
        }
    }

    func captureWebKit(_ groups: [[String]], allowCurrent: Bool, automaticFallback: Bool) async throws -> (BrowserShot, NSImage) {
        try checkAddress(browser.url?.absoluteString, allowCurrent: allowCurrent)
        if responseError == "网页返回 HTTP 404" || responseError == "网页返回 HTTP 410" {
            throw UnavailableLink("网页已失效（404/410）")
        }
        let query = responseError == nil ? groups : []
        func read(_ phase: String) async throws -> BrowserShot {
            let result = try await browser.callAsyncJavaScript(script, arguments: ["groups": query, "phase": phase],
                in: nil, contentWorld: .page) as? [String: Any]
            return try BrowserShot(dictionary: result ?? [:])
        }
        do {
            let shot = try await prepareShot(query, read: read)
            try checkAddress(shot.url, allowCurrent: allowCurrent)
            if shot.pageMissing || responseError == "网页返回 HTTP 404" || responseError == "网页返回 HTTP 410" {
                throw UnavailableLink("网页已失效（404/410）")
            }
            if automaticFallback && shot.accessBlocked { throw Failure("内置浏览器需登录或验证，待补截图") }
            let config = WKSnapshotConfiguration()
            config.rect = browser.bounds
            config.afterScreenUpdates = true
            let image = try await browser.takeSnapshot(configuration: config)
            let after = try await read("finish")
            try Task.checkCancellation()
            try shot.checkSameViewport(after)
            if automaticFallback && after.accessBlocked { throw Failure("内置浏览器需登录或验证，待补截图") }
            return (shot, try redactAccounts(in: image, before: shot, after: after))
        } catch {
            _ = try? await read("finish")
            throw error
        }
    }

    func captureChrome(_ groups: [[String]], allowCurrent: Bool) async throws -> (BrowserShot, NSImage) {
        let encoded = try JSONEncoder().encode(groups)
        let args = String(decoding: encoded, as: UTF8.self)
        func read(_ phase: String) async throws -> BrowserShot {
            let expression = "(async (groups, phase) => { \n" + script + "\n })(\(args), '\(phase)')"
            return try await BrowserShot(dictionary: chrome.evaluate(expression))
        }
        let raw = temp.appendingPathComponent("chrome-viewport.png")
        defer { try? FileManager.default.removeItem(at: raw) }
        do {
            let shot = try await prepareShot(groups, read: read)
            try checkAddress(shot.url, allowCurrent: allowCurrent)
            if shot.pageMissing { throw UnavailableLink("网页已失效（404/410）") }
            try await chrome.snapshot(to: raw)
            let after = try await read("finish")
            try shot.checkSameViewport(after)
            guard let bitmap = NSBitmapImageRep(data: try Data(contentsOf: raw)), let viewport = bitmap.cgImage else {
                throw Failure("Chrome 未返回可用的网页截图")
            }
            let image = NSImage(cgImage: viewport, size: .zero)
            return (shot, try redactAccounts(in: image, before: shot, after: after))
        } catch {
            _ = try? await read("finish")
            throw error
        }
    }

    func prepareShot(_ groups: [[String]], read: (String) async throws -> BrowserShot) async throws -> BrowserShot {
        let ready = try await read("ready")
        guard ready.contentReady || ready.pageMissing else {
            throw Failure("网页正文或可见图片还未加载完成，可在当前页重试。")
        }
        var shot = try await read("prepare")
        guard !groups.isEmpty, !shot.pageMissing else { return shot }
        if !shot.matched {
            try await Task.sleep(for: .milliseconds(500))
            shot = try await read("prepare")
        }
        let settled = try await read("settle")
        guard settled.contentReady || settled.pageMissing else {
            throw Failure("网页当前位置的内容还未加载完成，可在当前页重试。")
        }
        try shot.checkSameViewport(settled)
        return shot
    }

    func redactAccounts(in page: NSImage, before: BrowserShot, after: BrowserShot) throws -> NSImage {
        let rects = before.redactions + after.redactions
        guard !rects.isEmpty else { return page }
        guard let pixels = page.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let canvas = CGContext(data: nil, width: pixels.width, height: pixels.height, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw Failure("无法在截图上遮挡账号信息")
        }
        let bounds = CGRect(x: 0, y: 0, width: pixels.width, height: pixels.height)
        let scaleX = bounds.width / before.width
        let scaleY = bounds.height / before.viewportHeight
        canvas.draw(pixels, in: bounds)
        canvas.setFillColor(gray: 0.90, alpha: 1)
        for rect in rects {
            let target = NSRect(x: rect.minX * scaleX, y: bounds.height - rect.maxY * scaleY,
                                width: rect.width * scaleX, height: rect.height * scaleY)
            canvas.fill(target.integral.intersection(bounds))
        }
        guard let redacted = canvas.makeImage() else { throw Failure("无法保存已遮挡的截图") }
        return NSImage(cgImage: redacted, size: .zero)
    }

    @objc func importScreenshot() {
        let index = selectedIndex
        guard rows.indices.contains(index) else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg]
        panel.message = "请选择第 \(rows[index].row) 行的内容截图。"
        panel.beginSheetModal(for: window) { reply in
            guard reply == .OK, let input = panel.url else { return }
            self.start {
                guard let bitmap = NSBitmapImageRep(data: try Data(contentsOf: input)),
                      let png = bitmap.representation(using: .png, properties: [:]) else {
                    throw Failure("无法读取这张截图")
                }
                let output = try self.nextImageURL()
                try png.write(to: output, options: .atomic)
                try self.registerImage(output, for: index, status: "已补图")
                self.notice.stringValue = "已为第 \(self.rows[index].row) 行补入截图。"
            }
        }
    }

    @objc func exportWord() {
        saveWord(rows, suffix: "")
    }

    @objc func exportCheckedWord() {
        saveWord(rows.filter { checkedRows.contains($0.row) }, suffix: "-勾选")
    }

    private func saveWord(_ selection: [Record], suffix: String) {
        guard !selection.isEmpty else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "docx")!]
        panel.nameFieldStringValue = (sourceURL?.deletingPathExtension().lastPathComponent ?? "链接截图") + suffix + ".docx"
        let count = selection.filter { matchImage($0) == nil }.count
        if count > 0 { panel.message = "有 \(count) 条缺少当前关键词的截图，导出时图片位置留空。" }
        panel.beginSheetModal(for: window) { reply in
            guard reply == .OK, let output = panel.url else { return }
            self.start {
                let manifest = self.temp.appendingPathComponent("export.json")
                var records = selection
                for index in records.indices { records[index].image = self.matchImage(records[index]) }
                try JSONEncoder().encode(records).write(to: manifest, options: .atomic)
                let template = self.resource("版式", "docx").path
                _ = try await self.office(["export", template, manifest.path, output.path])
                self.notice.stringValue = "已导出 \(output.lastPathComponent)"
                NSWorkspace.shared.activateFileViewerSelecting([output])
            }
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        self.navigation = navigation
        navError = nil
        responseError = nil
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if navigation === self.navigation { navError = "网页未打开 · " + error.localizedDescription }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if navigation === self.navigation { navError = "网页加载失败 · " + error.localizedDescription }
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if response.isForMainFrame, let http = response.response as? HTTPURLResponse, http.statusCode >= 400 {
            responseError = "网页返回 HTTP \(http.statusCode)"
        }
        decisionHandler(response.canShowMIMEType ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let requestURL = action.request.url?.absoluteString ?? ""
        if task != nil && action.navigationType == .linkActivated {
            decisionHandler(.cancel)
        } else if action.targetFrame?.isMainFrame == true, requestURL != "about:blank", site(requestURL) == nil {
            decisionHandler(.cancel)
        } else {
            decisionHandler(.allow)
        }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url, site(url.absoluteString) != nil { webView.load(action.request) }
        return nil
    }

    static func main() {
        let app = NSApplication.shared
        let delegate = LinkWord()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }
}
