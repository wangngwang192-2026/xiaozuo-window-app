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
    var offset: CGSize          // transform only, never layout-driven during drag
    var size: CGSize
    var z: Double
}

final class DesktopModel: ObservableObject {
    @Published var windows: [WinState] = [
        WinState(kind: .chat,    offset: CGSize(width: 0, height: -120), size: CGSize(width: 340, height: 520), z: 3),
        WinState(kind: .video,   offset: CGSize(width: 30, height: 190), size: CGSize(width: 300, height: 240), z: 2),
        WinState(kind: .browser, offset: CGSize(width: -20, height: 60), size: CGSize(width: 320, height: 380), z: 1),
    ]
    @Published var account = 0            // 0/1/2 isolated Muse logins
    @Published var avatarState = "idle"   // idle / listen / speak
    private var zTop = 3.0
    func focus(_ k: WinKind) {
        zTop += 1
        if let i = windows.firstIndex(where: { $0.kind == k }) { windows[i].z = zTop; windows[i].open = true; windows[i].minimized = false }
    }
    func binding(_ k: WinKind) -> Binding<WinState> {
        Binding(get: { self.windows.first(where: { $0.kind == k })! },
                set: { v in if let i = self.windows.firstIndex(where: { $0.kind == k }) { self.windows[i] = v } })
    }
}

// MARK: - Avatar video (single decoder, src switch only)
final class AvatarPlayer: ObservableObject {
    let player = AVQueuePlayer()
    private var looper: AVPlayerLooper?
    private var current = ""
    init() { player.isMuted = true; play("idle") }
    func play(_ state: String) {
        guard state != current,
              let url = Bundle.main.url(forResource: "avatar-\(state)", withExtension: "mp4") else { return }
        current = state
        looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
        player.play()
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
    let storeID: UUID?   // nil = default store (browser window)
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

// Stable UUIDs so each account keeps its own login across launches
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
    @State var bubbleOffset = CGSize(width: 120, height: 260)

    var body: some View {
        GeometryReader { geo in
            ZStack {
                LinearGradient(colors: [Color(red: 0.05, green: 0.06, blue: 0.16),
                                        Color(red: 0.16, green: 0.08, blue: 0.30)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .ignoresSafeArea()

                ForEach(model.windows.filter { $0.open && !$0.minimized }) { win in
                    WindowView(win: model.binding(win.kind), model: model, avatar: avatar, screen: geo.size)
                        .zIndex(win.z)
                }

                // Minimized chat -> floating circular avatar (transform drag only)
                if let chat = model.windows.first(where: { $0.kind == .chat }), chat.open, chat.minimized {
                    VStack(spacing: 6) {
                        AvatarVideoView(player: avatar.player)
                            .frame(width: 84, height: 84)
                            .clipShape(Circle())
                            .overlay(Circle().stroke(.white.opacity(0.7), lineWidth: 2))
                            .shadow(radius: 10)
                        Text("点我展开").font(.caption2).foregroundColor(.white)
                    }
                    .offset(bubbleOffset)
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { bubbleOffset = CGSize(width: 120 + $0.translation.width,
                                                           height: 260 + $0.translation.height) }
                        .onEnded { v in
                            if abs(v.translation.width) < 6 && abs(v.translation.height) < 6 {
                                withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) { model.focus(.chat) }
                            }
                        })
                    .zIndex(50)
                }

                VStack { Spacer(); taskbar }
            }
        }
        .alert("检查更新", isPresented: $showUpdate) {
            Button("知道了", role: .cancel) {}
        } message: { Text("当前版本 0.1.0。更新走 GitHub Actions 出新包，全能签覆盖安装，账号数据保留。") }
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
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24))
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

// MARK: - One window: drag by title bar, resize by corner, all transform-based
struct WindowView: View {
    @Binding var win: WinState
    @ObservedObject var model: DesktopModel
    @ObservedObject var avatar: AvatarPlayer
    let screen: CGSize
    @State var dragBase: CGSize? = nil
    @State var sizeBase: CGSize? = nil

    var title: String { win.kind == .chat ? "小左 · 聊天" : win.kind == .video ? "视频" : "浏览器" }
    var effSize: CGSize { win.fullscreen ? CGSize(width: screen.width - 8, height: screen.height - 110) : win.size }
    var effOffset: CGSize { win.fullscreen ? CGSize(width: 0, height: -28) : win.offset }

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            content
        }
        .frame(width: effSize.width, height: effSize.height)
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .shadow(radius: 16)
        .overlay(alignment: .bottomTrailing) { resizeHandle }
        .offset(effOffset)   // transform only: no layout thrash while dragging
        .onTapGesture { model.focus(win.kind) }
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
            Button { withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) { win.minimized = true } } label: {
                Image(systemName: "minus.circle.fill").foregroundColor(.orange)
            }
            Button { withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) { win.fullscreen.toggle() } } label: {
                Image(systemName: win.fullscreen ? "arrow.down.right.and.arrow.up.left.circle.fill"
                                                  : "arrow.up.left.and.arrow.down.right.circle.fill").foregroundColor(.green)
            }
            Button { withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { win.open = false } } label: {
                Image(systemName: "xmark.circle.fill").foregroundColor(.red)
            }
        }
        .padding(.horizontal, 12).frame(height: 42)
        .background(Color(.secondarySystemBackground))
        .gesture(DragGesture()
            .onChanged { v in
                if dragBase == nil { dragBase = win.offset; model.focus(win.kind) }
                // Direct transform update, no animation, no layout: follows finger at display refresh
                win.offset = CGSize(width: dragBase!.width + v.translation.width,
                                    height: dragBase!.height + v.translation.height)
            }
            .onEnded { _ in dragBase = nil })
    }

    var resizeHandle: some View {
        Image(systemName: "arrow.up.left.and.arrow.down.right")
            .font(.system(size: 12)).foregroundColor(.secondary)
            .frame(width: 34, height: 34)
            .contentShape(Rectangle())
            .gesture(DragGesture()
                .onChanged { v in
                    if sizeBase == nil { sizeBase = win.size }
                    win.size = CGSize(width: max(220, sizeBase!.width + v.translation.width),
                                      height: max(200, sizeBase!.height + v.translation.height))
                }
                .onEnded { _ in sizeBase = nil })
    }

    @ViewBuilder var content: some View {
        switch win.kind {
        case .chat:
            VStack(spacing: 0) {
                // Big circular dynamic avatar, larger than Muse native; no blur/filter over video
                ZStack(alignment: .bottom) {
                    AvatarVideoView(player: avatar.player)
                        .frame(width: 150, height: 150)
                        .clipShape(Circle())
                        .overlay(Circle().stroke(.white.opacity(0.8), lineWidth: 2))
                    HStack(spacing: 8) {
                        stateButton("待机", "idle"); stateButton("倾听", "listen"); stateButton("说话", "speak")
                    }.padding(.bottom, -14)
                }
                .padding(.top, 10).padding(.bottom, 20)
                // Real Muse web login, isolated store per account. id() forces fresh webview per account.
                IsolatedWebView(url: URL(string: "https://muse.ai")!,
                                storeID: accountStores[model.account])
                    .id(model.account)
            }
        case .video:
            AvatarVideoView(player: avatar.player)
        case .browser:
            IsolatedWebView(url: URL(string: "https://www.baidu.com")!, storeID: nil)
        }
    }

    func stateButton(_ label: String, _ state: String) -> some View {
        Button(label) { model.avatarState = state; avatar.play(state) }
            .font(.caption).padding(.horizontal, 10).padding(.vertical, 4)
            .background(model.avatarState == state ? Color.accentColor : Color(.tertiarySystemBackground),
                        in: Capsule())
            .foregroundColor(model.avatarState == state ? .white : .primary)
    }
}
