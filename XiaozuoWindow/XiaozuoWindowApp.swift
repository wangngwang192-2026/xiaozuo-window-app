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
enum WinKind: String, CaseIterable { case chat, video, browser }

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
    // Default: single chat window only (big avatar on top, chat below).
    // Video/browser start closed; taskbar opens them as floating windows.
    @Published var windows: [WinState] = [
        WinState(kind: .chat,    offset: CGSize(width: 0, height: -35), size: CGSize(width: 360, height: 640), z: 3),
        WinState(kind: .video,   open: false, offset: CGSize(width: 30, height: 190), size: CGSize(width: 300, height: 240), z: 2),
        WinState(kind: .browser, open: false, offset: CGSize(width: -20, height: 60), size: CGSize(width: 320, height: 380), z: 1),
    ]
    private var laidOut = false
    func layoutDefault(_ screen: CGSize) {
        guard !laidOut, screen.width > 0 else { return }
        laidOut = true
        if let i = windows.firstIndex(where: { $0.kind == .chat }) {
            windows[i].size = CGSize(width: screen.width - 16, height: screen.height - 125)
            windows[i].offset = CGSize(width: 0, height: -35)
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

// MARK: - Desktop
struct DesktopView: View {
    @StateObject var model = DesktopModel()
    @StateObject var avatar = AvatarPlayer()
    @State var showUpdate = false
    @State var bubbleBase = CGSize(width: 120, height: 260)
    @State var bubbleDrag = CGSize.zero

    var body: some View {
        GeometryReader { geo in
            ZStack {
                LinearGradient(colors: [Color(red: 0.05, green: 0.06, blue: 0.16),
                                        Color(red: 0.16, green: 0.08, blue: 0.30)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .ignoresSafeArea()

                ForEach(model.windows.filter { $0.open && !$0.minimized }) { win in
                    WindowView(win: win, model: model, avatar: avatar, screen: geo.size)
                        .zIndex(win.z)
                }

                if let chat = model.windows.first(where: { $0.kind == .chat }), chat.open, chat.minimized {
                    VStack(spacing: 6) {
                        AvatarVideoView(player: avatar.player)
                            .frame(width: 84, height: 84)
                            .clipShape(Circle())
                            .overlay(Circle().stroke(.white.opacity(0.7), lineWidth: 2))
                        Text("点我展开").font(.caption2).foregroundColor(.white)
                    }
                    .offset(CGSize(width: bubbleBase.width + bubbleDrag.width,
                                   height: bubbleBase.height + bubbleDrag.height))
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                        .onChanged { bubbleDrag = $0.translation }
                        .onEnded { v in
                            bubbleBase = CGSize(width: bubbleBase.width + v.translation.width,
                                                height: bubbleBase.height + v.translation.height)
                            bubbleDrag = .zero
                            if abs(v.translation.width) < 6 && abs(v.translation.height) < 6 {
                                withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) { model.focus(.chat) }
                            }
                        })
                    .zIndex(50)
                }

                VStack { Spacer(); taskbar }
            }
            .onAppear { model.layoutDefault(geo.size) }
        }
        .alert("检查更新", isPresented: $showUpdate) {
            Button("知道了", role: .cancel) {}
        } message: { Text("当前版本 0.3.0。头像自动同步最新官方头像；应用更新走新安装包覆盖安装，账号数据保留。") }
    }

    var taskbar: some View {
        HStack(spacing: 22) {
            taskButton("message.fill", "聊天", .chat)
            taskButton("play.rectangle.fill", "视频", .video)
            taskButton("globe", "浏览器", .browser)
            VStack(spacing: 2) {
                Image(systemName: "gauge.with.dots.needle.33percent").font(.system(size: 20))
                Text("额度 --").font(.caption2)
            }.foregroundColor(.white.opacity(0.85))
            Button { showUpdate = true } label: {
                VStack(spacing: 2) {
                    Image(systemName: "arrow.down.circle").font(.system(size: 20))
                    Text("更新").font(.caption2)
                }.foregroundColor(.white.opacity(0.85))
            }
        }
        .padding(.horizontal, 22).padding(.vertical, 10)
        .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 24))
        .padding(.bottom, 14)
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
            VStack(spacing: 0) {
                ZStack(alignment: .bottom) {
                    ZStack {
                        if let poster = avatar.poster {
                            Image(uiImage: poster).resizable().scaledToFill()
                        }
                        AvatarVideoView(player: avatar.player)
                    }
                    .frame(width: 170, height: 170)
                    .clipShape(Circle())
                    .overlay(Circle().stroke(.white.opacity(0.8), lineWidth: 2))
                    HStack(spacing: 8) {
                        stateButton("待机", "idle"); stateButton("倾听", "listen"); stateButton("说话", "speak")
                    }.padding(.bottom, -14)
                }
                .padding(.top, 10).padding(.bottom, 20)
                IsolatedWebView(url: URL(string: "https://muse.ai")!,
                                storeID: accountStores[account])
                    .id(account)
            }
        case .video:
            AvatarVideoView(player: avatar.player)
        case .browser:
            IsolatedWebView(url: URL(string: "https://www.baidu.com")!, storeID: nil)
        }
    }
    func stateButton(_ label: String, _ state: String) -> some View {
        Button(label) { onState(state) }
            .font(.caption).padding(.horizontal, 10).padding(.vertical, 4)
            .background(avatarState == state ? Color.accentColor : Color(.tertiarySystemBackground),
                        in: Capsule())
            .foregroundColor(avatarState == state ? .white : .primary)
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

    var title: String { win.kind == .chat ? "小左 · 聊天" : win.kind == .video ? "视频" : "浏览器" }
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
                Text("额度 --").font(.caption2).foregroundColor(.secondary)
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
