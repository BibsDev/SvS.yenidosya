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
                                      WKScriptMessageHandler, NSToolbarDelegate, NSSearchFieldDelegate {
    static var open: [MarkdownWindowController] = []

    let fileURL: URL
    private let webView: DropWebView
    private let viewerURL = Bundle.main.url(forResource: "viewer", withExtension: "html", subdirectory: "Viewer")
    private var ready = false
    private var watcher: DispatchSourceFileSystemObject?
    private var reloadPending = false
    private let searchItem = NSSearchToolbarItem(itemIdentifier: .init("search"))

    private var showTOC: Bool {
        get { UserDefaults.standard.object(forKey: "mdShowTOC") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "mdShowTOC") }
    }
    private var theme: String {
        get { UserDefaults.standard.string(forKey: "mdTheme") ?? "auto" }
        set { UserDefaults.standard.set(newValue, forKey: "mdTheme") }
    }
    private var zoom: Double {
        get { UserDefaults.standard.object(forKey: "mdZoom") as? Double ?? 1.0 }
        set { UserDefaults.standard.set(newValue, forKey: "mdZoom") }
    }

    static let textExtensions: Set<String> = ["md", "markdown", "mdown", "mkd", "mkdn", "mdx", "txt", "text"]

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
        webView.pageZoom = zoom
        webView.setValue(false, forKey: "drawsBackground")
        window.contentView = webView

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
        let args = [readText(), base]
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
            self?.render(keepScroll: true)
        }
    }

    // MARK: Web görünümü

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        switch type {
        case "ready":
            ready = true
            webView.evaluateJavaScript("SvS.setTheme('\(theme)'); SvS.setTOC(\(showTOC))")
            render(keepScroll: false)
        case "stats":
            let words = body["words"] as? Int ?? 0, minutes = body["minutes"] as? Int ?? 0
            let nf = NumberFormatter(); nf.numberStyle = .decimal; nf.locale = Locale(identifier: "tr_TR")
            window?.subtitle = "\(nf.string(from: NSNumber(value: words)) ?? "\(words)") kelime · ~\(minutes) dk okuma"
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
    @objc func zoomIn(_ sender: Any?) { setZoom(min(zoom + 0.1, 3)) }
    @objc func zoomOut(_ sender: Any?) { setZoom(max(zoom - 0.1, 0.5)) }
    @objc func zoomReset(_ sender: Any?) { setZoom(1) }
    private func setZoom(_ z: Double) { zoom = (z * 10).rounded() / 10; webView.pageZoom = zoom }

    @objc func setThemeAction(_ sender: NSMenuItem) {
        theme = ["auto", "light", "dark"][max(0, min(2, sender.tag))]
        webView.evaluateJavaScript("SvS.setTheme('\(theme)')")
    }
    @objc func reloadDocument(_ sender: Any?) { render(keepScroll: true) }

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
            #toc{display:none} body{display:block;background:\(dark ? "#0d1117" : "#fff")}</style></head>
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

    func windowWillClose(_ notification: Notification) {
        watcher?.cancel()
        watcher = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "svs")
        MarkdownWindowController.open.removeAll { $0 === self }
    }

    // MARK: Araç çubuğu

    private enum TB {
        static let toc = NSToolbarItem.Identifier("toc")
        static let zoom = NSToolbarItem.Identifier("zoom")
        static let theme = NSToolbarItem.Identifier("theme")
        static let share = NSToolbarItem.Identifier("share")
        static let search = NSToolbarItem.Identifier("search")
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [TB.toc, .flexibleSpace, TB.zoom, TB.theme, TB.share, TB.search]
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
                                                 ("Düzenleyicide Aç", #selector(openInEditor(_:))),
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
}
