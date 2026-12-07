import AppKit
import WebKit
import UniformTypeIdentifiers

/// WKScriptMessageHandler pencereyi güçlü tutmasın diye ara nesne.
private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ t: WKScriptMessageHandler) { target = t }
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        target?.userContentController(c, didReceive: m)
    }
}

/// Pencereye bırakılan dosyaları WKWebView'in kendisi açmasın (görüntüleyici sayfası kaybolurdu);
/// bunun yerine görüntüleyicide açılsın.
final class DropWebView: WKWebView {
    var onDropFiles: (([URL]) -> Void)?
    /// Sıkıştırma (pinch) ve ⌘+tekerlek: (çarpan, görünümdeki nokta)
    var onZoomGesture: ((Double, NSPoint) -> Void)?

    override func magnify(with event: NSEvent) {
        guard let cb = onZoomGesture else { return super.magnify(with: event) }
        cb(1 + Double(event.magnification), convert(event.locationInWindow, from: nil))
    }
    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command), let cb = onZoomGesture, event.scrollingDeltaY != 0 {
            let d = Double(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 0.005 : 0.05)
            cb(exp(d), convert(event.locationInWindow, from: nil))
            return
        }
        super.scrollWheel(with: event)
    }

    private func files(_ info: NSDraggingInfo) -> [URL] {
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                       options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.filter { MarkdownWindowController.canOpen($0) }
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        files(sender).isEmpty ? super.draggingEntered(sender) : .copy
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        files(sender).isEmpty ? super.draggingUpdated(sender) : .copy
    }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        files(sender).isEmpty ? super.prepareForDragOperation(sender) : true
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = files(sender)
        guard !urls.isEmpty else { return super.performDragOperation(sender) }
        onDropFiles?(urls)
        return true
    }
}

/// Bir Markdown dosyasını gösteren pencere: GitHub görünümü, içindekiler, kod renklendirme,
/// matematik (KaTeX), Mermaid diyagramları, canlı yenileme, arama, yakınlaştırma, PDF/HTML.
final class MarkdownWindowController: NSWindowController, NSWindowDelegate, WKNavigationDelegate,
                                      WKScriptMessageHandler, NSToolbarDelegate, NSSearchFieldDelegate,
                                      NSTextViewDelegate, NSMenuItemValidation {
    static var open: [MarkdownWindowController] = []

    let fileURL: URL
    private let webView: DropWebView
    private let viewerURL = Bundle.main.url(forResource: "viewer", withExtension: "html", subdirectory: "Viewer")
    private var ready = false
    private var watcher: DispatchSourceFileSystemObject?
    private var reloadPending = false
    private let searchItem = NSSearchToolbarItem(itemIdentifier: .init("search"))

    // Düzenleme: solda Markdown kaynağı, sağda canlı önizleme
    private let split = NSSplitView()
    private let editorScroll: NSScrollView
    private let editorPane = NSView()          // araç çubuğu + düzenleyici
    private var blockPopup: NSPopUpButton?
    private var undoButton: NSButton?
    private var redoButton: NSButton?
    private let editor: NSTextView
    private(set) var editing = false
    private var savedText = ""                 // diskteki son bilinen içerik
    private var editRenderPending = false
    private var syncSuppressed = false
    private var overlayOpen = false            // Mermaid tam ekran görünümü açık mı         // önizlemeden gelen atlama sırasında kaydırma eşlemesi yapma
    private weak var editItem: NSToolbarItem?
    private static let editorFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    private static let editorBold = NSFont.monospacedSystemFont(ofSize: 13, weight: .bold)

    private var showTOC: Bool {
        get { UserDefaults.standard.object(forKey: "mdShowTOC") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "mdShowTOC") }
    }
    private var theme: String {
        get { UserDefaults.standard.string(forKey: "mdTheme") ?? "auto" }
        set { UserDefaults.standard.set(newValue, forKey: "mdTheme") }
    }
    private var breaks: Bool {
        get { UserDefaults.standard.object(forKey: "mdBreaks") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "mdBreaks") }
    }
    private var zoom: Double {
        get { UserDefaults.standard.object(forKey: "mdZoom") as? Double ?? 1.0 }
        set { UserDefaults.standard.set(newValue, forKey: "mdZoom") }
    }

    static let textExtensions: Set<String> = ["md", "markdown", "mdown", "mkd", "mkdn", "mdx", "txt", "text", "mmd", "mermaid"]
    static let mermaidExtensions: Set<String> = ["mmd", "mermaid"]
    /// .mmd/.mermaid dosyası: içeriğin tamamı tek bir diyagramdır.
    var isMermaidFile: Bool { Self.mermaidExtensions.contains(fileURL.pathExtension.lowercased()) }

    /// Görüntüleyicide açılabilecek dosya mı? (Markdown ya da düz metin)
    static func canOpen(_ url: URL) -> Bool {
        guard url.isFileURL, !url.hasDirectoryPath else { return false }
        if textExtensions.contains(url.pathExtension.lowercased()) { return true }
        if let t = UTType(filenameExtension: url.pathExtension) { return t.conforms(to: .plainText) && !t.conforms(to: .sourceCode) }
        return false
    }

    /// Dosya zaten açıksa o pencereyi öne getirir.
    static func show(_ url: URL) {
        let url = url.standardizedFileURL
        if let w = open.first(where: { $0.fileURL == url }) {
            w.window?.makeKeyAndOrderFront(nil)
            return
        }
        let w = MarkdownWindowController(url: url)
        open.append(w)
        w.showWindow(nil)
        NSDocumentController.shared.noteNewRecentDocumentURL(url)
    }

    init(url: URL) {
        fileURL = url
        let cfg = WKWebViewConfiguration()
        cfg.preferences.setValue(true, forKey: "developerExtrasEnabled")
        webView = DropWebView(frame: .zero, configuration: cfg)
        editorScroll = NSTextView.scrollableTextView()
        editor = editorScroll.documentView as! NSTextView
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1060, height: 780),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .unifiedTitleAndToolbar],
                              backing: .buffered, defer: false)
        window.title = url.lastPathComponent
        window.representedURL = url
        window.tabbingMode = .preferred
        window.minSize = NSSize(width: 480, height: 320)
        super.init(window: window)
        window.delegate = self
        cfg.userContentController.add(WeakHandler(self), name: "svs")

        webView.navigationDelegate = self
        // Bırakılan dosyalar: Markdown/metin dosyaları yeni sekmede açılır (zaten açıksa o sekmeye gidilir).
        webView.onDropFiles = { urls in urls.forEach { MarkdownWindowController.show($0) } }
        webView.onZoomGesture = { [weak self] f, p in self?.zoomBy(f, at: p) }
        webView.pageZoom = zoom
        webView.setValue(false, forKey: "drawsBackground")
        split.isVertical = true
        split.dividerStyle = .thin
        split.addArrangedSubview(editorPane)
        split.addArrangedSubview(webView)
        editorPane.isHidden = true
        window.contentView = split
        configureEditor()

        let toolbar = NSToolbar(identifier: "md")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.toolbarStyle = .unified

        if !window.setFrameUsingName("MarkdownWindow") { window.center() }
        window.setFrameAutosaveName("MarkdownWindow")
        // Aynı boyutta üst üste binmesin
        if MarkdownWindowController.open.count > 0, let f = MarkdownWindowController.open.last?.window?.frame {
            window.setFrameTopLeftPoint(NSPoint(x: f.minX + 24, y: f.maxY - 24))
        }

        guard let viewer = Bundle.main.url(forResource: "viewer", withExtension: "html", subdirectory: "Viewer") else { return }
        webView.loadFileURL(viewer, allowingReadAccessTo: URL(fileURLWithPath: "/"))
        startWatching()
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: İçerik

    private func readText() -> String {
        guard let data = try? Data(contentsOf: fileURL) else { return "> ⚠️ Dosya okunamadı: `\(fileURL.path)`" }
        if let s = String(data: data, encoding: .utf8) { return s }
        for enc in [String.Encoding.windowsCP1254, .isoLatin1, .macOSRoman] {
            if let s = String(data: data, encoding: enc) { return s }
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func render(keepScroll: Bool) {
        guard ready else { return }
        let base = fileURL.deletingLastPathComponent().absoluteString
        var text = editing ? editor.string : readText()
        if isMermaidFile { text = "```mermaid\n" + text + "\n```\n" }
        let args = [text, base]
        guard let json = try? JSONSerialization.data(withJSONObject: args),
              let s = String(data: json, encoding: .utf8) else { return }
        webView.evaluateJavaScript("SvS.render(...\(s), \(keepScroll))")
    }

    // MARK: Canlı yenileme (dosya kaydedilince)

    private func startWatching() {
        watcher?.cancel()
        let fd = Darwin.open(fileURL.path, O_EVTONLY)
        guard fd >= 0 else {
            // Atomik kayıt sırasında dosya kısa süre yok olabilir: biraz sonra yeniden dene.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                if self?.window?.isVisible == true { self?.startWatching() }
            }
            return
        }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename, .attrib], queue: .main)
        src.setEventHandler { [weak self] in
            guard let self else { return }
            let ev = src.data
            if ev.contains(.delete) || ev.contains(.rename) {
                // Düzenleyiciler genelde yeni dosya yazıp eskisinin yerine koyar.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.startWatching(); self.scheduleReload() }
            } else {
                self.scheduleReload()
            }
        }
        src.setCancelHandler { Darwin.close(fd) }
        src.resume()
        watcher = src
    }

    private func scheduleReload() {
        guard !reloadPending else { return }
        reloadPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.reloadPending = false
            self?.fileChangedOnDisk()
        }
    }

    // MARK: Web görünümü

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        switch type {
        case "ready":
            ready = true
            webView.evaluateJavaScript("SvS.setBreaks(\(breaks)); SvS.setTheme('\(theme)'); SvS.setTOC(\(showTOC))")
            render(keepScroll: false)
        case "stats":
            let words = body["words"] as? Int ?? 0, minutes = body["minutes"] as? Int ?? 0
            let nf = NumberFormatter(); nf.numberStyle = .decimal; nf.locale = Locale(identifier: "tr_TR")
            window?.subtitle = "\(nf.string(from: NSNumber(value: words)) ?? "\(words)") kelime · ~\(minutes) dk okuma"
        case "clickLine":
            guard editing, let line = body["line"] as? Int else { return }
            revealLine(isMermaidFile ? max(0, line - 1) : line, word: body["word"] as? String ?? "")
        case "overlay":
            overlayOpen = body["open"] as? Bool ?? false
        case "saveFile":
            guard let name = body["name"] as? String, let data = body["data"] as? String, let w = window else { return }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = fileURL.deletingPathExtension().lastPathComponent + "-" + name
            panel.directoryURL = fileURL.deletingLastPathComponent()
            panel.beginSheetModal(for: w) { resp in
                guard resp == .OK, let url = panel.url else { return }
                do { try data.write(to: url, atomically: true, encoding: .utf8) } catch { NSAlert(error: error).runModal() }
            }
        case "snapshot":
            saveSnapshot(body)
        case "copy":
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(body["text"] as? String ?? "", forType: .string)
        default: break
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { decisionHandler(.allow); return }
        // Görüntüleyici sayfasının dışına hiçbir şekilde gidilmez (ör. pencereye bırakılan başka tür dosya).
        if action.navigationType != .linkActivated {
            if url.isFileURL, let v = viewerURL, url.path != v.path {
                decisionHandler(.cancel)
                if MarkdownWindowController.canOpen(url) { MarkdownWindowController.show(url) }
                return
            }
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
        if url.isFileURL {
            let target = URL(fileURLWithPath: url.path)
            if ["md", "markdown", "mdown", "mkd", "mkdn", "mdx"].contains(target.pathExtension.lowercased()) {
                MarkdownWindowController.show(target)          // başka bir Markdown belgesine bağlantı
            } else if FileManager.default.fileExists(atPath: target.path) {
                NSWorkspace.shared.open(target)
            }
        } else {
            NSWorkspace.shared.open(url)                        // web, e-posta vb. varsayılan uygulamada
        }
    }

    // MARK: Eylemler (menü ve araç çubuğu)

    @objc func toggleTOC(_ sender: Any?) {
        showTOC.toggle()
        webView.evaluateJavaScript("SvS.setTOC(\(showTOC))")
    }
    // Yakınlaştırma imlecin altındaki içeriği yerinde tutar (imleç pencere dışındaysa ortayı).
    @objc func zoomIn(_ sender: Any?) { zoomStep(+0.1) }
    @objc func zoomOut(_ sender: Any?) { zoomStep(-0.1) }
    @objc func zoomReset(_ sender: Any?) {
        if overlayOpen { webView.evaluateJavaScript("SvS.overlayFit()"); return }
        setZoomAnchored(1, at: nil)
    }

    private func zoomStep(_ delta: Double) {
        if overlayOpen { zoomBy(delta > 0 ? 1.25 : 0.8, at: mouseInWebView()); return }
        setZoomAnchored(((zoom + delta) * 10).rounded() / 10, at: nil)
    }

    fileprivate func zoomBy(_ factor: Double, at point: NSPoint?) {
        if overlayOpen {
            let c = point.map(cssPoint) ?? CGPoint(x: -1, y: -1)
            webView.evaluateJavaScript("SvS.overlayZoom(\(factor), \(c.x), \(c.y))")
            return
        }
        setZoomAnchored(((zoom * factor) * 100).rounded() / 100, at: point)
    }

    private func mouseInWebView() -> NSPoint? {
        guard let w = window else { return nil }
        let p = webView.convert(w.mouseLocationOutsideOfEventStream, from: nil)
        return webView.isHidden || !webView.bounds.contains(p) ? nil : p
    }

    /// Görünüm noktası → sayfanın CSS piksel koordinatı (sol üst köşeye göre).
    private func cssPoint(_ p: NSPoint) -> CGPoint {
        let y = webView.isFlipped ? p.y : webView.bounds.height - p.y
        return CGPoint(x: p.x / webView.pageZoom, y: y / webView.pageZoom)
    }

    private func setZoomAnchored(_ z: Double, at point: NSPoint?) {
        let nz = min(3, max(0.5, z)), old = webView.pageZoom
        guard abs(nz - old) > 0.001 else { return }
        let p = point ?? mouseInWebView() ?? NSPoint(x: webView.bounds.midX, y: webView.bounds.midY)
        let c = cssPoint(p)
        webView.evaluateJavaScript("SvS.zoomAnchor(\(c.x), \(c.y))")
        zoom = nz
        webView.pageZoom = nz
        webView.evaluateJavaScript("SvS.zoomRestore(\(old / nz))")
    }

    @objc func setThemeAction(_ sender: NSMenuItem) {
        theme = ["auto", "light", "dark"][max(0, min(2, sender.tag))]
        webView.evaluateJavaScript("SvS.setTheme('\(theme)')")
    }
    @objc func reloadDocument(_ sender: Any?) { render(keepScroll: true) }
    @objc func toggleBreaks(_ sender: Any?) {
        breaks.toggle()
        for w in MarkdownWindowController.open { w.webView.evaluateJavaScript("SvS.setBreaks(\(w.breaks))") }
    }

    @objc func performFindPanelAction(_ sender: Any?) {
        let tag = (sender as? NSMenuItem)?.tag ?? 1
        switch tag {
        case 2: find(backwards: false)                // Sonrakini bul
        case 3: find(backwards: true)                 // Öncekini bul
        default:
            window?.makeFirstResponder(searchItem.searchField)
        }
    }
    @objc func searchChanged(_ sender: NSSearchField) { find(backwards: false) }

    private func find(backwards: Bool) {
        let q = searchItem.searchField.stringValue
        guard !q.isEmpty else { return }
        let c = WKFindConfiguration()
        c.backwards = backwards
        c.caseSensitive = false
        c.wraps = true
        webView.find(q, configuration: c) { [weak self] r in
            if !r.matchFound { self?.window?.subtitle = "“\(q)” bulunamadı" }
        }
    }

    @objc func printDocument(_ sender: Any?) {
        let info = NSPrintInfo.shared.copy() as! NSPrintInfo
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.topMargin = 36; info.bottomMargin = 36; info.leftMargin = 36; info.rightMargin = 36
        let op = webView.printOperation(with: info)
        op.view?.frame = webView.bounds
        op.jobTitle = fileURL.deletingPathExtension().lastPathComponent
        if let w = window { op.runModal(for: w, delegate: nil, didRun: nil, contextInfo: nil) }
    }

    @objc func exportHTML(_ sender: Any?) {
        webView.evaluateJavaScript("SvS.html()") { [weak self] result, _ in
            guard let self, let r = result as? [String: Any], let body = r["body"] as? String else { return }
            let dark = r["dark"] as? Bool ?? false
            let css = ["vendor/\(dark ? "github-markdown-dark" : "github-markdown-light").css",
                       "vendor/\(dark ? "hljs-dark" : "hljs-light").css", "viewer.css"]
                .compactMap { name -> String? in
                    guard let u = Bundle.main.resourceURL?.appendingPathComponent("Viewer/\(name)") else { return nil }
                    return try? String(contentsOf: u, encoding: .utf8)
                }.joined(separator: "\n")
            let title = self.fileURL.deletingPathExtension().lastPathComponent
            let html = """
            <!doctype html><html lang="tr"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
            <title>\(title.replacingOccurrences(of: "<", with: "&lt;"))</title>
            <link rel="stylesheet" href="https://cdn.jsdelivr.net/npm/katex@0.16.11/dist/katex.min.css">
            <style>\(css)
            #toc,.code-tools,.mermaid-tools{display:none!important} body{display:block;background:\(dark ? "#0d1117" : "#fff")}</style></head>
            <body\(dark ? " data-theme=\"dark\"" : "")><main><article class="markdown-body">\(body)</article></main></body></html>
            """
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.html]
            panel.nameFieldStringValue = title + ".html"
            panel.directoryURL = self.fileURL.deletingLastPathComponent()
            panel.beginSheetModal(for: self.window!) { resp in
                guard resp == .OK, let url = panel.url else { return }
                do { try html.write(to: url, atomically: true, encoding: .utf8) }
                catch { NSAlert(error: error).runModal() }
            }
        }
    }

    @objc func openInEditor(_ sender: Any?) {
        let ws = NSWorkspace.shared
        // .md'nin varsayılan uygulaması bu görüntüleyiciyse düz metin düzenleyicisini kullan.
        var app = ws.urlForApplication(toOpen: fileURL)
        if app == nil || app == Bundle.main.bundleURL { app = ws.urlForApplication(toOpen: .plainText) }
        guard let app else { return }
        ws.open([fileURL], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }

    @objc func revealInFinder(_ sender: Any?) { NSWorkspace.shared.activateFileViewerSelecting([fileURL]) }

    // MARK: Pencere

    func windowShouldClose(_ sender: NSWindow) -> Bool { confirmClose() }

    func windowWillClose(_ notification: Notification) {
        watcher?.cancel()
        watcher = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "svs")
        MarkdownWindowController.open.removeAll { $0 === self }
    }

    // MARK: Araç çubuğu

    private enum TB {
        static let toc = NSToolbarItem.Identifier("toc")
        static let edit = NSToolbarItem.Identifier("edit")
        static let format = NSToolbarItem.Identifier("format")
        static let zoom = NSToolbarItem.Identifier("zoom")
        static let theme = NSToolbarItem.Identifier("theme")
        static let share = NSToolbarItem.Identifier("share")
        static let search = NSToolbarItem.Identifier("search")
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [TB.toc, TB.edit, TB.format, .flexibleSpace, TB.zoom, TB.theme, TB.share, TB.search]
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [.space]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let sym = { (n: String, d: String) in NSImage(systemSymbolName: n, accessibilityDescription: d) }
        switch id {
        case TB.toc:
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = "İçindekiler"
            item.toolTip = "İçindekileri göster/gizle (⌥⌘S)"
            item.image = sym("sidebar.left", "İçindekiler")
            item.target = self
            item.action = #selector(toggleTOC(_:))
            item.isBordered = true
            return item
        case TB.edit:
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = "Düzenle"
            item.toolTip = "Düzenle / önizlemeye dön (⌘E)"
            item.image = sym("square.and.pencil", "Düzenle")
            item.target = self
            item.action = #selector(toggleEditing(_:))
            item.isBordered = true
            editItem = item
            return item
        case TB.format:
            let item = NSMenuToolbarItem(itemIdentifier: id)
            item.label = "Biçim"
            item.toolTip = "Biçimlendirme (düzenleme modunda)"
            item.image = sym("textformat", "Biçim")
            item.menu = MarkdownWindowController.formatMenu()
            item.showsIndicator = true
            return item
        case TB.zoom:
            let group = NSToolbarItemGroup(itemIdentifier: id, images: [sym("textformat.size.smaller", "Küçült")!, sym("textformat.size.larger", "Büyüt")!],
                                           selectionMode: .momentary, labels: ["Küçült", "Büyüt"], target: self, action: #selector(zoomSegment(_:)))
            group.label = "Yakınlaştır"
            group.toolTip = "Yazı boyutu (⌘− / ⌘+)"
            return group
        case TB.theme:
            let item = NSMenuToolbarItem(itemIdentifier: id)
            item.label = "Tema"
            item.toolTip = "Görünüm"
            item.image = sym("circle.lefthalf.filled", "Tema")
            let m = NSMenu()
            for (i, t) in ["Sistemle aynı", "Açık", "Koyu"].enumerated() {
                let mi = NSMenuItem(title: t, action: #selector(setThemeAction(_:)), keyEquivalent: "")
                mi.tag = i
                mi.target = self
                m.addItem(mi)
            }
            item.menu = m
            item.showsIndicator = false
            return item
        case TB.share:
            let item = NSMenuToolbarItem(itemIdentifier: id)
            item.label = "Dışa Aktar"
            item.image = sym("square.and.arrow.up", "Dışa Aktar")
            let m = NSMenu()
            let entries: [(String, Selector)] = [("Yazdır / PDF Olarak Kaydet…", #selector(printDocument(_:))),
                                                 ("HTML Olarak Kaydet…", #selector(exportHTML(_:))),
                                                 ("Başka Uygulamada Aç", #selector(openInEditor(_:))),
                                                 ("Finder'da Göster", #selector(revealInFinder(_:)))]
            for (t, s) in entries {
                let mi = NSMenuItem(title: t, action: s, keyEquivalent: "")
                mi.target = self
                m.addItem(mi)
            }
            item.menu = m
            item.showsIndicator = false
            return item
        case TB.search:
            searchItem.searchField.placeholderString = "Belgede ara"
            searchItem.searchField.target = self
            searchItem.searchField.action = #selector(searchChanged(_:))
            searchItem.searchField.sendsSearchStringImmediately = false
            searchItem.searchField.sendsWholeSearchString = true
            searchItem.preferredWidthForSearchField = 200
            return searchItem
        default:
            return nil
        }
    }

    @objc func zoomSegment(_ sender: NSToolbarItemGroup) {
        sender.selectedIndex == 0 ? zoomOut(nil) : zoomIn(nil)
    }

    // MARK: Düzenleme

    /// Biçim menüsü: ana menüde ve araç çubuğunda aynı öğeler (hedef: yanıtlayıcı zinciri).
    static func formatMenu() -> NSMenu {
        let m = NSMenu(title: "Biçim")
        let items: [(String, Selector, String, NSEvent.ModifierFlags)] = [
            ("Kalın", #selector(formatBold(_:)), "b", .command),
            ("İtalik", #selector(formatItalic(_:)), "i", .command),
            ("Üstü Çizili", #selector(formatStrike(_:)), "x", [.command, .shift]),
            ("Kod", #selector(formatCode(_:)), "k", [.command, .shift]),
            ("Bağlantı", #selector(formatLink(_:)), "k", .command),
            ("-", #selector(formatBold(_:)), "", []),
            ("Başlık 1", #selector(formatH1(_:)), "1", [.command, .option]),
            ("Başlık 2", #selector(formatH2(_:)), "2", [.command, .option]),
            ("Başlık 3", #selector(formatH3(_:)), "3", [.command, .option]),
            ("-", #selector(formatBold(_:)), "", []),
            ("Madde İşaretli Liste", #selector(formatBullet(_:)), "l", [.command, .shift]),
            ("Numaralı Liste", #selector(formatNumbered(_:)), "n", [.command, .option]),
            ("Görev Listesi", #selector(formatTask(_:)), "t", [.command, .shift]),
            ("Alıntı", #selector(formatQuote(_:)), "'", .command),
            ("-", #selector(formatBold(_:)), "", []),
            ("Tablo Ekle", #selector(insertTable(_:)), "", []),
            ("Yatay Çizgi Ekle", #selector(insertRule(_:)), "", []),
        ]
        for (t, a, k, mods) in items {
            if t == "-" { m.addItem(.separator()); continue }
            let i = NSMenuItem(title: t, action: a, keyEquivalent: k)
            i.keyEquivalentModifierMask = mods
            m.addItem(i)
        }
        let mm = NSMenu(title: "Mermaid Diyagramı")
        for mi in mermaidMenuItems(target: nil) { mm.addItem(mi) }
        let mmItem = NSMenuItem(title: "Mermaid Diyagramı", action: nil, keyEquivalent: "")
        mmItem.submenu = mm
        m.addItem(mmItem)
        return m
    }

    private func configureEditor() {
        editor.isRichText = false
        editor.importsGraphics = false
        editor.allowsUndo = true
        editor.font = Self.editorFont
        editor.typingAttributes = [.font: Self.editorFont, .foregroundColor: NSColor.textColor]
        editor.textColor = .textColor
        editor.backgroundColor = .textBackgroundColor
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isContinuousSpellCheckingEnabled = UserDefaults.standard.bool(forKey: "mdSpellCheck")
        editor.smartInsertDeleteEnabled = false
        editor.usesFindBar = true
        editor.isIncrementalSearchingEnabled = true
        editor.textContainerInset = NSSize(width: 12, height: 16)
        editor.delegate = self
        buildEditorPane()
        editorScroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(editorScrolled(_:)),
                                               name: NSView.boundsDidChangeNotification, object: editorScroll.contentView)
    }

    @objc func toggleEditing(_ sender: Any?) {
        if editing {
            guard confirmClose() else { return }
            editing = false
            editorPane.isHidden = true
            webView.isHidden = false
            split.adjustSubviews()
            window?.isDocumentEdited = false
            window?.makeFirstResponder(webView)
            render(keepScroll: true)
        } else {
            let text = readText()
            savedText = text
            editor.string = text
            editor.undoManager?.removeAllActions()
            highlight()
            editing = true
            editorPane.isHidden = false
            webView.isHidden = false
            split.adjustSubviews()
            split.setPosition(split.bounds.width / 2, ofDividerAt: 0)
            editor.setSelectedRange(NSRange(location: 0, length: 0))
            window?.makeFirstResponder(editor)
            updateBarState()
        }
        editItem?.image = NSImage(systemSymbolName: editing ? "eye" : "square.and.pencil", accessibilityDescription: nil)
        editItem?.label = editing ? "Önizleme" : "Düzenle"
    }

    @objc func saveDocument(_ sender: Any?) { if editing { save() } }

    @discardableResult
    private func save() -> Bool {
        let text = editor.string
        do {
            // Bağlantıysa (symlink) asıl dosyaya yaz.
            try text.write(to: fileURL.resolvingSymlinksInPath(), atomically: true, encoding: .utf8)
            savedText = text
            window?.isDocumentEdited = false
            return true
        } catch {
            NSAlert(error: error).runModal()
            return false
        }
    }

    /// Kaydedilmemiş değişiklik varsa sorar. false: işlemi iptal et.
    func confirmClose() -> Bool {
        guard editing, editor.string != savedText else { return true }
        window?.makeKeyAndOrderFront(nil)
        let a = NSAlert()
        a.messageText = "“\(fileURL.lastPathComponent)” dosyasındaki değişiklikler kaydedilsin mi?"
        a.informativeText = "Kaydetmezseniz değişiklikler kaybolur."
        a.addButton(withTitle: "Kaydet")
        a.addButton(withTitle: "Vazgeç")
        let discard = a.addButton(withTitle: "Kaydetme")
        discard.hasDestructiveAction = true
        switch a.runModal() {
        case .alertFirstButtonReturn: return save()
        case .alertThirdButtonReturn:
            editor.string = savedText
            window?.isDocumentEdited = false
            return true
        default: return false
        }
    }

    /// Dosya diskte değişti (bizim kaydımız ya da başka bir uygulama).
    private func fileChangedOnDisk() {
        guard editing else { render(keepScroll: true); return }
        let disk = readText()
        if disk == editor.string { savedText = disk; window?.isDocumentEdited = false; return }
        guard disk != savedText else { return }   // kendi kaydımız
        if editor.string == savedText {
            // Kaydedilmemiş değişiklik yok: sessizce diskteki sürümü al.
            loadIntoEditor(disk)
        } else {
            let a = NSAlert()
            a.messageText = "“\(fileURL.lastPathComponent)” başka bir uygulamada değişti."
            a.informativeText = "Diskteki sürümü yüklerseniz kaydedilmemiş değişiklikleriniz kaybolur."
            a.addButton(withTitle: "Benimkini Koru")
            a.addButton(withTitle: "Diskteki Sürümü Yükle")
            if a.runModal() == .alertSecondButtonReturn { loadIntoEditor(disk) } else { savedText = disk }
        }
    }

    private func loadIntoEditor(_ text: String) {
        let sel = editor.selectedRange()
        editor.string = text
        savedText = text
        window?.isDocumentEdited = false
        highlight()
        editor.setSelectedRange(NSRange(location: min(sel.location, (text as NSString).length), length: 0))
        render(keepScroll: true)
    }

    func textDidChange(_ notification: Notification) {
        window?.isDocumentEdited = editor.string != savedText
        highlight()
        updateBarState()
        guard !editRenderPending else { return }
        editRenderPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.editRenderPending = false
            self?.render(keepScroll: true)
        }
    }

    /// Düzenleyicinin en üstte görünen satırını önizlemede de en üste getirir.
    @objc private func editorScrolled(_ n: Notification) {
        guard editing, !syncSuppressed, let doc = editorScroll.documentView,
              let lm = editor.layoutManager, let tc = editor.textContainer else { return }
        let visible = editorScroll.contentView.bounds
        if visible.maxY >= doc.frame.height - 2 { webView.evaluateJavaScript("SvS.scrollToRatio(1)"); return }
        let s = editor.string as NSString
        guard s.length < 300_000 else {
            webView.evaluateJavaScript("SvS.scrollToRatio(\(min(1, max(0, visible.minY / max(1, doc.frame.height - visible.height)))))")
            return
        }
        let gi = lm.glyphIndex(for: NSPoint(x: 0, y: max(0, visible.minY - editor.textContainerInset.height)), in: tc)
        let ci = min(lm.characterIndexForGlyph(at: gi), s.length)
        let line = s.substring(to: ci).utf16.reduce(0) { $1 == 10 ? $0 + 1 : $0 }
        webView.evaluateJavaScript("SvS.scrollToLine(\(line))")
    }

    /// Önizlemede tıklanan yer: imleci o satıra (varsa tıklanan kelimeye) götür, ortala ve vurgula.
    private func revealLine(_ line: Int, word: String) {
        let s = editor.string as NSString
        var start = 0, n = 0
        while n < line {
            let r = s.range(of: "\n", options: .literal, range: NSRange(location: start, length: s.length - start))
            if r.location == NSNotFound { break }
            start = NSMaxRange(r); n += 1
        }
        let lineRange = s.lineRange(for: NSRange(location: min(start, s.length), length: 0))
        var target = NSRange(location: lineRange.location, length: 0)
        if !word.isEmpty {
            let w = s.range(of: word, options: .literal, range: lineRange)
            if w.location != NSNotFound { target = w }
        }
        syncSuppressed = true
        editor.setSelectedRange(NSRange(location: target.location, length: 0))
        if let lm = editor.layoutManager, let tc = editor.textContainer {
            lm.ensureLayout(for: tc)
            let rect: NSRect
            if target.location < s.length {
                rect = lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: target.location), effectiveRange: nil)
            } else {
                rect = lm.extraLineFragmentRect
            }
            let clip = editorScroll.contentView
            let y = rect.midY + editor.textContainerInset.height - clip.bounds.height / 2
            clip.scroll(to: NSPoint(x: 0, y: max(0, min(y, editor.frame.height - clip.bounds.height))))
            editorScroll.reflectScrolledClipView(clip)
        }
        window?.makeFirstResponder(editor)
        editor.showFindIndicator(for: target.length > 0 ? target : NSRange(location: lineRange.location, length: max(0, lineRange.length - 1)))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.syncSuppressed = false }
    }

    /// Basit Markdown renklendirmesi (başlık, kalın, kod, bağlantı, liste, alıntı).
    private func highlight() {
        guard let ts = editor.textStorage, ts.length < 400_000, !editor.hasMarkedText() else { return }
        let full = NSRange(location: 0, length: ts.length)
        let str = ts.string
        ts.beginEditing()
        ts.setAttributes([.font: Self.editorFont, .foregroundColor: NSColor.textColor], range: full)
        func apply(_ pattern: String, _ attrs: [NSAttributedString.Key: Any]) {
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]) else { return }
            re.enumerateMatches(in: str, range: full) { m, _, _ in
                if let r = m?.range, r.location != NSNotFound { ts.addAttributes(attrs, range: r) }
            }
        }
        apply(#"\[[^\]\n]*\]\([^)\n]*\)|https?://\S+"#, [.foregroundColor: NSColor.linkColor])
        apply(#"^[ \t]*([-*+]|\d+[.)])[ \t]+(\[[ xX]\][ \t]+)?"#, [.foregroundColor: NSColor.systemOrange])
        apply(#"^>.*$"#, [.foregroundColor: NSColor.secondaryLabelColor])
        apply(#"^\|.*$"#, [.foregroundColor: NSColor.systemTeal])
        apply(#"\*\*[^*\n]+\*\*|__[^_\n]+__"#, [.font: Self.editorBold])
        apply(#"~~[^~\n]+~~"#, [.strikethroughStyle: NSUnderlineStyle.single.rawValue])
        apply(#"`[^`\n]+`"#, [.foregroundColor: NSColor.systemPink])
        apply(#"^#{1,6}[ \t].*$"#, [.font: Self.editorBold, .foregroundColor: NSColor.systemBlue])
        apply(#"^(```|~~~)[\s\S]*?^(```|~~~)[ \t]*$"#, [.foregroundColor: NSColor.systemPurple, .font: Self.editorFont])
        apply(#"^---[ \t]*$"#, [.foregroundColor: NSColor.tertiaryLabelColor])
        ts.endEditing()
        editor.typingAttributes = [.font: Self.editorFont, .foregroundColor: NSColor.textColor]
    }

    // Enter: listeyi sürdür; boş madde satırında listeyi bitir.
    func textView(_ tv: NSTextView, doCommandBy sel: Selector) -> Bool {
        guard sel == #selector(NSResponder.insertNewline(_:)), tv.selectedRange().length == 0 else { return false }
        let s = tv.string as NSString
        let caret = tv.selectedRange().location
        let lineStart = s.lineRange(for: NSRange(location: caret, length: 0)).location
        let line = s.substring(with: NSRange(location: lineStart, length: caret - lineStart))
        guard let re = try? NSRegularExpression(pattern: #"^([ \t]*)([-*+] \[[ xX]\] |[-*+] |(\d+)([.)]) |> )"#),
              let m = re.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) else { return false }
        let ns = line as NSString
        let marker = ns.substring(with: m.range)
        if line.trimmingCharacters(in: .whitespaces) == marker.trimmingCharacters(in: .whitespaces) {
            replace(NSRange(location: lineStart, length: ns.length), with: "", select: NSRange(location: lineStart, length: 0))
            return true
        }
        let indent = ns.substring(with: m.range(at: 1))
        var next = ns.substring(with: m.range(at: 2))
        if m.range(at: 3).location != NSNotFound, let n = Int(ns.substring(with: m.range(at: 3))) {
            next = "\(n + 1)\(ns.substring(with: m.range(at: 4))) "
        } else if next.contains("[") {
            next = String(next.prefix(1)) + " [ ] "
        }
        let ins = "\n" + indent + next
        replace(tv.selectedRange(), with: ins, select: NSRange(location: caret + (ins as NSString).length, length: 0))
        return true
    }

    private func replace(_ r: NSRange, with text: String, select: NSRange) {
        guard editor.shouldChangeText(in: r, replacementString: text) else { return }
        editor.textStorage?.replaceCharacters(in: r, with: text)
        editor.didChangeText()
        editor.setSelectedRange(select)
        editor.scrollRangeToVisible(select)
    }

    /// Seçimi işaretlerle sarar; zaten sarılıysa kaldırır.
    private func wrap(_ left: String, _ right: String, placeholder: String) {
        guard editing else { return }
        let s = editor.string as NSString
        let r = editor.selectedRange()
        let sel = s.substring(with: r)
        let L = (left as NSString).length, R = (right as NSString).length
        if r.location >= L, NSMaxRange(r) + R <= s.length,
           s.substring(with: NSRange(location: r.location - L, length: L)) == left,
           s.substring(with: NSRange(location: NSMaxRange(r), length: R)) == right {
            replace(NSRange(location: r.location - L, length: L + r.length + R), with: sel,
                    select: NSRange(location: r.location - L, length: r.length))
            return
        }
        if sel.hasPrefix(left), sel.hasSuffix(right), (sel as NSString).length >= L + R {
            let inner = (sel as NSString).substring(with: NSRange(location: L, length: (sel as NSString).length - L - R))
            replace(r, with: inner, select: NSRange(location: r.location, length: (inner as NSString).length))
            return
        }
        let inner = sel.isEmpty ? placeholder : sel
        replace(r, with: left + inner + right, select: NSRange(location: r.location + L, length: (inner as NSString).length))
    }

    /// Seçili satırların başındaki işareti değiştirir (hepsinde varsa kaldırır).
    private func linePrefix(has: String, strip: String, prefix: (Int) -> String) {
        guard editing else { return }
        let s = editor.string as NSString
        let lr = s.lineRange(for: editor.selectedRange())
        var block = s.substring(with: lr)
        let trailingNL = block.hasSuffix("\n")
        if trailingNL { block.removeLast() }
        let lines = block.components(separatedBy: "\n")
        let hasRe = try! NSRegularExpression(pattern: has), stripRe = try! NSRegularExpression(pattern: strip)
        func matches(_ re: NSRegularExpression, _ l: String) -> Bool {
            re.firstMatch(in: l, range: NSRange(location: 0, length: (l as NSString).length)) != nil
        }
        let content = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let allHave = !content.isEmpty && content.allSatisfy { matches(hasRe, $0) }
        var n = 0
        let out = lines.map { l -> String in
            if l.trimmingCharacters(in: .whitespaces).isEmpty && lines.count > 1 { return l }
            let bare = stripRe.stringByReplacingMatches(in: l, range: NSRange(location: 0, length: (l as NSString).length), withTemplate: "")
            if allHave { return bare }
            n += 1
            return prefix(n) + bare
        }
        let text = out.joined(separator: "\n") + (trailingNL ? "\n" : "")
        replace(lr, with: text, select: NSRange(location: lr.location, length: (text as NSString).length - (trailingNL ? 1 : 0)))
    }

    private static let listStrip = #"^[ \t]*([-*+]|\d+[.)])[ \t]+(\[[ xX]\][ \t]+)?|^>[ \t]?"#

    @objc func formatBold(_ sender: Any?) { wrap("**", "**", placeholder: "kalın metin") }
    @objc func formatItalic(_ sender: Any?) { wrap("_", "_", placeholder: "italik metin") }
    @objc func formatStrike(_ sender: Any?) { wrap("~~", "~~", placeholder: "üstü çizili") }
    @objc func formatCode(_ sender: Any?) {
        let sel = (editor.string as NSString).substring(with: editor.selectedRange())
        if sel.contains("\n") { wrap("```\n", "\n```", placeholder: "") } else { wrap("`", "`", placeholder: "kod") }
    }
    @objc func formatLink(_ sender: Any?) {
        guard editing else { return }
        let r = editor.selectedRange()
        let sel = (editor.string as NSString).substring(with: r)
        if sel.hasPrefix("http://") || sel.hasPrefix("https://") {
            replace(r, with: "[bağlantı](\(sel))", select: NSRange(location: r.location + 1, length: 8))
        } else {
            let label = sel.isEmpty ? "bağlantı" : sel
            let text = "[\(label)](https://)"
            replace(r, with: text, select: NSRange(location: r.location + (label as NSString).length + 3, length: 8))
        }
    }
    private func heading(_ level: Int) {
        let p = String(repeating: "#", count: level) + " "
        linePrefix(has: "^" + p, strip: #"^#{1,6}[ \t]+"#) { _ in p }
    }
    @objc func formatH1(_ sender: Any?) { heading(1) }
    @objc func formatH2(_ sender: Any?) { heading(2) }
    @objc func formatH3(_ sender: Any?) { heading(3) }
    @objc func formatBullet(_ sender: Any?) { linePrefix(has: #"^[ \t]*[-*+] (?!\[)"#, strip: Self.listStrip) { _ in "- " } }
    @objc func formatNumbered(_ sender: Any?) { linePrefix(has: #"^[ \t]*\d+[.)] "#, strip: Self.listStrip) { "\($0). " } }
    @objc func formatTask(_ sender: Any?) { linePrefix(has: #"^[ \t]*[-*+] \[[ xX]\] "#, strip: Self.listStrip) { _ in "- [ ] " } }
    @objc func formatQuote(_ sender: Any?) { linePrefix(has: "^>", strip: Self.listStrip) { _ in "> " } }

    private func insertBlock(_ block: String) {
        guard editing else { return }
        let s = editor.string as NSString
        let r = editor.selectedRange()
        let lineStart = s.lineRange(for: NSRange(location: r.location, length: 0)).location
        let atLineStart = r.location == lineStart
        let text = (atLineStart ? "" : "\n") + "\n" + block + "\n"
        replace(r, with: text, select: NSRange(location: r.location + (text as NSString).length, length: 0))
    }
    @objc func insertTable(_ sender: Any?) {
        insertBlock("| Başlık | Başlık |\n| --- | --- |\n| Hücre | Hücre |")
    }
    @objc func insertRule(_ sender: Any?) { insertBlock("---") }

    private static let editOnly: Set<Selector> = [
        #selector(saveDocument(_:)), #selector(formatBold(_:)), #selector(formatItalic(_:)), #selector(formatStrike(_:)),
        #selector(formatCode(_:)), #selector(formatLink(_:)), #selector(formatH1(_:)), #selector(formatH2(_:)),
        #selector(formatH3(_:)), #selector(formatBullet(_:)), #selector(formatNumbered(_:)), #selector(formatTask(_:)),
        #selector(formatQuote(_:)), #selector(insertTable(_:)), #selector(insertRule(_:)),
        #selector(insertMermaidTemplate(_:)),
    ]

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let action = item.action else { return true }
        switch action {
        case #selector(toggleBreaks(_:)): item.state = breaks ? .on : .off
        case #selector(toggleTOC(_:)): item.state = showTOC ? .on : .off
        case #selector(setThemeAction(_:)): item.state = ["auto", "light", "dark"][max(0, min(2, item.tag))] == theme ? .on : .off
        case #selector(toggleEditing(_:)): item.title = editing ? "Düzenlemeyi Bitir" : "Düzenle"
        case #selector(toggleSpellingAction(_:)): item.state = editor.isContinuousSpellCheckingEnabled ? .on : .off
        default: if Self.editOnly.contains(action) { return editing }
        }
        return true
    }
}


// MARK: - Düzenleyici araç çubuğu (Paragraf/Başlık, B I S, listeler, bağlantı, kod, görsel, tablo, Ω …)

extension MarkdownWindowController {
    private func sym(_ name: String, _ desc: String) -> NSImage {
        NSImage(systemSymbolName: name, accessibilityDescription: desc)
            ?? NSImage(systemSymbolName: "questionmark", accessibilityDescription: desc)!
    }

    private func barButton(_ symbol: String, _ tip: String, _ action: Selector) -> NSButton {
        let b = NSButton(image: sym(symbol, tip), target: self, action: action)
        b.bezelStyle = .accessoryBarAction
        b.showsBorderOnlyWhileMouseInside = true
        b.refusesFirstResponder = true
        b.toolTip = tip
        b.widthAnchor.constraint(equalToConstant: 28).isActive = true
        return b
    }

    /// Simgeli açılır menü düğmesi. items: (başlık, eylem, iletilecek değer); "-" ayraç.
    private func barMenu(_ symbol: String, _ tip: String, _ items: [(String, Selector?, Any?)]) -> NSPopUpButton {
        let p = NSPopUpButton(frame: .zero, pullsDown: true)
        p.isBordered = false
        p.refusesFirstResponder = true
        p.toolTip = tip
        (p.cell as? NSPopUpButtonCell)?.arrowPosition = .arrowAtBottom
        let head = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        head.image = sym(symbol, tip)
        p.menu?.addItem(head)
        for (t, a, obj) in items {
            if t == "-" { p.menu?.addItem(.separator()); continue }
            let mi = NSMenuItem(title: t, action: a, keyEquivalent: "")
            mi.target = self
            mi.representedObject = obj
            p.menu?.addItem(mi)
        }
        p.widthAnchor.constraint(equalToConstant: 40).isActive = true
        return p
    }

    private func barSeparator() -> NSView {
        let b = NSBox()
        b.boxType = .separator
        b.widthAnchor.constraint(equalToConstant: 1).isActive = true
        b.heightAnchor.constraint(equalToConstant: 18).isActive = true
        return b
    }

    fileprivate func buildEditorPane() {
        let block = NSPopUpButton(frame: .zero, pullsDown: false)
        block.addItems(withTitles: ["Paragraf", "Başlık 1", "Başlık 2", "Başlık 3", "Başlık 4", "Başlık 5", "Başlık 6"])
        block.target = self
        block.action = #selector(blockTypeChanged(_:))
        block.refusesFirstResponder = true
        block.toolTip = "Satır türü"
        block.widthAnchor.constraint(equalToConstant: 112).isActive = true
        blockPopup = block

        let langs: [(String, Selector?, Any?)] = [
            ("Düz metin", #selector(insertCodeBlock(_:)), ""), ("-", nil, nil),
            ("Bash / Kabuk", #selector(insertCodeBlock(_:)), "bash"), ("C#", #selector(insertCodeBlock(_:)), "csharp"),
            ("CSS", #selector(insertCodeBlock(_:)), "css"), ("HTML", #selector(insertCodeBlock(_:)), "html"),
            ("JavaScript", #selector(insertCodeBlock(_:)), "javascript"), ("JSON", #selector(insertCodeBlock(_:)), "json"),
            ("PHP", #selector(insertCodeBlock(_:)), "php"), ("Python", #selector(insertCodeBlock(_:)), "python"),
            ("SQL", #selector(insertCodeBlock(_:)), "sql"), ("Swift", #selector(insertCodeBlock(_:)), "swift"),
            ("TypeScript", #selector(insertCodeBlock(_:)), "typescript"), ("YAML", #selector(insertCodeBlock(_:)), "yaml"),
            ("-", nil, nil),
            ("Matematik formülü (KaTeX)", #selector(insertCodeBlock(_:)), "$$"),
        ]
        let tables: [(String, Selector?, Any?)] = [
            ("2 × 2 tablo", #selector(insertSizedTable(_:)), [2, 2]), ("3 × 3 tablo", #selector(insertSizedTable(_:)), [3, 3]),
            ("4 × 3 tablo", #selector(insertSizedTable(_:)), [4, 3]), ("5 × 5 tablo", #selector(insertSizedTable(_:)), [5, 5]),
            ("-", nil, nil),
            ("Satır Ekle", #selector(tableAddRow(_:)), nil), ("Sütun Ekle", #selector(tableAddColumn(_:)), nil),
            ("Satırı Sil", #selector(tableDeleteRow(_:)), nil),
            ("Tabloyu Hizala", #selector(tableAlign(_:)), nil),
        ]
        let chars = ["→", "←", "↑", "↓", "⇒", "✓", "✗", "•", "·", "—", "–", "…", "«", "»", "“", "”",
                     "€", "₺", "$", "£", "°", "±", "×", "÷", "≈", "≠", "≤", "≥", "∞", "©", "®", "™", "§", "¶",
                     "✅", "❌", "⚠️", "📌", "💡", "⭐"]
        var special: [(String, Selector?, Any?)] = chars.map { ($0, #selector(insertSpecialChar(_:)), $0) }
        special += [("-", nil, nil), ("Emoji ve Simgeler…", #selector(showCharacterPalette(_:)), nil)]
        let tools: [(String, Selector?, Any?)] = [
            ("Yazarken Yazım Denetimi", #selector(toggleSpellingAction(_:)), nil),
            ("Yazım Hatası Bul", #selector(checkSpellingAction(_:)), nil),
            ("-", nil, nil),
            ("BÜYÜK HARF", #selector(transformCase(_:)), 0), ("küçük harf", #selector(transformCase(_:)), 1),
            ("Baş Harfleri Büyük", #selector(transformCase(_:)), 2),
        ]

        let undo = barButton("arrow.uturn.backward", "Geri al (⌘Z)", #selector(undoAction(_:)))
        let redo = barButton("arrow.uturn.forward", "Yinele (⇧⌘Z)", #selector(redoAction(_:)))
        undoButton = undo; redoButton = redo

        let views: [NSView] = [
            barButton("sidebar.right", "Önizlemeyi gizle / göster", #selector(togglePreviewPane(_:))),
            barSeparator(), block, barSeparator(),
            barButton("bold", "Kalın (⌘B)", #selector(formatBold(_:))),
            barButton("italic", "İtalik (⌘I)", #selector(formatItalic(_:))),
            barButton("strikethrough", "Üstü çizili (⇧⌘X)", #selector(formatStrike(_:))),
            barButton("eraser", "Biçimi temizle", #selector(clearFormatting(_:))),
            barSeparator(),
            barButton("list.number", "Numaralı liste (⌥⌘N)", #selector(formatNumbered(_:))),
            barButton("list.bullet", "Madde işaretli liste (⇧⌘L)", #selector(formatBullet(_:))),
            barButton("checklist", "Görev listesi (⇧⌘T)", #selector(formatTask(_:))),
            barSeparator(),
            barButton("link", "Bağlantı (⌘K)", #selector(formatLink(_:))),
            barButton("quote.opening", "Alıntı (⌘')", #selector(formatQuote(_:))),
            barButton("chevron.left.forwardslash.chevron.right", "Satır içi kod (⇧⌘K)", #selector(formatCode(_:))),
            barMenu("curlybraces.square", "Kod bloğu", langs),
            mermaidButton(),
            barMenu("photo", "Görsel", [("Dosyadan Görsel…", #selector(insertImageFile(_:)), nil),
                                        ("Bağlantıdan Görsel", #selector(insertImageURL(_:)), nil)]),
            barMenu("tablecells", "Tablo", tables),
            barMenu("character", "Özel karakter", special),
            barButton("minus", "Yatay çizgi", #selector(insertRule(_:))),
            barSeparator(), undo, redo,
            barMenu("textformat.abc.dottedunderline", "Yazım ve harf", tools),
        ]
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.spacing = 2
        stack.alignment = .centerY
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
        stack.setClippingResistancePriority(.defaultLow, for: .horizontal)
        stack.setHuggingPriority(.defaultLow, for: .horizontal)
        // Dar pencerede önce az kullanılanlar gizlensin (geri al/yinele, başlık, B/I, listeler kalır)
        let order = ["Yazım ve harf", "Özel karakter", "Yatay çizgi", "Biçimi temizle", "Üstü çizili (⇧⌘X)",
                     "Görev listesi (⇧⌘T)", "Görsel", "Satır içi kod (⇧⌘K)", "Alıntı (⌘')", "Tablo", "Kod bloğu"]
        for v in views {
            if let tip = v.toolTip, let i = order.firstIndex(of: tip) {
                stack.setVisibilityPriority(.init(rawValue: 100 + Float(i) * 50), for: v)
            }
        }

        let line = NSBox()
        line.boxType = .separator
        for v in [stack, line, editorScroll] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            editorPane.addSubview(v)
        }
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: editorPane.topAnchor),
            stack.leadingAnchor.constraint(equalTo: editorPane.leadingAnchor),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: editorPane.trailingAnchor),
            stack.heightAnchor.constraint(equalToConstant: 34),
            line.topAnchor.constraint(equalTo: stack.bottomAnchor),
            line.leadingAnchor.constraint(equalTo: editorPane.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: editorPane.trailingAnchor),
            editorScroll.topAnchor.constraint(equalTo: line.bottomAnchor),
            editorScroll.leadingAnchor.constraint(equalTo: editorPane.leadingAnchor),
            editorScroll.trailingAnchor.constraint(equalTo: editorPane.trailingAnchor),
            editorScroll.bottomAnchor.constraint(equalTo: editorPane.bottomAnchor),
            editorPane.widthAnchor.constraint(greaterThanOrEqualToConstant: 240),
        ])
    }

    private func mermaidButton() -> NSPopUpButton {
        let p = barMenu("point.3.connected.trianglepath.dotted", "Mermaid diyagramı", [])
        for mi in Self.mermaidMenuItems(target: self) { p.menu?.addItem(mi) }
        return p
    }

    fileprivate func updateBarState() {
        undoButton?.isEnabled = editor.undoManager?.canUndo ?? false
        redoButton?.isEnabled = editor.undoManager?.canRedo ?? false
        let s = editor.string as NSString
        let lr = s.lineRange(for: NSRange(location: min(editor.selectedRange().location, s.length), length: 0))
        let line = s.substring(with: lr)
        var level = 0
        for ch in line { if ch == "#" { level += 1 } else { break } }
        let after = line.dropFirst(level).first
        if level > 6 || !(after == " " || after == "\t") { level = 0 }
        blockPopup?.selectItem(at: level)
    }

    func textViewDidChangeSelection(_ notification: Notification) { if editing { updateBarState() } }

    // MARK: Eylemler

    @objc fileprivate func togglePreviewPane(_ sender: Any?) {
        webView.isHidden.toggle()
        split.adjustSubviews()
        if !webView.isHidden { split.setPosition(split.bounds.width / 2, ofDividerAt: 0); render(keepScroll: true) }
    }

    @objc fileprivate func blockTypeChanged(_ sender: NSPopUpButton) {
        let level = sender.indexOfSelectedItem
        let p = level == 0 ? "" : String(repeating: "#", count: level) + " "
        linePrefix(has: "(?!)", strip: #"^#{1,6}[ \t]+"#) { _ in p }
        window?.makeFirstResponder(editor)
    }

    @objc fileprivate func clearFormatting(_ sender: Any?) {
        guard editing else { return }
        var r = editor.selectedRange()
        let s = editor.string as NSString
        if r.length == 0 { r = s.lineRange(for: r); if s.substring(with: r).hasSuffix("\n") { r.length -= 1 } }
        var t = s.substring(with: r)
        for (pattern, tpl) in [(#"\*\*|__|~~|`"#, ""),
                               (#"(?<![\p{L}\p{N}\\])[*_](?=\S)|(?<=\S)[*_](?![\p{L}\p{N}])"#, ""),
                               (#"!?\[([^\]]*)\]\([^)]*\)"#, "$1")] {
            t = (try! NSRegularExpression(pattern: pattern)).stringByReplacingMatches(
                in: t, range: NSRange(location: 0, length: (t as NSString).length), withTemplate: tpl)
        }
        replace(r, with: t, select: NSRange(location: r.location, length: (t as NSString).length))
    }

    @objc fileprivate func insertCodeBlock(_ sender: NSMenuItem) {
        guard editing else { return }
        let lang = sender.representedObject as? String ?? ""
        let s = editor.string as NSString
        let r = editor.selectedRange()
        var body = s.substring(with: r)
        let atStart = r.location == s.lineRange(for: NSRange(location: r.location, length: 0)).location
        let open = lang == "$$" ? "$$" : "```" + lang
        let close = lang == "$$" ? "$$" : "```"
        if body.isEmpty && lang == "mermaid" { body = "flowchart TD\n    A[Başla] --> B{Karar}\n    B -->|Evet| C[Bitir]" }
        if body.isEmpty && lang == "$$" { body = "E = mc^2" }
        let pre = (atStart ? "" : "\n") + open + "\n"
        replace(r, with: pre + body + "\n" + close + "\n",
                select: NSRange(location: r.location + (pre as NSString).length, length: (body as NSString).length))
        window?.makeFirstResponder(editor)
    }

    private func relativePath(to url: URL) -> String {
        let base = fileURL.deletingLastPathComponent().standardizedFileURL.pathComponents
        let target = url.standardizedFileURL.pathComponents
        var i = 0
        while i < min(base.count, target.count) && base[i] == target[i] { i += 1 }
        if i <= 1 { return url.path }
        return (Array(repeating: "..", count: base.count - i) + target[i...]).joined(separator: "/")
    }

    @objc fileprivate func insertImageFile(_ sender: Any?) {
        guard editing, let w = window else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        panel.directoryURL = fileURL.deletingLastPathComponent()
        panel.message = "Eklenecek görselleri seçin (yol, bu dosyaya göre göreli yazılır)"
        panel.beginSheetModal(for: w) { [weak self] resp in
            guard let self, resp == .OK else { return }
            let r = self.editor.selectedRange()
            let text = panel.urls.map { "![\($0.deletingPathExtension().lastPathComponent)](<\(self.relativePath(to: $0))>)" }
                .joined(separator: "\n")
            self.replace(r, with: text, select: NSRange(location: r.location + (text as NSString).length, length: 0))
            w.makeFirstResponder(self.editor)
        }
    }

    @objc fileprivate func insertImageURL(_ sender: Any?) {
        guard editing else { return }
        let r = editor.selectedRange()
        let sel = (editor.string as NSString).substring(with: r)
        let alt = sel.isEmpty ? "açıklama" : sel
        let text = "![\(alt)](https://)"
        replace(r, with: text, select: NSRange(location: r.location + (alt as NSString).length + 4, length: 8))
        window?.makeFirstResponder(editor)
    }

    @objc fileprivate func insertSpecialChar(_ sender: NSMenuItem) {
        guard editing, let c = sender.representedObject as? String else { return }
        let r = editor.selectedRange()
        replace(r, with: c, select: NSRange(location: r.location + (c as NSString).length, length: 0))
        window?.makeFirstResponder(editor)
    }

    @objc fileprivate func showCharacterPalette(_ sender: Any?) {
        window?.makeFirstResponder(editor)
        NSApp.orderFrontCharacterPalette(nil)
    }

    @objc fileprivate func undoAction(_ sender: Any?) { editor.undoManager?.undo(); updateBarState() }
    @objc fileprivate func redoAction(_ sender: Any?) { editor.undoManager?.redo(); updateBarState() }

    @objc fileprivate func toggleSpellingAction(_ sender: Any?) {
        editor.isContinuousSpellCheckingEnabled.toggle()
        UserDefaults.standard.set(editor.isContinuousSpellCheckingEnabled, forKey: "mdSpellCheck")
    }
    @objc fileprivate func checkSpellingAction(_ sender: Any?) {
        window?.makeFirstResponder(editor)
        editor.checkSpelling(nil)
    }

    @objc fileprivate func transformCase(_ sender: NSMenuItem) {
        guard editing else { return }
        var r = editor.selectedRange()
        if r.length == 0 { r = editor.selectionRange(forProposedRange: r, granularity: .selectByWord) }
        let t = (editor.string as NSString).substring(with: r)
        let tr = Locale(identifier: "tr_TR")
        let out: String
        switch sender.representedObject as? Int ?? 0 {
        case 1: out = t.lowercased(with: tr)
        case 2: out = t.capitalized(with: tr)
        default: out = t.uppercased(with: tr)
        }
        replace(r, with: out, select: NSRange(location: r.location, length: (out as NSString).length))
    }

    // MARK: Tablo

    @objc fileprivate func insertSizedTable(_ sender: NSMenuItem) {
        guard let size = sender.representedObject as? [Int], size.count == 2 else { return }
        let cols = size[0], rows = size[1]
        let header = "| " + (1...cols).map { "Başlık \($0)" }.joined(separator: " | ") + " |"
        let sep = "| " + Array(repeating: "---", count: cols).joined(separator: " | ") + " |"
        let row = "| " + Array(repeating: "   ", count: cols).joined(separator: " | ") + " |"
        insertBlock(([header, sep] + Array(repeating: row, count: max(1, rows - 1))).joined(separator: "\n"))
        window?.makeFirstResponder(editor)
    }

    private struct TableInfo { var range: NSRange; var rows: [[String]]; var caretRow: Int; var trailingNL: Bool }

    private func currentTable() -> TableInfo? {
        let s = editor.string as NSString
        let caretLine = s.lineRange(for: NSRange(location: min(editor.selectedRange().location, s.length), length: 0))
        func isRow(_ r: NSRange) -> Bool { r.length > 0 && s.substring(with: r).trimmingCharacters(in: .whitespaces).hasPrefix("|") }
        guard isRow(caretLine) else { return nil }
        var start = caretLine, end = caretLine, caretRow = 0
        while start.location > 0 {
            let prev = s.lineRange(for: NSRange(location: start.location - 1, length: 0))
            guard isRow(prev) else { break }
            start = prev; caretRow += 1
        }
        while NSMaxRange(end) < s.length {
            let next = s.lineRange(for: NSRange(location: NSMaxRange(end), length: 0))
            guard isRow(next) else { break }
            end = next
        }
        let range = NSRange(location: start.location, length: NSMaxRange(end) - start.location)
        var text = s.substring(with: range)
        let trailingNL = text.hasSuffix("\n")
        if trailingNL { text.removeLast() }
        let rows = text.components(separatedBy: "\n").map { line -> [String] in
            var t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("|") { t.removeFirst() }
            if t.hasSuffix("|") && !t.hasSuffix("\\|") { t.removeLast() }
            // \| kaçışlı çizgileri bölme
            var cells: [String] = [], cur = "", prev: Character = " "
            for ch in t {
                if ch == "|" && prev != "\\" { cells.append(cur); cur = "" } else { cur.append(ch) }
                prev = ch
            }
            cells.append(cur)
            return cells.map { $0.trimmingCharacters(in: .whitespaces) }
        }
        return TableInfo(range: range, rows: rows, caretRow: caretRow, trailingNL: trailingNL)
    }

    private static func isSepCell(_ c: String) -> Bool { c.range(of: #"^:?-+:?$"#, options: .regularExpression) != nil }

    /// Tabloyu sütun genişliklerine göre hizalayıp yazar; imleç `caretRow` satırının ilk hücresine gider.
    private func writeTable(_ t: TableInfo, rows inRows: [[String]], caretRow: Int) {
        let cols = inRows.map(\.count).max() ?? 1
        let rows = inRows.map { $0 + Array(repeating: "", count: cols - $0.count) }
        let sepRows = Set(rows.indices.filter { i in rows[i].allSatisfy { Self.isSepCell($0) || $0.isEmpty } && rows[i].contains(where: Self.isSepCell) })
        var widths = Array(repeating: 3, count: cols)
        for (i, r) in rows.enumerated() where !sepRows.contains(i) {
            for (j, c) in r.enumerated() { widths[j] = max(widths[j], c.count) }
        }
        let lines = rows.enumerated().map { i, r -> String in
            let cells = r.enumerated().map { j, c -> String in
                if sepRows.contains(i) {
                    let cc = c.isEmpty ? "---" : c
                    let l = cc.hasPrefix(":"), rt = cc.hasSuffix(":") && cc.count > 1
                    return (l ? ":" : "") + String(repeating: "-", count: widths[j] - (l ? 1 : 0) - (rt ? 1 : 0)) + (rt ? ":" : "")
                }
                return c + String(repeating: " ", count: widths[j] - c.count)
            }
            return "| " + cells.joined(separator: " | ") + " |"
        }
        let text = lines.joined(separator: "\n") + (t.trailingNL ? "\n" : "")
        let row = max(0, min(caretRow, lines.count - 1))
        let offset = lines[..<row].reduce(0) { $0 + ($1 as NSString).length + 1 }
        replace(t.range, with: text, select: NSRange(location: t.range.location + offset + 2, length: 0))
        window?.makeFirstResponder(editor)
    }

    private func tableOrBeep() -> TableInfo? {
        guard editing, let t = currentTable() else {
            if editing { NSSound.beep(); window?.subtitle = "İmleç bir tablo satırında değil" }
            return nil
        }
        return t
    }

    @objc fileprivate func tableAlign(_ sender: Any?) {
        guard let t = tableOrBeep() else { return }
        writeTable(t, rows: t.rows, caretRow: t.caretRow)
    }

    @objc fileprivate func tableAddRow(_ sender: Any?) {
        guard let t = tableOrBeep() else { return }
        var rows = t.rows
        let cols = rows.map(\.count).max() ?? 1
        // Başlıktayken ayraç satırının altına ekle
        var at = t.caretRow + 1
        if at < rows.count, rows[at].contains(where: Self.isSepCell) { at += 1 }
        rows.insert(Array(repeating: "", count: cols), at: min(at, rows.count))
        writeTable(t, rows: rows, caretRow: at)
    }

    @objc fileprivate func tableDeleteRow(_ sender: Any?) {
        guard let t = tableOrBeep(), t.rows.count > 2 else { NSSound.beep(); return }
        var rows = t.rows
        if rows[t.caretRow].contains(where: Self.isSepCell) || t.caretRow == 0 { NSSound.beep(); return }
        rows.remove(at: t.caretRow)
        writeTable(t, rows: rows, caretRow: min(t.caretRow, rows.count - 1))
    }

    @objc fileprivate func tableAddColumn(_ sender: Any?) {
        guard let t = tableOrBeep() else { return }
        let cols = t.rows.map(\.count).max() ?? 1
        let rows = t.rows.enumerated().map { i, r -> [String] in
            let padded = r + Array(repeating: "", count: cols - r.count)
            if r.contains(where: Self.isSepCell) { return padded + ["---"] }
            return padded + [i == 0 ? "Başlık \(cols + 1)" : ""]
        }
        writeTable(t, rows: rows, caretRow: t.caretRow)
    }
}


// MARK: - Mermaid (PNG dışa aktarma, şablonlar)

extension MarkdownWindowController {
    fileprivate func saveSnapshot(_ body: [String: Any]) {
        let num = { (k: String) in (body[k] as? NSNumber)?.doubleValue ?? 0 }
        let z = webView.pageZoom
        let rect = NSRect(x: num("x") * z, y: num("y") * z, width: num("w") * z, height: num("h") * z)
        let closeAfter = body["closeAfter"] as? Bool ?? false
        let name = body["name"] as? String ?? "diyagram.png"
        guard rect.width > 4, rect.height > 4 else { return }
        let cfg = WKSnapshotConfiguration()
        cfg.rect = rect
        cfg.afterScreenUpdates = true
        webView.takeSnapshot(with: cfg) { [weak self] image, error in
            guard let self else { return }
            self.webView.evaluateJavaScript(closeAfter ? "SvS.closeDiagram()" : "SvS.snapshotDone()")
            guard let image, let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(using: .png, properties: [:]), let w = self.window else {
                if let error { NSAlert(error: error).runModal() }
                return
            }
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.png]
            panel.nameFieldStringValue = self.fileURL.deletingPathExtension().lastPathComponent + "-" + name
            panel.directoryURL = self.fileURL.deletingLastPathComponent()
            panel.beginSheetModal(for: w) { resp in
                guard resp == .OK, let url = panel.url else { return }
                do { try png.write(to: url) } catch { NSAlert(error: error).runModal() }
            }
        }
    }

    static let mermaidTemplates: [(String, String)] = [
        ("Akış Şeması", """
        flowchart TD
            A[Başla] --> B{Koşul sağlandı mı?}
            B -->|Evet| C[İşlemi yap]
            B -->|Hayır| D[Diğer işlem]
            C --> E[Bitir]
            D --> E
        """),
        ("Sıralama Diyagramı", """
        sequenceDiagram
            actor K as Kullanıcı
            participant U as Uygulama
            participant S as Sunucu
            K->>U: Giriş yap
            U->>S: Kimlik doğrula
            S-->>U: Oturum anahtarı
            U-->>K: Hoş geldiniz
        """),
        ("Sınıf Diyagramı", """
        classDiagram
            class Personel {
                +String ad
                +Date iseGiris
                +izinHesapla() int
            }
            class Departman {
                +String ad
            }
            Departman "1" --> "*" Personel : çalışır
        """),
        ("Durum Diyagramı", """
        stateDiagram-v2
            state "Onaylandı" as Onaylandi
            [*] --> Taslak
            Taslak --> Onayda : gönder
            Onayda --> Onaylandi : onayla
            Onayda --> Taslak : reddet
            Onaylandi --> [*]
        """),
        ("Varlık-İlişki (ER)", """
        erDiagram
            FIRMA ||--o{ TEKLIF : verir
            TEKLIF ||--|{ TEKLIF_KALEMI : icerir
            FIRMA {
                int id
                string ad
            }
            TEKLIF {
                int id
                date tarih
            }
        """),
        ("Gantt Planı", """
        gantt
            title Proje planı
            dateFormat YYYY-MM-DD
            section Hazırlık
            Analiz        :a1, 2026-01-05, 7d
            Tasarım       :a2, after a1, 5d
            section Geliştirme
            Kodlama       :b1, after a2, 14d
            Test          :b2, after b1, 5d
        """),
        ("Pasta Grafiği", """
        pie title Dağılım
            "Geliştirme" : 45
            "Test" : 25
            "Yönetim" : 30
        """),
        ("Zihin Haritası", """
        mindmap
          root((Proje))
            Teklif
              Fiyat
              Süre
            Ekip
              Yazılım
              Tasarım
        """),
        ("Zaman Çizelgesi", """
        timeline
            title Yol haritası
            2026 Ç1 : Analiz : Tasarım
            2026 Ç2 : Geliştirme
            2026 Ç3 : Yayın
        """),
        ("Kullanıcı Yolculuğu", """
        journey
            title Müşteri süreci
            section Teklif
              Talep gönderir: 4: Müşteri
              Teklif alır: 3: Müşteri, Satış
            section Sözleşme
              İmzalar: 5: Müşteri
        """),
        ("Git Grafiği", """
        gitGraph
            commit
            branch gelistirme
            commit
            commit
            checkout main
            merge gelistirme
            commit
        """),
    ]

    static func mermaidMenuItems(target: AnyObject?) -> [NSMenuItem] {
        mermaidTemplates.enumerated().map { i, t in
            let mi = NSMenuItem(title: t.0, action: #selector(insertMermaidTemplate(_:)), keyEquivalent: "")
            mi.tag = i
            mi.target = target
            return mi
        }
    }

    @objc func insertMermaidTemplate(_ sender: NSMenuItem) {
        guard editing, Self.mermaidTemplates.indices.contains(sender.tag) else { return }
        let code = Self.mermaidTemplates[sender.tag].1
        if isMermaidFile {
            // .mmd dosyasında çit yok: şablonu doğrudan yaz
            let r = editor.selectedRange()
            replace(r, with: code, select: NSRange(location: r.location, length: (code as NSString).length))
        } else {
            let s = editor.string as NSString
            let r = editor.selectedRange()
            let atStart = r.location == s.lineRange(for: NSRange(location: r.location, length: 0)).location
            let pre = (atStart ? "" : "\n") + "```mermaid\n"
            replace(r, with: pre + code + "\n```\n",
                    select: NSRange(location: r.location + (pre as NSString).length, length: (code as NSString).length))
        }
        window?.makeFirstResponder(editor)
    }
}
