import AppKit
import SwiftUI
import FinderSync
import Combine
import UniformTypeIdentifiers

/// Ana uygulama: Finder uzantısını taşır, Markdown görüntüleyicidir ve güncellemeleri denetler.
///  • .md dosyasıyla açılırsa yalnızca görüntüleyici pencereleri açılır.
///  • Doğrudan açılırsa (veya uzantı güncelleme bulursa) durum penceresi görünür.
@main @MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }

    static let markdownType = UTType("net.daringfireball.markdown") ?? UTType(filenameExtension: "md") ?? .plainText
    let updater = Updater(.init(repo: "BibsDev/SvS.yenidosya", plistPath: "Resources/App-Info.plist", needsAdmin: false))
    private var statusWindow: NSWindow?
    private var openedSomething = false

    func applicationWillFinishLaunching(_ n: Notification) {
        NSApp.mainMenu = buildMainMenu()
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        // Belge veya adresle açılmadıysa durum penceresini göster.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, !self.openedSomething else { return }
            self.showStatus(nil)
        }
        Task { await updater.check() }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        openedSomething = true
        for url in urls {
            if url.isFileURL {
                MarkdownWindowController.show(url)
            } else if url.scheme == "svs-yenidosya" {
                // Finder uzantısı yeni sürüm bulduğunda: svs-yenidosya://update
                showStatus(nil)
                Task { await updater.check() }
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showStatus(nil) }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        for w in MarkdownWindowController.open where !w.confirmClose() { return .terminateCancel }
        return .terminateNow
    }

    // MARK: Pencereler

    @objc func showStatus(_ sender: Any?) {
        if statusWindow == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: StatusView(updater: updater)))
            w.title = "SvS.yenidosya"
            w.styleMask.remove(.resizable)
            w.isReleasedWhenClosed = false
            w.center()
            statusWindow = w
        }
        statusWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func openDocument(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [Self.markdownType, .plainText] + ["mmd", "mermaid"].compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = true
        panel.message = "Görüntülenecek Markdown / Mermaid dosyalarını seçin"
        guard panel.runModal() == .OK else { return }
        panel.urls.forEach { MarkdownWindowController.show($0) }
    }

    @objc func checkForUpdates(_ sender: Any?) {
        showStatus(nil)
        Task { await updater.check() }
    }

    // MARK: Menü

    private func buildMainMenu() -> NSMenu {
        let main = NSMenu()
        func add(_ menu: NSMenu, _ title: String, _ action: Selector?, _ key: String = "",
                 _ mods: NSEvent.ModifierFlags = .command, tag: Int = 0) {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            i.tag = tag
            menu.addItem(i)
        }
        func submenu(_ title: String) -> NSMenu {
            let m = NSMenu(title: title)
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = m
            main.addItem(item)
            return m
        }

        let app = submenu("SvS.yenidosya")
        add(app, "SvS.yenidosya Hakkında", #selector(NSApplication.orderFrontStandardAboutPanel(_:)))
        add(app, "Güncellemeleri Denetle…", #selector(checkForUpdates(_:)))
        add(app, "Durum ve Ayarlar", #selector(showStatus(_:)), ",")
        app.addItem(.separator())
        add(app, "SvS.yenidosya'yı Gizle", #selector(NSApplication.hide(_:)), "h")
        add(app, "Diğerlerini Gizle", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option])
        app.addItem(.separator())
        add(app, "SvS.yenidosya'dan Çık", #selector(NSApplication.terminate(_:)), "q")

        let file = submenu("Dosya")
        add(file, "Aç…", #selector(openDocument(_:)), "o")
        file.addItem(.separator())
        add(file, "Kapat", #selector(NSWindow.performClose(_:)), "w")
        add(file, "Kaydet", #selector(MarkdownWindowController.saveDocument(_:)), "s")
        file.addItem(.separator())
        add(file, "Düzenle", #selector(MarkdownWindowController.toggleEditing(_:)), "e")
        add(file, "Başka Uygulamada Aç", #selector(MarkdownWindowController.openInEditor(_:)), "e", [.command, .option])
        add(file, "Finder'da Göster", #selector(MarkdownWindowController.revealInFinder(_:)), "r", [.command, .shift])
        file.addItem(.separator())
        add(file, "HTML Olarak Kaydet…", #selector(MarkdownWindowController.exportHTML(_:)), "s", [.command, .shift])
        add(file, "Yazdır / PDF…", #selector(MarkdownWindowController.printDocument(_:)), "p")

        let edit = submenu("Düzen")
        add(edit, "Geri Al", Selector(("undo:")), "z")
        add(edit, "Yinele", Selector(("redo:")), "z", [.command, .shift])
        edit.addItem(.separator())
        add(edit, "Kes", #selector(NSText.cut(_:)), "x")
        add(edit, "Kopyala", #selector(NSText.copy(_:)), "c")
        add(edit, "Yapıştır", #selector(NSText.paste(_:)), "v")
        add(edit, "Tümünü Seç", #selector(NSText.selectAll(_:)), "a")
        edit.addItem(.separator())
        add(edit, "Bul…", #selector(MarkdownWindowController.performFindPanelAction(_:)), "f", tag: 1)
        add(edit, "Sonrakini Bul", #selector(MarkdownWindowController.performFindPanelAction(_:)), "g", tag: 2)
        add(edit, "Öncekini Bul", #selector(MarkdownWindowController.performFindPanelAction(_:)), "g", [.command, .shift], tag: 3)

        let format = MarkdownWindowController.formatMenu()
        let formatItem = NSMenuItem(title: "Biçim", action: nil, keyEquivalent: "")
        formatItem.submenu = format
        main.addItem(formatItem)

        let view = submenu("Görünüm")
        add(view, "İçindekiler", #selector(MarkdownWindowController.toggleTOC(_:)), "s", [.command, .option])
        add(view, "Satır Sonlarını Koru", #selector(MarkdownWindowController.toggleBreaks(_:)), "l", [.command, .option])
        view.addItem(.separator())
        add(view, "Büyüt", #selector(MarkdownWindowController.zoomIn(_:)), "+")
        add(view, "Küçült", #selector(MarkdownWindowController.zoomOut(_:)), "-")
        add(view, "Gerçek Boyut", #selector(MarkdownWindowController.zoomReset(_:)), "0")
        view.addItem(.separator())
        add(view, "Tema: Sistemle Aynı", #selector(MarkdownWindowController.setThemeAction(_:)), tag: 0)
        add(view, "Tema: Açık", #selector(MarkdownWindowController.setThemeAction(_:)), tag: 1)
        add(view, "Tema: Koyu", #selector(MarkdownWindowController.setThemeAction(_:)), tag: 2)
        view.addItem(.separator())
        add(view, "Yenile", #selector(MarkdownWindowController.reloadDocument(_:)), "r")
        add(view, "Tam Ekran", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control])

        let window = submenu("Pencere")
        add(window, "Küçült", #selector(NSWindow.performMiniaturize(_:)), "m")
        add(window, "Yakınlaştır", #selector(NSWindow.performZoom(_:)))
        add(window, "Tümünü Öne Getir", #selector(NSApplication.arrangeInFront(_:)))
        NSApp.windowsMenu = window
        return main
    }
}

// MARK: - Durum penceresi

struct StatusView: View {
    @ObservedObject var updater: Updater
    @State private var enabled = FIFinderSyncController.isExtensionEnabled
    @State private var isDefaultViewer = false
    private let timer = Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 16) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable().frame(width: 84, height: 84)
            VStack(spacing: 2) {
                Text("SvS.yenidosya").font(.title2.bold())
                Text("Sürüm \(updater.current)").font(.caption).foregroundStyle(.secondary)
            }
            Text("Finder'da sağ tıklayın → **Yeni Dosya**, **Terminal**, **Adrese Git…** ve daha fazlası.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Image(systemName: enabled ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .foregroundStyle(enabled ? .green : .orange)
                Text(enabled ? "Finder uzantısı etkin" : "Finder uzantısı kapalı").bold()
            }
            .padding(.vertical, 8).padding(.horizontal, 14)
            .background(Capsule().fill(Color.secondary.opacity(0.12)))

            if !enabled {
                Button("Finder Uzantısını Etkinleştir…") { FIFinderSyncController.showExtensionManagementInterface() }
                    .controlSize(.large)
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Markdown Görüntüleyici", systemImage: "doc.richtext").font(.headline)
                    Text("İçindekiler, kod renklendirme, tablolar, görev listeleri, matematik (KaTeX), Mermaid diyagramları, canlı yenileme, arama, PDF/HTML.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Markdown Dosyası Aç…") { (NSApp.delegate as? AppDelegate)?.openDocument(nil) }
                        Spacer()
                        if isDefaultViewer {
                            Label("Varsayılan", systemImage: "checkmark").font(.caption).foregroundStyle(.green)
                        } else {
                            Button(".md için varsayılan yap") { makeDefault() }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label("Güncellemeler", systemImage: "arrow.triangle.2.circlepath").font(.headline)
                        Spacer()
                        if updater.checking || updater.updating { ProgressView().controlSize(.small) }
                    }
                    if updater.updateAvailable, let v = updater.latest {
                        Text("Yeni sürüm var: **\(v)** (kurulu: \(updater.current))")
                        HStack {
                            Button("Şimdi Güncelle") { Task { await updater.update() } }
                                .keyboardShortcut(.defaultAction)
                                .disabled(updater.updating)
                            Button("GitHub'da Gör") { NSWorkspace.shared.open(updater.repoURL) }
                        }
                    } else if let v = updater.latest {
                        Text("Güncel (\(v))").foregroundStyle(.secondary)
                    }
                    if let t = updater.lastCheck {
                        Text("Son denetim: \(t.formatted(date: .omitted, time: .standard))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let s = updater.status {
                        Text(s).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Button("Şimdi Denetle") { Task { await updater.check() } }
                        .disabled(updater.checking || updater.updating)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }
        }
        .padding(24)
        .frame(width: 420)
        .onAppear(perform: refreshDefault)
        .onReceive(timer) { _ in
            enabled = FIFinderSyncController.isExtensionEnabled
            refreshDefault()
        }
    }

    private func refreshDefault() {
        let probe = URL(fileURLWithPath: "/tmp/svs-probe.md")
        let app = NSWorkspace.shared.urlForApplication(toOpen: AppDelegate.markdownType)
            ?? NSWorkspace.shared.urlForApplication(toOpen: probe)
        isDefaultViewer = app?.standardizedFileURL == Bundle.main.bundleURL.standardizedFileURL
    }

    private func makeDefault() {
        NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpen: AppDelegate.markdownType) { error in
            DispatchQueue.main.async {
                if let error { NSAlert(error: error).runModal() }
                refreshDefault()
            }
        }
    }
}
