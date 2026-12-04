import AppKit
import Combine
import SwiftUI

/// GitHub'daki `main` dalında bulunan Info.plist'in sürümünü uygulamanın sürümüyle karşılaştırır.
/// Yeni sürüm varsa kaynak kodu indirir, derler ve kurulum betiğini çalıştırır.
/// (SvS.Batarya ve SvS.yenidosya'da aynı dosya kullanılır.)
@MainActor
final class Updater: ObservableObject {
    struct Config {
        let repo: String          // "BibsDev/SvS.yenidosya"
        let plistPath: String     // depoda sürümü taşıyan Info.plist
        let needsAdmin: Bool      // kurulum betiği sudo istiyor mu
    }

    @Published private(set) var latest: String?
    @Published private(set) var checking = false
    @Published private(set) var updating = false
    @Published private(set) var status: String?
    @Published private(set) var lastCheck: Date?

    let config: Config
    private var timer: Timer?
    static let logURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/\(Bundle.main.bundleIdentifier ?? "svs")-update.log")

    init(_ config: Config) { self.config = config }

    var current: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0" }
    var updateAvailable: Bool { latest.map { Self.compare($0, current) > 0 } ?? false }
    var repoURL: URL { URL(string: "https://github.com/\(config.repo)")! }

    /// "1.10" > "1.9" gibi sayısal karşılaştırma: >0 a daha yeni.
    nonisolated static func compare(_ a: String, _ b: String) -> Int {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }, pb = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0, y = i < pb.count ? pb[i] : 0
            if x != y { return x > y ? 1 : -1 }
        }
        return 0
    }

    /// Açılışta ve belirli aralıklarla kontrol eder; yeni bir sürüm ilk kez görülünce `onNew` çağrılır.
    func startPeriodicChecks(every interval: TimeInterval = 6 * 3600, onNew: @escaping (String) -> Void) {
        let run: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                await self.check()
                if self.updateAvailable, let v = self.latest {
                    let key = "SvSUpdateNotified"
                    if UserDefaults.standard.string(forKey: key) != v {
                        UserDefaults.standard.set(v, forKey: key)
                        onNew(v)
                    }
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: run)
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { _ in
            MainActor.assumeIsolated { run() }
        }
    }

    func check() async {
        guard !checking else { return }
        checking = true
        defer { checking = false }
        // raw.githubusercontent.com dosyaları ~5 dk önbellekte tutar; sorgu parametresi her seferinde taze sürümü getirir.
        let url = URL(string: "https://raw.githubusercontent.com/\(config.repo)/main/\(config.plistPath)?t=\(Int(Date().timeIntervalSince1970))")!
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.setValue("SvS-Updater", forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let v = plist["CFBundleShortVersionString"] as? String else {
                status = "Sürüm bilgisi okunamadı."
                return
            }
            latest = v
            lastCheck = Date()
            if !updating { status = nil }
        } catch {
            status = "Sürüm kontrol edilemedi: \(error.localizedDescription)"
        }
    }

    /// İndir → derle → kur. Kurulum betiği uygulamayı kapatıp yeni sürümü açar.
    func update() async {
        guard !updating else { return }
        updating = true
        defer { updating = false }
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        fm.createFile(atPath: Self.logURL.path, contents: nil)
        do {
            status = "İndiriliyor…"
            let tgz = URL(string: "https://codeload.github.com/\(config.repo)/tar.gz/refs/heads/main")!
            let (file, resp) = try await URLSession.shared.download(from: tgz)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError("İndirme başarısız") }
            let dir = fm.temporaryDirectory.appendingPathComponent("svs-update-\(UUID().uuidString)")
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try await Self.run("/usr/bin/tar", ["-xzf", file.path, "-C", dir.path], log: Self.logURL)
            guard let root = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).first(where: { $0.hasDirectoryPath }) else {
                throw UpdateError("Arşiv açılamadı")
            }

            status = "Derleniyor… (1-2 dk sürebilir)"
            try await Self.run("/bin/bash", [root.appendingPathComponent("Scripts/build.sh").path], cwd: root, log: Self.logURL)

            status = "Kuruluyor…"
            let install = root.appendingPathComponent("Scripts/install.sh").path
            if config.needsAdmin {
                // macOS yönetici parolasını sorar. Betik sudo ile çalıştırılmış gibi kullanıcı adını bekler.
                let cmd = "cd \(Self.q(root.path)) && SUDO_USER=\(Self.q(NSUserName())) /bin/bash \(Self.q(install)) >> \(Self.q(Self.logURL.path)) 2>&1"
                let script = "do shell script \"\(cmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\" with administrator privileges"
                var err: NSDictionary?
                NSAppleScript(source: script)?.executeAndReturnError(&err)
                if let err { throw UpdateError((err[NSAppleScript.errorMessage] as? String) ?? "Kurulum iptal edildi") }
            } else {
                try await Self.run("/bin/bash", [install], cwd: root, log: Self.logURL)
            }
            status = "Güncellendi. Uygulama yeniden açılıyor…"
        } catch {
            status = "Güncellenemedi: \(error.localizedDescription) (ayrıntı: \(Self.logURL.path))"
        }
    }

    struct UpdateError: LocalizedError {
        let message: String
        init(_ m: String) { message = m }
        var errorDescription: String? { message }
    }

    /// Kabuk için tek tırnaklı güvenli metin.
    nonisolated static func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// Süreci çalıştırır, çıktısını günlüğe ekler; çıkış kodu 0 değilse hata fırlatır.
    nonisolated static func run(_ path: String, _ args: [String], cwd: URL? = nil, log: URL) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = args
            if let cwd { p.currentDirectoryURL = cwd }
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin"
            p.environment = env
            if let h = try? FileHandle(forWritingTo: log) {
                h.seekToEndOfFile()
                p.standardOutput = h
                p.standardError = h
            }
            p.terminationHandler = { proc in
                if proc.terminationStatus == 0 { cont.resume() }
                else { cont.resume(throwing: UpdateError("\((path as NSString).lastPathComponent) hata kodu \(proc.terminationStatus)")) }
            }
            do { try p.run() } catch { cont.resume(throwing: error) }
        }
    }
}

// MARK: - Güncelleme uyarısı

/// Yeni sürüm bulununca ekranın önünde açılan küçük pencere (menü çubuğu uygulamalarında da
/// öne gelir, klavyeyi Finder'dan çalmaz).
@MainActor
enum UpdatePrompt {
    private static var panel: NSPanel?

    static func show(appName: String, updater: Updater) {
        if let panel { panel.orderFrontRegardless(); return }
        let view = UpdatePromptView(appName: appName, updater: updater) { close() }
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 170),
                        styleMask: [.titled, .closable, .nonactivatingPanel, .fullSizeContentView],
                        backing: .buffered, defer: false)
        p.title = "\(appName) güncellemesi"
        p.level = .floating
        p.isFloatingPanel = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.contentViewController = NSHostingController(rootView: view)
        p.center()
        p.orderFrontRegardless()
        panel = p
    }

    static func close() {
        panel?.close()
        panel = nil
    }
}

struct UpdatePromptView: View {
    let appName: String
    @ObservedObject var updater: Updater
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(nsImage: NSApplication.shared.applicationIconImage).resizable().frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(appName) \(updater.latest ?? "") hazır").font(.headline)
                    Text("Kurulu sürüm: \(updater.current). Güncelleme, kaynak kodu GitHub'dan indirip bu Mac'te derler ve kurar.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let s = updater.status {
                HStack(spacing: 6) {
                    if updater.updating { ProgressView().controlSize(.small) }
                    Text(s).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                Button("GitHub'da Gör") { NSWorkspace.shared.open(updater.repoURL) }
                Spacer()
                Button("Sonra", action: onClose).disabled(updater.updating)
                Button("Şimdi Güncelle") { Task { await updater.update() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(updater.updating || !updater.updateAvailable)
            }
        }
        .padding(18)
        .frame(width: 380)
    }
}
