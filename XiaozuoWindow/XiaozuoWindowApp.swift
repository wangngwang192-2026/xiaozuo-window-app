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
    // Chat pages only: lock the page viewport so the keyboard does NOT
    // lift/scroll the composer itself. Double-lift (page visual viewport +
    // our container offset) made a blank gap, then WebKit recomputed the
    // keyboard overlap from the shifted frame and dropped the composer
    // back — the visible rebound. With overlays-content the page layout
    // and visual viewport stay put and WebKit skips its scroll adjustment;
    // our synchronized container animation is the ONLY thing that lifts,
    // sized so the composer lands right above the keyboard in one move.
    var lockKeyboardViewport = false
    // Belt and braces if the page ignores the viewport lock: pin the
    // webview's own scroll offset to zero so WebKit's reveal-focused-input
    // scroll cannot lift the composer a second time. Chat history scrolls
    // in an inner div, not the window, so pinning costs nothing.
    final class Coordinator: NSObject, UIScrollViewDelegate {
        let lock: Bool
        init(lock: Bool) { self.lock = lock }
        func scrollViewDidScroll(_ sv: UIScrollView) {
            if lock && sv.contentOffset != .zero {
                sv.setContentOffset(.zero, animated: false)
            }
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(lock: lockKeyboardViewport) }
    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        if let id = storeID { cfg.websiteDataStore = WKWebsiteDataStore(forIdentifier: id) }
        cfg.allowsInlineMediaPlayback = true
        if lockKeyboardViewport {
            let js = """
            (function(){var K='interactive-widget=overlays-content';
            function fix(){var m=document.querySelector('meta[name="viewport"]');
            if(!m){if(!document.head)return;m=document.createElement('meta');
            m.name='viewport';m.content='width=device-width, initial-scale=1, viewport-fit=cover, '+K;
            document.head.appendChild(m);return;}
            var c=m.getAttribute('content')||'';
            if(c.indexOf('overlays-content')>=0)return;
            if(/interactive-widget\\s*=/.test(c))c=c.replace(/interactive-widget\\s*=\\s*[^,]+/i,K);
            else c=c.replace(/,?\\s*$/,'')+', '+K;
            m.setAttribute('content',c);}
            fix();document.addEventListener('DOMContentLoaded',fix);
            try{new MutationObserver(fix).observe(document.documentElement,
            {childList:true,subtree:true,attributes:true,attributeFilter:['content']});}catch(e){}})();
            """
            cfg.userContentController.addUserScript(
                WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: true))
            cfg.userContentController.addUserScript(
                WKUserScript(source: js, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        }
        let wv = WKWebView(frame: .zero, configuration: cfg)
        // UIKit inset adjustment on top caused a second snap on dismissal.
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        if lockKeyboardViewport {
            wv.scrollView.bounces = false
            wv.scrollView.delegate = context.coordinator
        }
        wv.isOpaque = true
        wv.backgroundColor = .white
        wv.scrollView.backgroundColor = .white
        wv.load(URLRequest(url: url))
        return wv
    }
    func updateUIView(_ wv: WKWebView, context: Context) {}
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

// MARK: - Keyboard push-up: ONE transform for the whole desktop.
// Avatar + windows + dock move as a single container via .offset only.
// Nothing resizes during the animation (window/WebView frames stay frozen),
// ignoresSafeArea(.keyboard) prevents a second safe-area layout pass, and
// the animation uses the keyboard's own duration + curve from the system
// notification, so the desktop rides up/down exactly with the keyboard.
// Anti-jitter: duplicate notifications with the same target are ignored,
// and there is no begin-frame snap (that reset was the 0.4.3 bounce).
final class KeyboardShift: ObservableObject {
    @Published var shift: CGFloat = 0
    private var lastTarget: CGFloat = 0
    // Physical distance from the chat window's bottom edge to the screen
    // bottom, fed from DesktopView's real geometry (default ≈ dock reserve
    // 72 + home-indicator safe area). The page viewport is locked
    // (overlays-content), so this animation alone must lift the composer
    // to just above the keyboard: shift = overlap - bottomGap - composer
    // inset inside the page + desired gap above the keys. One move, lands
    //贴着键盘, nothing left for the page to correct afterwards.
    var bottomGap: CGFloat = 106
    private let composerInset: CGFloat = 28  // composer bottom padding inside page (tunable)
    private let desiredGap: CGFloat = 12     // composer-to-keyboard gap (tunable)
    init() {
        NotificationCenter.default.addObserver(
            self, selector: #selector(onKeyboardFrame(_:)),
            name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
    }
    @objc private func onKeyboardFrame(_ note: Notification) {
        guard let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
        else { return }
        let screenH = UIScreen.main.bounds.height
        let overlap = max(0, screenH - end.origin.y)
        let target = overlap > 0
            ? -max(0, overlap - bottomGap - composerInset + desiredGap)
            : 0
        guard abs(target - lastTarget) > 0.5 else { return }  // dedupe: no re-animation, no bounce
        lastTarget = target
        let duration = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? NSNumber)?.doubleValue ?? 0.25
        // System keyboard curve (raw value 7) ≈ cubic-bezier(0.38, 0.7, 0.125, 1.0)
        withAnimation(.timingCurve(0.38, 0.7, 0.125, 1.0, duration: duration)) {
            shift = target
        }
    }
}

// MARK: - Desktop
struct DesktopView: View {
    @StateObject var model = DesktopModel()
    @StateObject var avatar = AvatarPlayer()
    @StateObject var updater = Updater()
    @StateObject var kb = KeyboardShift()

    var body: some View {
        GeometryReader { geo in
            ZStack {
                LinearGradient(colors: [Color(red: 0.05, green: 0.06, blue: 0.16),
                                        Color(red: 0.16, green: 0.08, blue: 0.30)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .ignoresSafeArea()

                // Whole desktop (avatar + windows + dock) moves as ONE
                // transform for the keyboard; sizes never change mid-animation.
                Group {
                // Native avatar lives on the desktop, outside any window, top center.
                VStack(spacing: 8) {
                    ZStack {
                        if let poster = avatar.poster {
                            Image(uiImage: poster).resizable().scaledToFill()
                        }
                        AvatarVideoView(player: avatar.player)
                    }
                    .frame(width: 168, height: 168)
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
                    WindowView(win: win, model: model, avatar: avatar, screen: geo.size)
                        .zIndex(win.z)
                        .opacity(win.open && !win.minimized ? 1 : 0)
                        .allowsHitTesting(win.open && !win.minimized)
                }

                VStack { Spacer(); taskbar }
                }
                .offset(y: kb.shift)
            }
            .onAppear { model.layoutDefault(geo.size); updateKeyboardGap(geo) }
            .onChange(of: model.windows.map {
                "\($0.kind)\($0.offset.height)\($0.size.height)\($0.fullscreen)"
            }) { _, _ in updateKeyboardGap(geo) }
        }
        // Safe area never resizes for the keyboard (no second layout pass);
        // the single container offset above does all the moving.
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


    // Feed KeyboardShift the chat window's real bottom gap so its lift
    // lands the composer right above the keyboard whatever the window
    // geometry (default / dragged / resized / fullscreen).
    func updateKeyboardGap(_ geo: GeometryProxy) {
        guard let chat = model.windows.first(where: { $0.kind == .chat }) else { return }
        let bottomInGeo = chat.fullscreen
            ? geo.size.height - 83
            : geo.size.height / 2 + chat.offset.height + chat.size.height / 2
        kb.bottomGap = UIScreen.main.bounds.height
            - (geo.safeAreaInsets.top + bottomInGeo)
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

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            WindowContent(kind: win.kind, account: model.account,
                          avatarState: model.avatarState, avatar: avatar) { state in
                model.avatarState = state; avatar.play(state)
            }
            .equatable()
        }
        .frame(width: effSize.width, height: effSize.height)
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.black.opacity(0.12), lineWidth: 1))
        // Small fixed shadow only; large blur radius + clip was an offscreen-render cost while moving.
        .shadow(color: .black.opacity(0.25), radius: 6, x: 0, y: 3)
        .overlay(alignment: .bottomTrailing) { resizeHandle }
        .offset(effOffset)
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
                                    storeID: accountStores[i],
                                    lockKeyboardViewport: true)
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
