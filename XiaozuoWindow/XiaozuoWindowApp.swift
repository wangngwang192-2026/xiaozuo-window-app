import SwiftUI
import WebKit
import AVFoundation

@main
struct XiaozuoWindowApp: App {
    var body: some Scene {
        WindowGroup { DesktopView() }
    }
}

// MARK: - Window model
enum WinKind: String, CaseIterable { case chat, browser }

struct WinState: Identifiable {
    let kind: WinKind
    var id: WinKind { kind }
    var open = true
    var minimized = false
    var fullscreen = false
    var offset: CGSize
    var size: CGSize
    var z: Double
}

final class DesktopModel: ObservableObject {
    // Default: single chat window below the desktop-top avatar.
    // Browser starts closed; dock opens it as a floating window.
    @Published var windows: [WinState] = [
        WinState(kind: .chat,    offset: CGSize(width: 0, height: 60), size: CGSize(width: 360, height: 520), z: 3),
        WinState(kind: .browser, open: false, offset: CGSize(width: -20, height: 60), size: CGSize(width: 320, height: 380), z: 1),
    ]
    private var laidOut = false
    func layoutDefault(_ screen: CGSize) {
        guard !laidOut, screen.width > 0 else { return }
        laidOut = true
        if let i = windows.firstIndex(where: { $0.kind == .chat }) {
            // Reserve top for the desktop avatar (outside the window) and
            // bottom blank space for the dock.
            let topReserve: CGFloat = 228, dockReserve: CGFloat = 72
            let h = max(320, screen.height - topReserve - dockReserve)
            windows[i].size = CGSize(width: screen.width - 16, height: h)
            windows[i].offset = CGSize(width: 0,
                height: topReserve + h / 2 - screen.height / 2)
        }
    }
    @Published var account = 0
    @Published var avatarState = "idle"
    private var zTop = 3.0
    func focus(_ k: WinKind) {
        guard let i = windows.firstIndex(where: { $0.kind == k }) else { return }
        if windows[i].open && !windows[i].minimized && windows[i].z == zTop { return }
        zTop += 1
        windows[i].z = zTop; windows[i].open = true; windows[i].minimized = false
    }
    func commit(_ k: WinKind, offset: CGSize? = nil, size: CGSize? = nil) {
        guard let i = windows.firstIndex(where: { $0.kind == k }) else { return }
        if let offset { windows[i].offset = offset }
        if let size { windows[i].size = size }
    }
    func setFlag(_ k: WinKind, minimized: Bool? = nil, fullscreen: Bool? = nil, open: Bool? = nil) {
        guard let i = windows.firstIndex(where: { $0.kind == k }) else { return }
        if let minimized { windows[i].minimized = minimized }
        if let fullscreen { windows[i].fullscreen = fullscreen }
        if let open { windows[i].open = open }
    }
}

// MARK: - Avatar: remote-synced official avatar, single decoder, src switch only
// Source of truth lives in the GitHub repo avatar/ folder; updating those files
// syncs every installed app on next launch / within 60s. Bundled clips are fallback.
final class AvatarPlayer: ObservableObject {
    let player = AVQueuePlayer()
    @Published var poster: UIImage? = nil
    private var looper: AVPlayerLooper?
    private var current = ""
    private let base = "https://raw.githubusercontent.com/wangngwang192-2026/xiaozuo-window-app/main/avatar"
    private var dir: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("avatar", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    init() {
        player.isMuted = true
        if let img = UIImage(contentsOfFile: dir.appendingPathComponent("current.jpg").path) { poster = img }
        else if let url = Bundle.main.url(forResource: "avatar-poster", withExtension: "jpg"),
                let img = UIImage(contentsOfFile: url.path) { poster = img }
        play("idle")
        Task { await syncLoop() }
    }
    private func localURL(_ state: String) -> URL? {
        let remote = dir.appendingPathComponent("\(state).mp4")
        if FileManager.default.fileExists(atPath: remote.path) { return remote }
        return Bundle.main.url(forResource: "avatar-\(state)", withExtension: "mp4")
    }
    func play(_ state: String, force: Bool = false) {
        guard force || state != current, let url = localURL(state) else { return }
        current = state
        looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
        player.play()
    }
    private func syncLoop() async {
        while !Task.isCancelled {
            await syncOnce()
            try? await Task.sleep(nanoseconds: 60_000_000_000)
        }
    }
    private func syncOnce() async {
        var changedCurrent = false
        for name in ["current.jpg", "idle.mp4", "listen.mp4", "speak.mp4"] {
            guard let url = URL(string: "\(base)/\(name)?t=\(Int(Date().timeIntervalSince1970))"),
                  let (data, resp) = try? await URLSession.shared.data(from: url),
                  (resp as? HTTPURLResponse)?.statusCode == 200, data.count > 1000 else { continue }
            let dest = dir.appendingPathComponent(name)
            if (try? Data(contentsOf: dest)) == data { continue }
            try? data.write(to: dest, options: .atomic)
            if name == "\(current).mp4" { changedCurrent = true }
            if name == "current.jpg", let img = UIImage(data: data) {
                await MainActor.run { self.poster = img }
            }
        }
        if changedCurrent { await MainActor.run { self.play(self.current, force: true) } }
    }
}

struct AvatarVideoView: UIViewRepresentable {
    let player: AVPlayer
    func makeUIView(context: Context) -> PlayerUIView { let v = PlayerUIView(); v.playerLayer.player = player; v.playerLayer.videoGravity = .resizeAspectFill; return v }
    func updateUIView(_ v: PlayerUIView, context: Context) {}
}
final class PlayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

// MARK: - Web view with isolated data store per account
struct IsolatedWebView: UIViewRepresentable {
    let url: URL
    let storeID: UUID?
    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        if let id = storeID { cfg.websiteDataStore = WKWebsiteDataStore(forIdentifier: id) }
        cfg.allowsInlineMediaPlayback = true
        let wv = WKWebView(frame: .zero, configuration: cfg)
        // UIKit inset adjustment on top caused a second snap on dismissal.
        // The page's own visual-viewport keyboard lift is left alone: the
        // window geometry below keeps the webview's bottom edge invariant
        // while the keyboard is up, so that lift amount never changes and
        // there is nothing to rebound.
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        WKWebView.removeInputAccessoryBar()
        wv.isOpaque = true
        wv.backgroundColor = .white
        wv.scrollView.backgroundColor = .white
        wv.load(URLRequest(url: url))
        return wv
    }
    func updateUIView(_ wv: WKWebView, context: Context) {}
}

// Remove the ^ v ✓ form-accessory bar above the keyboard. It belongs to
// the private WKContentView; swizzling its inputAccessoryView getter to
// nil is the standard sideload-safe way. If the class ever disappears the
// bar simply stays, nothing breaks.
private final class NoAccessoryHelper: NSObject {
    @objc var inputAccessoryView: UIView? { nil }
}
extension WKWebView {
    private static let accessorySwizzled: Void = {
        guard let cls = NSClassFromString("WKContentView"),
              let orig = class_getInstanceMethod(cls, #selector(getter: UIResponder.inputAccessoryView)),
              let repl = class_getInstanceMethod(NoAccessoryHelper.self, #selector(getter: NoAccessoryHelper.inputAccessoryView))
        else { return }
        method_exchangeImplementations(orig, repl)
    }()
    static func removeInputAccessoryBar() { _ = accessorySwizzled }
}

let accountStores: [UUID] = [
    UUID(uuidString: "11111111-1111-4111-8111-111111111111")!,
    UUID(uuidString: "22222222-2222-4222-8222-222222222222")!,
    UUID(uuidString: "33333333-3333-4333-8333-333333333333")!,
]


// MARK: - In-app update: check version.json in the repo, download the IPA
// from GitHub Releases, hand it to the system share sheet so it can be
// imported into 全能签 for signing/installing. No reinstall-from-chat needed
// after this version; future releases only bump version.json + upload asset.
struct UpdateInfo: Decodable {
    let version: String
    let ipaURL: String
    enum CodingKeys: String, CodingKey { case version; case ipaURL = "ipa_url" }
}
struct ShareItem: Identifiable { let id = UUID(); let url: URL }

final class Updater: NSObject, ObservableObject, URLSessionDownloadDelegate {
    @Published var status: String? = nil        // alert message
    @Published var busy = false                 // checking or downloading
    @Published var progress: Double? = nil      // 0...1 while downloading
    @Published var shareItem: ShareItem? = nil
    private var session: URLSession?
    private var pendingVersion = ""
    private var downloadedURL: URL?

    var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.4.1"
    }
    private func isNewer(_ remote: String, than local: String) -> Bool {
        let r = remote.split(separator: ".").map { Int($0) ?? 0 }
        let l = local.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(r.count, l.count) {
            let rv = i < r.count ? r[i] : 0, lv = i < l.count ? l[i] : 0
            if rv != lv { return rv > lv }
        }
        return false
    }

    func check() {
        guard !busy else { return }
        busy = true; progress = nil
        Task {
            let url = URL(string: "https://raw.githubusercontent.com/wangngwang192-2026/xiaozuo-window-app/main/version.json?t=\(Int(Date().timeIntervalSince1970))")!
            var req = URLRequest(url: url); req.timeoutInterval = 15
            req.cachePolicy = .reloadIgnoringLocalCacheData
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                let info = try JSONDecoder().decode(UpdateInfo.self, from: data)
                await MainActor.run {
                    if self.isNewer(info.version, than: self.currentVersion),
                       let ipa = URL(string: info.ipaURL) {
                        self.pendingVersion = info.version
                        self.status = "发现新版本 \(info.version)（当前 \(self.currentVersion)），点下载后选全能签导入签名安装，账号数据保留。"
                        self.pendingIPA = ipa
                    } else {
                        self.busy = false
                        self.status = "已是最新版本 \(self.currentVersion)。"
                    }
                }
            } catch {
                await MainActor.run {
                    self.busy = false
                    self.status = "检查更新失败，网络拉不到版本信息。确认梯子开着再试。"
                }
            }
        }
    }
    private var pendingIPA: URL?
    func startDownload() {
        guard let ipa = pendingIPA else { busy = false; return }
        progress = 0
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 60
        session = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        session?.downloadTask(with: ipa).resume()
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let p = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        Task { @MainActor in self.progress = p }
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard (downloadTask.response as? HTTPURLResponse)?.statusCode == 200 else { downloadedURL = nil; return }
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("XiaozuoWindow-unsigned.ipa")
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.moveItem(at: location, to: dest)
            downloadedURL = dest
        } catch { downloadedURL = nil }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        Task { @MainActor in
            self.busy = false; self.progress = nil
            if let url = self.downloadedURL, error == nil {
                self.shareItem = ShareItem(url: url)
            } else {
                self.status = "新版安装包下载失败，网络问题。确认梯子开着再点更新重试。"
            }
            self.downloadedURL = nil
        }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

// MARK: - Keyboard: silky push-up WITHOUT double-lift.
// The page already lifts its composer above the keyboard by shrinking its
// visual viewport by (keyboard overlap with the webview). Any whole-
// container offset X is exactly cancelled by that mechanism once WebKit
// recomputes the overlap from the shifted frame: transient blank gap of X,
// then a hard rebound of X (0.4.5). Locking the viewport instead (0.4.6)
// left the page lift in place on this WKWebView and stacked both lifts:
// huge gap, avatar pushed off. So neither fight it nor lock it.
//
// Invariant-webview trick (0.4.8): the WKWebView's size AND screen
// position are frozen for the whole keyboard animation — it is never
// resized or moved per frame, so the page never reflows against the
// native animation (that per-frame resize was the 0.4.7 flicker: ghost
// double layers, squashing,叠影). Only the window's outer frame animates:
// top edge rises by `lift`, height grows by `lift`, bottom edge invariant,
// revealing a strip above the frozen webview (filled with page-white, reads
// as extra top padding). Keyboard overlap with the webview is therefore
// constant, the page's own visual-viewport lift is constant, and the
// composer rides the keyboard exactly like in Safari:贴着键盘, no blank
// gap, no rebound. Window never gets shorter; avatar shrinks to make room
// for the rising window top and stays below the Dynamic Island. A snapshot
// overlay was rejected: the snapshot's composer sits at its pre-keyboard
// spot, gets covered by the rising keyboard, then pops back贴键盘 at the
// swap — same flash, different costume. One animated state (overlap)
// drives everything with the keyboard's own duration + curve; duplicate
// notifications are deduped. ignoresSafeArea(.keyboard) prevents a second
// safe-area layout pass.
final class KeyboardObserver: ObservableObject {
    // 0...1, normalized by the actual keyboard height. The old code
    // animated raw overlap and derived progress as min(1, overlap/320):
    // opening looked fine (progress rises immediately), but on dismiss
    // overlap falls from ~340 to 320 with progress pinned at 1, then the
    // whole drop happens in the last sliver — a hard snap back with no
    // visible slide-down (0.4.8 owner report). Animating normalized
    // progress makes dismiss the exact mirror of opening.
    @Published var progress: CGFloat = 0
    private var lastTarget: CGFloat = 0
    private var kbHeight: CGFloat = 320
    init() {
        NotificationCenter.default.addObserver(
            self, selector: #selector(onKeyboardFrame(_:)),
            name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        // Backup: some dismiss paths (third-party keyboards, accessory
        // done) report hide more reliably than a frame change to zero.
        NotificationCenter.default.addObserver(
            self, selector: #selector(onKeyboardHide(_:)),
            name: UIResponder.keyboardWillHideNotification, object: nil)
    }
    @objc private func onKeyboardFrame(_ note: Notification) {
        guard let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
        else { return }
        let target = max(0, UIScreen.main.bounds.height - end.origin.y)
        apply(target: target, note: note)
    }
    @objc private func onKeyboardHide(_ note: Notification) {
        apply(target: 0, note: note)
    }
    private func apply(target: CGFloat, note: Notification) {
        guard abs(target - lastTarget) > 0.5 else { return }
        lastTarget = target
        if target > 1 { kbHeight = target }
        var duration = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? NSNumber)?.doubleValue ?? 0.25
        if duration <= 0 { duration = 0.25 }
        // System keyboard curve (raw value 7) ≈ cubic-bezier(0.38, 0.7, 0.125, 1.0)
        withAnimation(.timingCurve(0.38, 0.7, 0.125, 1.0, duration: duration)) {
            progress = target > 1 ? min(1, target / kbHeight) : 0
        }
    }
}

// MARK: - Desktop
struct DesktopView: View {
    @StateObject var model = DesktopModel()
    @StateObject var avatar = AvatarPlayer()
    @StateObject var updater = Updater()
    @StateObject var kb = KeyboardObserver()

    // 0...1 keyboard progress; lift caps at 64pt so the rising window top
    // (default top reserve 228 -> 164) stops right below the shrunken
    // avatar (112 + buttons), clear of the Dynamic Island.
    var kbProgress: CGFloat { kb.progress }
    var kbLift: CGFloat { 64 * kbProgress }
    var avatarSize: CGFloat { 168 - 56 * kbProgress }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                LinearGradient(colors: [Color(red: 0.05, green: 0.06, blue: 0.16),
                                        Color(red: 0.16, green: 0.08, blue: 0.30)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .ignoresSafeArea()

                // Native avatar lives on the desktop, outside any window, top center.
                VStack(spacing: 8) {
                    ZStack {
                        if let poster = avatar.poster {
                            Image(uiImage: poster).resizable().scaledToFill()
                        }
                        AvatarVideoView(player: avatar.player)
                    }
                    .frame(width: avatarSize, height: avatarSize)
                    .clipShape(Circle())
                    .overlay(Circle().stroke(.white.opacity(0.8), lineWidth: 2))
                    .onTapGesture {
                        withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) { model.focus(.chat) }
                    }
                    HStack(spacing: 8) {
                        stateButton("待机", "idle"); stateButton("倾听", "listen"); stateButton("说话", "speak")
                    }
                    Spacer()
                }
                .padding(.top, 6)
                .zIndex(0)

                // Windows stay mounted even when closed/minimized so their
                // WKWebViews (and login sessions / loaded pages) survive;
                // reopening is instant instead of a full reload.
                ForEach(model.windows) { win in
                    WindowView(win: win, model: model, avatar: avatar, screen: geo.size, kbLift: kbLift)
                        .zIndex(win.z)
                        .opacity(win.open && !win.minimized ? 1 : 0)
                        .allowsHitTesting(win.open && !win.minimized)
                }

                VStack { Spacer(); taskbar }
            }
            .onAppear { model.layoutDefault(geo.size) }
        }
        // Safe area never resizes for the keyboard (no second layout pass);
        // kbLift-derived geometry above does all the moving.
        .ignoresSafeArea(.keyboard)
        .alert("检查更新", isPresented: Binding(
            get: { updater.status != nil },
            set: { if !$0 { updater.status = nil; if updater.progress == nil && updater.shareItem == nil { updater.busy = false } } })) {
            if updater.status?.hasPrefix("发现新版本") == true {
                Button("下载新版") { updater.status = nil; updater.startDownload() }
                Button("取消", role: .cancel) { updater.busy = false }
            } else {
                Button("知道了", role: .cancel) {}
            }
        } message: { Text(updater.status ?? "") }
        .sheet(item: $updater.shareItem) { item in ShareSheet(url: item.url) }
    }


    var taskbar: some View {
        HStack(spacing: 22) {
            taskButton("message.fill", "聊天", .chat)
            taskButton("globe", "浏览器", .browser)
            Button { updater.check() } label: {
                VStack(spacing: 2) {
                    Image(systemName: "arrow.down.circle").font(.system(size: 20))
                    Text(updater.progress != nil ? "下载\(Int((updater.progress ?? 0) * 100))%"
                         : updater.busy ? "检查中" : "更新").font(.caption2)
                }.foregroundColor(.white.opacity(0.85))
            }.disabled(updater.busy)
        }
        .padding(.horizontal, 22).padding(.vertical, 6)
        .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 24))
        .padding(.bottom, 2)
    }

    func taskButton(_ icon: String, _ label: String, _ kind: WinKind) -> some View {
        Button {
            withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) { model.focus(kind) }
        } label: {
            VStack(spacing: 2) {
                Image(systemName: icon).font(.system(size: 20))
                Text(label).font(.caption2)
            }.foregroundColor(.white)
        }
    }

    func stateButton(_ label: String, _ state: String) -> some View {
        Button(label) { model.avatarState = state; avatar.play(state) }
            .font(.caption).padding(.horizontal, 12).padding(.vertical, 5)
            .background(model.avatarState == state ? Color.accentColor : Color.white.opacity(0.22),
                        in: Capsule())
            .foregroundColor(.white)
    }
}

// MARK: - Window content, isolated from drag updates via Equatable.
// Drag state lives in WindowView @State only, so content (WKWebView / video)
// is never re-laid-out or redrawn per drag frame.
struct WindowContent: View, Equatable {
    let kind: WinKind
    let account: Int
    let avatarState: String
    let avatar: AvatarPlayer
    let onState: (String) -> Void
    static func == (a: WindowContent, b: WindowContent) -> Bool {
        a.kind == b.kind && a.account == b.account && a.avatarState == b.avatarState
    }
    var body: some View {
        switch kind {
        case .chat:
            ChatWebViews(account: account)
        case .browser:
            IsolatedWebView(url: URL(string: "https://www.baidu.com")!, storeID: nil)
        }
    }
}

// MARK: - One window. Drag/resize mutate local @State transforms only;
// the shared model is written once on gesture end, so no whole-tree redraw per frame.
struct WindowView: View {
    let win: WinState
    @ObservedObject var model: DesktopModel
    @ObservedObject var avatar: AvatarPlayer
    let screen: CGSize
    var kbLift: CGFloat = 0
    @State var dragTranslation = CGSize.zero
    @State var resizeTranslation = CGSize.zero
    @State var dragging = false
    // Local base geometry: effective frame derives from these, NOT win.offset/size,
    // so the model write on gesture-end can never double-apply the translation.
    @State var baseOffset: CGSize? = nil
    @State var baseSize: CGSize? = nil

    var title: String { win.kind == .chat ? "小左 · 聊天" : "浏览器" }
    var effSize: CGSize {
        if win.fullscreen { return CGSize(width: screen.width - 8, height: screen.height - 110) }
        let b = baseSize ?? win.size
        return CGSize(width: max(220, b.width + resizeTranslation.width),
                      height: max(200, b.height + resizeTranslation.height))
    }
    var effOffset: CGSize {
        if win.fullscreen { return CGSize(width: 0, height: -28) }
        let b = baseOffset ?? win.offset
        return CGSize(width: b.width + dragTranslation.width,
                      height: b.height + dragTranslation.height)
    }

    // Keyboard geometry: outer frame top up by kbLift, height +kbLift,
    // bottom edge invariant on screen (see KeyboardObserver). The content
    // itself is FROZEN: fixed height, offset down by kbLift inside the
    // growing frame, so its screen rect never changes during the animation
    // and the webview is never resized/moved per frame (0.4.7 flicker).
    // The revealed strip above it is page-white padding. Window height
    // never shrinks.
    var dispSize: CGSize { CGSize(width: effSize.width, height: effSize.height + kbLift) }
    var dispOffset: CGSize { CGSize(width: effOffset.width, height: effOffset.height - kbLift / 2) }

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            ZStack(alignment: .top) {
                Color(.systemBackground)
                WindowContent(kind: win.kind, account: model.account,
                              avatarState: model.avatarState, avatar: avatar) { state in
                    model.avatarState = state; avatar.play(state)
                }
                .equatable()
                .frame(width: effSize.width, height: max(120, effSize.height - 42))
                .offset(y: kbLift)
            }
            .frame(width: effSize.width, height: max(120, effSize.height - 42) + kbLift)
            .clipped()
        }
        .frame(width: dispSize.width, height: dispSize.height)
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.black.opacity(0.12), lineWidth: 1))
        // Small fixed shadow only; large blur radius + clip was an offscreen-render cost while moving.
        .shadow(color: .black.opacity(0.25), radius: 6, x: 0, y: 3)
        .overlay(alignment: .bottomTrailing) { resizeHandle }
        .offset(dispOffset)
        // Sync local base when geometry changes externally (default layout etc.),
        // never while dragging, so position stays continuous.
        .onChange(of: win.offset) { _, new in if !dragging { baseOffset = new } }
        .onChange(of: win.size) { _, new in if resizeTranslation == .zero { baseSize = new } }
        .simultaneousGesture(TapGesture().onEnded { model.focus(win.kind) })
    }

    var titleBar: some View {
        HStack(spacing: 10) {
            Text(title).font(.subheadline.bold()).lineLimit(1)
            if win.kind == .chat {
                Picker("", selection: $model.account) {
                    Text("号1").tag(0); Text("号2").tag(1); Text("号3").tag(2)
                }.pickerStyle(.segmented).frame(width: 150)
            }
            Spacer()
            Button { withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) { model.setFlag(win.kind, minimized: true) } } label: {
                Image(systemName: "minus.circle.fill").foregroundColor(.orange)
            }
            Button { withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) { model.setFlag(win.kind, fullscreen: !win.fullscreen) } } label: {
                Image(systemName: win.fullscreen ? "arrow.down.right.and.arrow.up.left.circle.fill"
                                                  : "arrow.up.left.and.arrow.down.right.circle.fill").foregroundColor(.green)
            }
            Button { withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { model.setFlag(win.kind, open: false) } } label: {
                Image(systemName: "xmark.circle.fill").foregroundColor(.red)
            }
        }
        .padding(.horizontal, 12).frame(height: 42)
        .background(Color(.secondarySystemBackground))
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { v in
                if !dragging { dragging = true; if baseOffset == nil { baseOffset = win.offset }; model.focus(win.kind) }
                dragTranslation = v.translation   // local transform only, no model write, no layout
            }
            .onEnded { v in
                let b = baseOffset ?? win.offset
                let final = CGSize(width: b.width + v.translation.width,
                                   height: b.height + v.translation.height)
                baseOffset = final          // fold into local base first...
                dragTranslation = .zero     // ...then clear translation (same position, no jump)
                dragging = false
                model.commit(win.kind, offset: final)
            })
    }

    var resizeHandle: some View {
        Image(systemName: "arrow.up.left.and.arrow.down.right")
            .font(.system(size: 12)).foregroundColor(.secondary)
            .frame(width: 34, height: 34)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { v in
                    if baseSize == nil { baseSize = win.size }
                    resizeTranslation = v.translation
                }
                .onEnded { v in
                    let b = baseSize ?? win.size
                    let final = CGSize(width: max(220, b.width + v.translation.width),
                                       height: max(200, b.height + v.translation.height))
                    baseSize = final
                    resizeTranslation = .zero
                    model.commit(win.kind, size: final)
                })
    }
}

// MARK: - Three resident chat webviews (one isolated store per account).
// Switching accounts only toggles visibility: no teardown, no reload,
// switching back is instant. 号1 loads immediately; 号2/号3 prewarm a few
// seconds later so first paint isn't competing for bandwidth/CPU.
struct ChatWebViews: View {
    let account: Int
    @State private var warmed: Set<Int> = [0]
    var body: some View {
        ZStack {
            ForEach(0..<3, id: \.self) { i in
                if warmed.contains(i) {
                    IsolatedWebView(url: URL(string: "https://muse.ai")!,
                                    storeID: accountStores[i])
                        .opacity(i == account ? 1 : 0)
                        .allowsHitTesting(i == account)
                }
            }
        }
        .onAppear {
            // Staggered background prewarm of the other two accounts.
            for (delay, i) in [(3.0, 1), (6.0, 2)] where !warmed.contains(i) {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { warmed.insert(i) }
            }
        }
        .onChange(of: account) { _, new in warmed.insert(new) }
    }
}
