import AppKit
import WebKit
import UniformTypeIdentifiers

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

    func image() -> NSImage? {
        guard let rep = bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
        cacheDisplay(in: bounds, to: rep)
        let image = NSImage(size: bounds.size)
        image.addRepresentation(rep)
        return image
    }
}

@main
@MainActor
final class LinkWord: NSObject, NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate,
                      WKNavigationDelegate, WKUIDelegate, NSWindowDelegate, NSTextFieldDelegate {
    let browser = WKWebView()
    let chrome = Chrome()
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
    var rerunCheckedButton: NSButton!
    var checkUnavailableButton: NSButton!
    var removeButton: NSButton!
    var undoRemoveButton: NSButton!
    var openButton: NSButton!
    var retryButton: NSButton!
    var importButton: NSButton!
    var stopButton: NSButton!
    var exportButton: NSButton!
    var addressHeight: NSLayoutConstraint!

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
        rerunCheckedButton = button("截图勾选", #selector(runChecked))
        checkUnavailableButton = button("勾选不可用", #selector(checkUnavailable))
        removeButton = button("移除", #selector(removeChecked))
        undoRemoveButton = button("恢复移除", #selector(restoreRemoved))
        openButton = button("打开网页", #selector(openSelected), symbol: "arrow.up.right.square")
        retryButton = button("截取当前页", #selector(retrySelected), symbol: "camera")
        importButton = button("补传图片", #selector(importScreenshot), symbol: "photo.badge.plus")
        stopButton = button("停止", #selector(stopBatch), symbol: "stop.fill")
        exportButton = button("导出 Word", #selector(exportWord), symbol: "square.and.arrow.up")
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
        let brand = NSStackView(views: [title, sourceLabel])
        brand.orientation = .vertical
        brand.alignment = .leading
        brand.spacing = 2
        sourceLabel.font = .systemFont(ofSize: 11)
        sourceLabel.textColor = .secondaryLabelColor
        sourceLabel.lineBreakMode = .byTruncatingMiddle
        sourceLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 380).isActive = true
        let top = horizontal([icon, brand, NSView(), fileButton, batchButton, stopButton, exportButton], gap: 10)
        top.setHuggingPriority(.defaultLow, for: .horizontal)

        let controls = horizontal([heading("关键词", size: 12), keyword, heading("浏览器", size: 12), browserMode], gap: 10)
        let shelf = panel(.white)
        shelf.layer?.cornerRadius = 10
        fill(controls, inside: shelf, inset: 12)

        let sidebar = panel(.white)
        sidebar.layer?.cornerRadius = 10
        let filterLabel = heading("链接列表", size: 15)
        queueFilter.addItems(withTitles: ["全部", "待截图", "已截图", "不可用"])
        queueFilter.target = self
        queueFilter.action = #selector(changeFilter)
        let filters = horizontal([filterLabel, NSView(), queueFilter], gap: 8)
        selectionLabel.textColor = .secondaryLabelColor
        selectionLabel.font = .systemFont(ofSize: 11)
        let rowActions = horizontal([checkUnavailableButton, rerunCheckedButton, removeButton], gap: 5)
        let compactActions: [NSButton] = [checkUnavailableButton, rerunCheckedButton, removeButton, undoRemoveButton]
        for button in compactActions { button.controlSize = .small }
        let selectionActions = horizontal([selectionLabel, NSView(), undoRemoveButton], gap: 8)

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
        let footer = horizontal([notice, NSView(), progressBar, completionLabel], gap: 10)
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
        let detail = current ? item.status ?? "已截图" : (outdated ? "关键词已更改" : unavailable ?? item.status ?? "待处理")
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
        guard let url = site(item.url) else { return "无有效网页链接" }
        if url.host == "channels.weixin.qq.com" && url.path == "/mobile/commonFinderJsApi.html" {
            return "视频号需在微信打开"
        }
        return item.unavailableReason
    }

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
        fileButton.isEnabled = idle
        keyword.isEnabled = idle
        browserMode.isEnabled = idle
        queueFilter.isEnabled = idle
        batchButton.isEnabled = idle && !pendingIndexes.isEmpty
        batchButton.title = "截图未完成"
        rerunCheckedButton.isEnabled = idle && !checkedRows.isEmpty
        checkUnavailableButton.isEnabled = idle && rows.contains { unavailability(of: $0) != nil }
        removeButton.isEnabled = idle && !checkedRows.isEmpty
        removeButton.title = "移除"
        undoRemoveButton.isEnabled = idle && !removedRows.isEmpty
        undoRemoveButton.title = removedRows.isEmpty ? "恢复移除" : "恢复移除（\(removedRows.count)）"
        openButton.isEnabled = idle && rows.indices.contains(selectedIndex)
        retryButton.isEnabled = idle && activeRow != nil && activeRow == selectedIndex
        importButton.isEnabled = idle && rows.indices.contains(selectedIndex)
        exportButton.isEnabled = idle && !rows.isEmpty
        stopButton.isEnabled = !idle
    }

    func alert(_ message: String) {
        let dialog = NSAlert()
        dialog.messageText = message
        dialog.beginSheetModal(for: window)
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
        runCapture(pendingIndexes)
    }

    @objc func runChecked() {
        runCapture(rows.indices.filter { checkedRows.contains(rows[$0].row) })
    }

    func runCapture(_ pending: [Int]) {
        guard !pending.isEmpty else { return }
        start {
            let query = try self.groups()
            var failed = 0
            for (offset, index) in pending.enumerated() {
                try Task.checkCancellation()
                self.selectIndex(index)
                self.notice.stringValue = "处理中 \(offset + 1)/\(pending.count)"
                self.refresh()
                do {
                    try await self.captureBatchRow(index, groups: query)
                } catch is CancellationError { throw CancellationError() }
                catch {
                    failed += 1
                    if self.rows[index].image == nil { self.rows[index].status = error.localizedDescription }
                    self.rows[index].unavailableReason = (error as? UnavailableLink)?.errorDescription
                    try self.progress?.save(self.rows, keyword: self.key, removed: self.removedRows)
                    if error is ChromeUnavailable {
                        let count = self.rows.filter { self.matchImage($0) != nil }.count
                        throw Failure("Chrome 连接尚未恢复，已保存 \(count) 张。打开 Chrome 后点「截图未完成」可继续。")
                    }
                }
                self.refresh()
            }
            let missing = self.pendingIndexes.count
            if failed > 0 {
                self.notice.stringValue = "本次有 \(failed) 条未成功。还可重试的未完成网页有 \(missing) 条。"
            } else {
                self.notice.stringValue = missing == 0 ? "网页截图处理结束，可以导出 Word。"
                    : "处理结束。还有 \(missing) 条网页未完成，可重新尝试。"
            }
        }
    }

    func captureBatchRow(_ index: Int, groups: [[String]]) async throws {
        do {
            try await load(index)
            try await capture(index, groups: groups)
        } catch let previous where usesChrome && (previous is ChromeSessionInterrupted || previous is ChromeUnavailable) {
            notice.stringValue = "第 \(rows[index].row) 行的 Chrome 会话中断，正在重连"
            try await chrome.reconnect(after: previous)
            do {
                try await load(index)
                try await capture(index, groups: groups)
            } catch is ChromeSessionInterrupted {
                await chrome.close()
                try Task.checkCancellation()
                try await load(index, viaChrome: false)
                try await capture(index, groups: groups, status: "内置浏览器补截")
            }
        }
    }

    @objc func openSelected() {
        let index = selectedIndex
        guard rows.indices.contains(index) else { return }
        start {
            try await self.load(index)
            self.notice.stringValue = self.activeUsesChrome
                ? "可在 Chrome 的取证标签上完成登录或验证，再回来点「在当前页截图」。"
                : "可在右侧展开正文或登录，再点「在当前页截图」。"
        }
    }

    @objc func retrySelected() {
        let index = selectedIndex
        guard index == activeRow else { return }
        start {
            self.showBrowser(useChrome: self.activeUsesChrome)
            let query = try self.groups()
            if !self.activeUsesChrome { try await self.waitForPage() }
            do { try await self.capture(index, groups: query, allowCurrent: true) }
            catch {
                if !(error is CancellationError) { self.rows[index].status = error.localizedDescription }
                throw error
            }
            self.notice.stringValue = "第 \(self.rows[index].row) 行截图已保存。\(self.rows[index].status ?? "")"
        }
    }

    @objc func stopBatch() {
        task?.cancel()
        browser.stopLoading()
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
            ? "正在截取第 \(rows[index].row) 行网页"
            : "正在查找第 \(rows[index].row) 行标题和正文中的关键词"
        if activeUsesChrome {
            (shot, page) = try await captureChrome(groups, allowCurrent: allowCurrent)
            chromePreview.image = page
        } else {
            (shot, page) = try await captureWebKit(groups, allowCurrent: allowCurrent, automaticFallback: status != nil)
        }
        address.address = shot.url
        updateAddress()
        window.contentView?.layoutSubtreeIfNeeded()
        guard let barImage = address.image() else { throw Failure("地址栏截图失败") }
        let imagePath = try nextImageURL()
        try combine(barImage, page, at: imagePath)
        try registerImage(imagePath, for: index, status: status ?? (shot.matched ? nil : "基础截图"))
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
            return (shot, redactAccounts(in: image, before: shot, after: after))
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
            let image = NSImage(cgImage: viewport, size: NSSize(width: shot.width, height: shot.viewportHeight))
            return (shot, redactAccounts(in: image, before: shot, after: after))
        } catch {
            _ = try? await read("finish")
            throw error
        }
    }

    func prepareShot(_ groups: [[String]], read: (String) async throws -> BrowserShot) async throws -> BrowserShot {
        let shot = try await read("prepare")
        if shot.matched || groups.isEmpty { return shot }
        try await Task.sleep(for: .milliseconds(500))
        return try await read("prepare")
    }

    func redactAccounts(in page: NSImage, before: BrowserShot, after: BrowserShot) -> NSImage {
        let rects = before.redactions + after.redactions
        guard !rects.isEmpty else { return page }
        let bounds = NSRect(origin: .zero, size: page.size)
        let scaleX = page.size.width / before.width
        let scaleY = page.size.height / before.viewportHeight
        let redacted = NSImage(size: page.size)
        redacted.lockFocus()
        page.draw(in: bounds)
        NSColor(calibratedWhite: 0.90, alpha: 1).setFill()
        for rect in rects {
            let target = NSRect(x: rect.minX * scaleX, y: bounds.height - rect.maxY * scaleY,
                                width: rect.width * scaleX, height: rect.height * scaleY)
            target.integral.intersection(bounds).fill()
        }
        redacted.unlockFocus()
        return redacted
    }

    func combine(_ bar: NSImage, _ page: NSImage, at path: URL) throws {
        let size = NSSize(width: page.size.width, height: bar.size.height + page.size.height)
        let combined = NSImage(size: size)
        combined.lockFocus()
        NSColor.white.setFill()
        NSRect(origin: .zero, size: size).fill()
        page.draw(in: NSRect(origin: .zero, size: page.size))
        bar.draw(in: NSRect(x: 0, y: page.size.height, width: size.width, height: bar.size.height))
        combined.unlockFocus()
        guard let tiff = combined.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else {
            throw Failure("无法保存截图")
        }
        try png.write(to: path, options: .atomic)
    }

    @objc func importScreenshot() {
        let index = selectedIndex
        guard rows.indices.contains(index) else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg]
        panel.message = "请选择第 \(rows[index].row) 行的截图，并检查网址和账号信息。"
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
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "docx")!]
        panel.nameFieldStringValue = (sourceURL?.deletingPathExtension().lastPathComponent ?? "链接截图") + ".docx"
        let count = rows.filter { matchImage($0) == nil }.count
        if count > 0 { panel.message = "有 \(count) 条缺少当前关键词的截图，导出时图片位置留空。" }
        panel.beginSheetModal(for: window) { reply in
            guard reply == .OK, let output = panel.url else { return }
            self.start {
                let manifest = self.temp.appendingPathComponent("export.json")
                var records = self.rows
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
