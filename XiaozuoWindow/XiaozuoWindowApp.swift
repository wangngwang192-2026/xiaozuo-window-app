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

// MARK: - Avatar: realtime sync from the logged-in muse.ai account.
// The chat WKWebView itself is probed (selectors borrowed from the
// experimental build's WebSession) for the current account's avatar
// image / animated-video direct link. Video is downloaded with that
// account's cookies into a per-account local cache and looped with
// AVPlayerLooper; image-only avatars become the poster. Probing runs
// on page load, on account switch, on foreground, and every 15s, so
// changing the avatar in the account syncs here without reinstall.
// Explicitly logged out -> native Muse default (Jolly) and the cache
// for that account is cleared. Inconclusive probe (page still loading)
// keeps whatever is showing. No repo-avatar polling anymore.
final class ChatWebRegistry {
    static let shared = ChatWebRegistry()
    private final class WeakBox { weak var webView: WKWebView?; init(_ w: WKWebView) { webView = w } }
    private var boxes: [Int: WeakBox] = [:]
    var onPageLoaded: ((Int) -> Void)?
    func register(_ account: Int, _ webView: WKWebView) { boxes[account] = WeakBox(webView) }
    func webView(_ account: Int) -> WKWebView? { boxes[account]?.webView }
}

final class AvatarPlayer: ObservableObject {
    let player = AVQueuePlayer()
    @Published var poster: UIImage? = nil
    @Published var hasVideo = false
    @Published var videoReady = false
    @Published var diag = "探针未跑"
    private var statusObs: NSKeyValueObservation?
    private var rateObs: NSKeyValueObservation?
    private var looper: AVPlayerLooper?
    private var currentState = "idle"
    private var account = 0
    private var probing = false
    private var playingURL: URL? = nil
    private var dir: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("avatar", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    private func cacheVideo(_ a: Int) -> URL { dir.appendingPathComponent("acct\(a).mp4") }
    private func cachePoster(_ a: Int) -> URL { dir.appendingPathComponent("acct\(a).jpg") }
    private func jolly() -> UIImage? {
        Bundle.main.url(forResource: "avatar-jolly", withExtension: "jpg")
            .flatMap { UIImage(contentsOfFile: $0.path) }
    }

    init() {
        player.isMuted = true
        player.automaticallyWaitsToMinimizeStalling = false
        try? AVAudioSession.sharedInstance().setCategory(.ambient, options: [.mixWithOthers])
        // Watchdog: a looper that silently stalls/pauses (route change,
        // backgrounding, bad item) must not leave a frozen/black circle.
        Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if hasVideo, player.rate == 0 { player.play() }
            }
        }
        showCached(account)
        ChatWebRegistry.shared.onPageLoaded = { [weak self] a in
            guard let self, a == self.account else { return }
            Task { @MainActor in await self.probe() }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in await self.probe() }
        }
        Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                await probe()
            }
        }
    }

    func setAccount(_ a: Int) {
        guard a != account else { return }
        account = a
        showCached(a)
        Task { @MainActor in await probe() }
    }

    private func showCached(_ a: Int) {
        if let img = UIImage(contentsOfFile: cachePoster(a).path) { poster = img }
        else { poster = jolly() }
        let v = cacheVideo(a)
        if FileManager.default.fileExists(atPath: v.path) { playFile(v) }
        else { stopVideo() }
    }

    private func playFile(_ url: URL, force: Bool = false) {
        // force: cache file overwritten at same path with a new avatar;
        // the looper still holds the old item.
        guard force || playingURL != url else { player.play(); return }
        playingURL = url
        videoReady = false
        let item = AVPlayerItem(url: url)
        // Only reveal the video layer once the item is actually ready;
        // before that the poster shows (a not-ready/failed item rendered
        // as a black circle over the poster). On failure drop the video
        // and keep the poster instead of a black/frozen avatar.
        looper?.disableLooping()
        player.removeAllItems()
        looper = AVPlayerLooper(player: player, templateItem: item)
        statusObs = player.observe(\.currentItem?.status, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.playingURL == url,
                      let it = self.player.currentItem else { return }
                if it.status == .readyToPlay {
                    if !self.videoReady { self.diag += " | 播放中" }
                    self.videoReady = true
                    self.player.play()
                } else if it.status == .failed {
                    self.diag = "视频播放失败"
                    self.stopVideo()
                }
            }
        }
        hasVideo = true
        player.play()
    }
    private func stopVideo() {
        playingURL = nil
        looper = nil
        statusObs = nil
        hasVideo = false
        videoReady = false
        player.pause()
        player.removeAllItems()
    }
    // One synced account video serves every state; switching state only
    // changes the ring color in the UI, never restarts the loop.
    func play(_ state: String) {
        currentState = state
        if hasVideo { player.play() }
    }

    private func cookieHeader(_ a: Int) async -> String {
        let store = WKWebsiteDataStore(forIdentifier: accountStores[a]).httpCookieStore
        let cookies: [HTTPCookie] = await withCheckedContinuation { cont in
            store.getAllCookies { cont.resume(returning: $0) }
        }
        let now = Date()
        return cookies.filter { c in
            let d = c.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard d == "muse.ai" || d.hasSuffix(".muse.ai") else { return false }
            if let exp = c.expiresDate, exp <= now { return false }
            return true
        }.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    private func download(_ url: URL, account a: Int) async -> Data? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        if (url.host ?? "").hasSuffix("muse.ai") {
            let header = await cookieHeader(a)
            if !header.isEmpty { req.setValue(header, forHTTPHeaderField: "Cookie") }
        }
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200, data.count > 1000
        else { return nil }
        return data
    }

    @MainActor
    func probe() async {
        guard !probing, let wv = ChatWebRegistry.shared.webView(account) else { return }
        probing = true
        defer { probing = false }
        let a = account
        // Only claim "known" when the cached file really exists, else the
        // probe must fetch the bytes again.
        let stored = UserDefaults.standard.string(forKey: "avatarSrc\(a)") ?? ""
        let known = (!stored.isEmpty && videoReady && FileManager.default.fileExists(atPath: cacheVideo(a).path)) ? stored : ""
        guard let result = try? await wv.callAsyncJavaScript(
                Self.probeJS, arguments: ["knownURL": known], in: nil, contentWorld: .page),
              let json = result as? String,
              let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        else { return }
        let status = (obj["status"] as? String) ?? "unknown"
        diag = (obj["diag"] as? String) ?? status
        if status == "loggedOut" {
            try? FileManager.default.removeItem(at: cacheVideo(a))
            try? FileManager.default.removeItem(at: cachePoster(a))
            UserDefaults.standard.removeObject(forKey: "avatarSrc\(a)")
            if a == account { poster = jolly(); stopVideo() }
            return
        }
        guard status == "found" else { return }
        let src = (obj["url"] as? String) ?? ""
        let isVideo = (obj["video"] as? Bool) ?? false
        // Poster frame drawn in-page (works even for blob videos).
        if let frame = obj["frame"] as? String,
           let comma = frame.firstIndex(of: ","),
           let data = Data(base64Encoded: String(frame[frame.index(after: comma)...])),
           let img = UIImage(data: data),
           (try? Data(contentsOf: cachePoster(a))) != data {
            try? data.write(to: cachePoster(a), options: .atomic)
            if a == account { poster = img }
        }
        if isVideo, let b64 = obj["bytes"] as? String, !b64.isEmpty,
           let data = Data(base64Encoded: b64), data.count > 10_000,
           data.range(of: Data("ftyp".utf8)) != nil {
            // Bytes fetched inside the page itself: works for blob: and
            // signed/CDN links that a native download cannot reach.
            try? data.write(to: cacheVideo(a), options: .atomic)
            UserDefaults.standard.set(src, forKey: "avatarSrc\(a)")
            if a == account { playFile(cacheVideo(a), force: true) }
            return
        }
        if isVideo, let url = URL(string: src), src.hasPrefix("http") {
            if src == known, FileManager.default.fileExists(atPath: cacheVideo(a).path) {
                if a == account { playFile(cacheVideo(a)) }
                return
            }
            if let data = await download(url, account: a), data.count > 10_000,
               data.range(of: Data("ftyp".utf8)) != nil {
                try? data.write(to: cacheVideo(a), options: .atomic)
                UserDefaults.standard.set(src, forKey: "avatarSrc\(a)")
                if a == account { playFile(cacheVideo(a), force: true) }
                return
            }
            // Download failed: keep poster, do not fake animation.
            if a == account, playingURL == nil { hasVideo = false }
            return
        }
        // Image-only avatar.
        if !src.isEmpty, src.hasPrefix("http"), let url = URL(string: src),
           src != known, let data = await download(url, account: a),
           let img = UIImage(data: data) {
            try? data.write(to: cachePoster(a), options: .atomic)
            UserDefaults.standard.set(src, forKey: "avatarSrc\(a)")
            try? FileManager.default.removeItem(at: cacheVideo(a))
            if a == account { poster = img; stopVideo() }
        }
    }

    // Selectors from the experimental build's probe; simplified: no name
    // extraction, no 60-frame sampling (direct video link or poster).
    private static let probeJS = """
    const path = location.pathname || '';
    const bodyText = (document.body && document.body.innerText || '').slice(0, 4000);
    const loginInput = document.querySelector('input[type="password"]')
      || document.querySelector('input[placeholder*="手机号或邮箱"]')
      || document.querySelector('input[placeholder*="Phone or email" i]');
    const loginText = bodyText.includes('登录或创建账户') || bodyText.includes('Log in or create');
    const sels = [
      '[data-hatch-media-owner="avatar-layer"]',
      '[data-hatch-avatar-host]:not([data-hatch-avatar-host-hidden="true"]) video',
      '[data-hatch-avatar-host]:not([data-hatch-avatar-host-hidden="true"]) img',
      '[data-hatch-avatar-host] video',
      '[data-hatch-avatar-host] img',
      '[data-hatch-avatar-media-static] video',
      '[data-hatch-avatar-media-static] img',
      '[class*="hatch-avatar"] video',
      '[class*="hatch-avatar"] img',
      '[data-avatar-parity-side] img',
      '[data-testid*="avatar" i] img',
      'header [class*="avatar" i] img',
      '[class*="avatar" i] img',
      'img[alt*="avatar" i]'
    ];
    const candidates = [];
    for (const sel of sels) {
      for (const el of document.querySelectorAll(sel)) {
        if (el.closest && el.closest('.landing-rebus-avatar-slot')) continue;
        const r = el.getBoundingClientRect();
        if (r.width > 520) continue;
        if (!candidates.includes(el)) candidates.push(el);
      }
    }
    const score = (el) => {
      const r = el.getBoundingClientRect();
      const area = Math.min(r.width, 200) * Math.min(r.height, 200);
      const aspect = r.width && r.height ? Math.min(r.width, r.height) / Math.max(r.width, r.height) : 0;
      return (el.tagName === 'VIDEO' ? 100000 : 0) + area * (0.5 + aspect);
    };
    candidates.sort((a, b) => score(b) - score(a));
    const drawFrame = (el) => {
      try {
        const sw = el.tagName === 'VIDEO' ? el.videoWidth : el.naturalWidth;
        const sh = el.tagName === 'VIDEO' ? el.videoHeight : el.naturalHeight;
        if (!sw || !sh) return '';
        const size = 360;
        const c = document.createElement('canvas');
        c.width = size; c.height = size;
        const side = Math.min(sw, sh);
        c.getContext('2d').drawImage(el, (sw - side) / 2, (sh - side) / 2, side, side, 0, 0, size, size);
        return c.toDataURL('image/jpeg', 0.85);
      } catch (e) { window.__fetchErr = String(e).slice(0, 60); return ''; }
    };
    const fetchBytes = async (src) => {
      try {
        const r = await fetch(src, {credentials: 'include'});
        if (!r.ok) { window.__fetchErr = 'http' + r.status; return ''; }
        const buf = await r.arrayBuffer();
        if (buf.byteLength < 10000 || buf.byteLength > 3000000) return '';
        const u8 = new Uint8Array(buf);
        let bin = '';
        for (let i = 0; i < u8.length; i += 32768) {
          bin += String.fromCharCode.apply(null, u8.subarray(i, i + 32768));
        }
        return btoa(bin);
      } catch (e) { window.__fetchErr = String(e).slice(0, 60); return ''; }
    };
    for (const el of candidates) {
      const src = el.currentSrc || el.src
        || (el.querySelector && el.querySelector('source') || {}).src || el.poster || '';
      if (el.tagName === 'VIDEO') {
        if (!src) continue;
        const bytes = src === knownURL ? '' : await fetchBytes(src);
        return JSON.stringify({status: 'found', url: src, video: true, bytes,
                               frame: src === knownURL ? '' : drawFrame(el),
                               diag: 'video候选' + candidates.length + ' src=' + src.slice(0, 28) + ' 字节=' + bytes.length + (window.__fetchErr ? ' err=' + window.__fetchErr : '')});
      }
      if (el.complete && el.naturalWidth >= 24) {
        return JSON.stringify({status: 'found', url: src, video: false,
                               frame: src === knownURL ? '' : drawFrame(el),
                               diag: '只有图片候选' + candidates.length + ' src=' + src.slice(0, 28)});
      }
    }
    const recorded = (window.__avatarMedia || []).filter(
      (u) => /\\.(mp4|mov|m4v)([?#]|$)/i.test(u));
    if (recorded.length) {
      const src = recorded[recorded.length - 1];
      const bytes = src === knownURL ? '' : await fetchBytes(src);
      return JSON.stringify({status: 'found', url: src, video: true, bytes, frame: '', diag: '钩子视频 字节=' + bytes.length + (window.__fetchErr ? ' err=' + window.__fetchErr : '')});
    }
    if (loginInput || loginText || /login|auth/i.test(path)) {
      return JSON.stringify({status: 'loggedOut', url: '', video: false, frame: '', diag: '未登录'});
    }
    return JSON.stringify({status: 'unknown', url: '', video: false, frame: '', diag: '没找到头像 候选' + candidates.length});
    """
}

struct AvatarVideoView: UIViewRepresentable {
    let player: AVPlayer
    func makeUIView(context: Context) -> PlayerUIView { let v = PlayerUIView(); v.backgroundColor = .clear; v.isOpaque = false; v.playerLayer.player = player; v.playerLayer.videoGravity = .resizeAspectFill; v.playerLayer.backgroundColor = UIColor.clear.cgColor; return v }
    func updateUIView(_ v: PlayerUIView, context: Context) {}
}
final class PlayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

// MARK: - Web view with isolated data store per account
struct IsolatedWebView: UIViewControllerRepresentable {
    let url: URL
    let storeID: UUID?
    var accountIndex: Int? = nil
    func makeCoordinator() -> Coordinator { Coordinator(accountIndex: accountIndex) }
    final class Coordinator: NSObject, WKNavigationDelegate {
        let accountIndex: Int?
        init(accountIndex: Int?) { self.accountIndex = accountIndex }
        func webView(_ w: WKWebView, didFinish n: WKNavigation!) {
            if let a = accountIndex { ChatWebRegistry.shared.onPageLoaded?(a) }
        }
    }
    func makeUIViewController(context: Context) -> WebViewController {
        let cfg = WKWebViewConfiguration()
        if let id = storeID { cfg.websiteDataStore = WKWebsiteDataStore(forIdentifier: id) }
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        if accountIndex != nil {
            // No interactive-widget injection: resizes-content on iOS 27.3
            // has WebKit jump/slide bugs (332686/336534) and stacks a second
            // layout adjustment on the page's own visual-viewport lift.
            // Record avatar media the page itself loads (fetch/XHR/resource
            // timing) so the probe can find the real video URL even when
            // the DOM only holds a blob: or a poster.
            let hook = """
            window.__avatarMedia = window.__avatarMedia || [];
            const rec = (u) => { try { u = String(u || '');
              if (/\\.(mp4|mov|m4v|webp)([?#]|$)/i.test(u) || /avatar/i.test(u)) {
                if (!window.__avatarMedia.includes(u)) window.__avatarMedia.push(u);
              } } catch (_) {} };
            const of = window.fetch;
            if (of && !window.__avatarHooked) { window.__avatarHooked = true;
              window.fetch = function(input, init) {
                rec(typeof input === 'string' ? input : (input && input.url));
                return of.apply(this, arguments);
              };
              const oo = XMLHttpRequest.prototype.open;
              XMLHttpRequest.prototype.open = function(m, u) { rec(u); return oo.apply(this, arguments); };
              try { new PerformanceObserver((l) => {
                for (const e of l.getEntries()) rec(e.name);
              }).observe({entryTypes: ['resource']}); } catch (_) {}
            }
            """
            cfg.userContentController.addUserScript(WKUserScript(source: hook, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.navigationDelegate = context.coordinator
        if let a = accountIndex { ChatWebRegistry.shared.register(a, wv) }
        // Keyboard: web view stays full height; the page's own
        // visualViewport lift handles opening (silky). Dismiss is
        // animated natively in WebViewController via transform, so no
        // height constraint follows the keyboard. SwiftUI outer layer
        // ignoresSafeArea(.keyboard).
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        WKWebView.removeInputAccessoryBar()
        wv.isOpaque = true
        // Chat page is dark; a white webview bg flashed at the edges.
        let bg: UIColor = accountIndex != nil
            ? UIColor(red: 0.09, green: 0.09, blue: 0.10, alpha: 1) : .white
        wv.backgroundColor = bg
        wv.scrollView.backgroundColor = bg
        wv.load(URLRequest(url: url))
        return WebViewController(webView: wv)
    }
    func updateUIViewController(_ vc: WebViewController, context: Context) {}
}

// Hosts the WKWebView at full container height at all times. Opening:
// the page's visualViewport lift moves the composer (silky, untouched).
// Dismissing: continuously resizing the web view (0.5.6 guide) made the
// page reflow asynchronously — composer vanished, landed at the bottom,
// then flashed back. Instead, on keyboardWillHide the composer is about
// to drop to the full-height bottom in one step, so shift the whole web
// view up by the keyboard overlap (composer looks unmoved), wait two
// animation frames for the page reflow to paint, then animate the
// transform back to identity with the keyboard's own duration/curve.
final class WebViewController: UIViewController {
    private let webView: WKWebView
    private var dismissAnimator: UIViewPropertyAnimator?
    private var dismissToken = 0
    private var offsetObs: NSKeyValueObservation?
    private var pinnedOffset: CGPoint?
    private var snapshot: UIView?
    // Cold-start first keyboard: WebKit scrolls the focused composer
    // into view by panning scrollView.contentOffset, stacking on the
    // page's own visualViewport lift -> content pushed far up, composer
    // mid-screen; after dismiss the stale pan leaves a blank area until
    // it resets. Later shows don't pan (caret already in the visual
    // viewport). Track the hidden-keyboard baseline offset and pin to
    // it only during the first show; opening animation untouched after.
    private var showCount = 0
    private var baselineOffset: CGPoint = .zero
    private var baselineObs: NSKeyValueObservation?
    private var showPinObs: NSKeyValueObservation?
    private var keyboardVisible = false
    init(webView: WKWebView) { self.webView = webView; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = webView.backgroundColor
        view.clipsToBounds = true
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.topAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        baselineObs = webView.scrollView.observe(\.contentOffset, options: [.new]) { [weak self] sv, _ in
            guard let self, !self.keyboardVisible, self.showPinObs == nil else { return }
            self.baselineOffset = sv.contentOffset
        }
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(keyboardWillShow(_:)),
                       name: UIResponder.keyboardWillShowNotification, object: nil)
        nc.addObserver(self, selector: #selector(keyboardWillHide(_:)),
                       name: UIResponder.keyboardWillHideNotification, object: nil)
    }
    deinit { NotificationCenter.default.removeObserver(self) }

    private func containsFirstResponder(_ v: UIView) -> Bool {
        if v.isFirstResponder { return true }
        return v.subviews.contains { containsFirstResponder($0) }
    }
    private func logState(_ tag: String) {
        let off = webView.scrollView.contentOffset
        let f = webView.frame
        webView.evaluateJavaScript(
            "JSON.stringify({h: visualViewport.height, ot: visualViewport.offsetTop})"
        ) { r, _ in
            NSLog("[kb] %@ frame=(%.1f,%.1f,%.1f,%.1f) contentOffset=(%.1f,%.1f) visualViewport=%@",
                  tag, f.origin.x, f.origin.y, f.width, f.height,
                  off.x, off.y, String(describing: r))
        }
    }
    @objc private func keyboardWillShow(_ n: Notification) {
        // Rapid re-open mid-dismiss: cancel and snap back to identity so
        // the page lift starts from the true position.
        dismissToken += 1
        dismissAnimator?.stopAnimation(true)
        dismissAnimator = nil
        offsetObs = nil; pinnedOffset = nil
        snapshot?.removeFromSuperview(); snapshot = nil
        webView.transform = .identity
        guard containsFirstResponder(webView) else { return }
        showCount += 1
        keyboardVisible = true
        let count = showCount
        logState("willShow#\(count)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.logState("willShow#\(count)+400ms")
        }
        // First show only: pin contentOffset to the pre-keyboard baseline
        // so WebKit's focus pan can't stack on the page lift. Released
        // after the keyboard animation settles; later shows untouched.
        if count == 1 {
            let pin = baselineOffset
            webView.scrollView.contentOffset = pin
            showPinObs = webView.scrollView.observe(\.contentOffset, options: [.new]) { sv, _ in
                if sv.contentOffset != pin { sv.contentOffset = pin }
            }
            let duration = (n.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? NSNumber)?.doubleValue ?? 0.25
            DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.35) { [weak self] in
                self?.showPinObs = nil
                self?.logState("willShow#1 pinReleased")
            }
        }
    }
    @objc private func keyboardWillHide(_ n: Notification) {
        keyboardVisible = false
        guard view.window != nil, containsFirstResponder(webView),
              let frame = (n.userInfo?[UIResponder.keyboardFrameBeginUserInfoKey] as? NSValue)?.cgRectValue
        else { return }
        let kbInView = view.convert(frame, from: nil)
        let overlap = min(max(view.bounds.maxY - kbInView.minY, 0), view.bounds.height)
        guard overlap > 1 else { return }
        let duration = (n.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? NSNumber)?.doubleValue ?? 0.25
        dismissToken += 1
        let token = dismissToken
        dismissAnimator?.stopAnimation(true); dismissAnimator = nil
        let t0 = CACurrentMediaTime()
        NSLog("[kb] willHide t=%.3f overlap=%.1f", t0, overlap)
        logState("willHide")
        // 0.5.8: applying translateY before the page reflowed to full
        // height made content jump up then drop ~100pt. Cover the web
        // view with a snapshot at its current position first; underneath
        // it the page reflows unseen. Only once two rAFs confirm the
        // reflow do we swap snapshot -> transform in the same frame.
        webView.transform = .identity
        snapshot?.removeFromSuperview()
        if let snap = webView.snapshotView(afterScreenUpdates: false) {
            snap.frame = webView.frame
            snap.isUserInteractionEnabled = false
            view.addSubview(snap)
            snapshot = snap
        } else { snapshot = nil }
        // WKWebView's own keyboard pan would stack a second displacement:
        // pin scrollView.contentOffset for the dismiss duration.
        pinnedOffset = webView.scrollView.contentOffset
        offsetObs = webView.scrollView.observe(\.contentOffset, options: [.new]) { [weak self] sv, _ in
            guard let self, let pin = self.pinnedOffset, sv.contentOffset != pin else { return }
            sv.contentOffset = pin
        }
        var started = false
        let start: () -> Void = { [weak self] in
            guard let self, !started, token == self.dismissToken else { return }
            started = true
            let t1 = CACurrentMediaTime()
            NSLog("[kb] reflowed t=%.3f reflowMs=%.1f", t1, (t1 - t0) * 1000)
            self.logState("reflowed")
            // Same frame: drop the snapshot, shift the (now reflowed)
            // web view up by the overlap so the composer is back where
            // the snapshot showed it, then animate down with keyboard.
            self.snapshot?.removeFromSuperview(); self.snapshot = nil
            self.webView.transform = CGAffineTransform(translationX: 0, y: -overlap)
            NSLog("[kb] animStart t=%.3f sinceWillHideMs=%.1f",
                  CACurrentMediaTime(), (CACurrentMediaTime() - t0) * 1000)
            let timing = UICubicTimingParameters(
                controlPoint1: CGPoint(x: 0.38, y: 0.7),
                controlPoint2: CGPoint(x: 0.125, y: 1.0))
            let anim = UIViewPropertyAnimator(duration: max(duration, 0.05), timingParameters: timing)
            anim.addAnimations { self.webView.transform = .identity }
            anim.addCompletion { [weak self] _ in
                guard let self, token == self.dismissToken else { return }
                self.dismissAnimator = nil
                self.offsetObs = nil; self.pinnedOffset = nil
                self.logState("dismissed")
            }
            self.dismissAnimator = anim
            anim.startAnimation()
        }
        // Wait for the page reflow to paint (two rAFs), with a fallback.
        webView.evaluateJavaScript(
            "new Promise(r => requestAnimationFrame(() => requestAnimationFrame(() => r(1))))"
        ) { _, _ in DispatchQueue.main.async { start() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { start() }
    }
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

// MARK: - Desktop
struct DesktopView: View {
    @StateObject var model = DesktopModel()
    @StateObject var avatar = AvatarPlayer()
    @StateObject var updater = Updater()

    var avatarSize: CGFloat { 168 }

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
                        if avatar.hasVideo && avatar.videoReady {
                            AvatarVideoView(player: avatar.player)
                        }
                    }
                    .frame(width: avatarSize, height: avatarSize)
                    .clipShape(Circle())
                    .overlay(Circle().stroke(
                        model.avatarState == "listen" ? Color.cyan
                        : model.avatarState == "speak" ? Color.orange
                        : Color.white.opacity(0.8), lineWidth: 2))
                    .onTapGesture {
                        withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) { model.focus(.chat) }
                    }
                    HStack(spacing: 8) {
                        stateButton("待机", "idle"); stateButton("倾听", "listen"); stateButton("说话", "speak")
                    }
                    Text(avatar.diag).font(.system(size: 10)).foregroundColor(.white.opacity(0.75)).lineLimit(2).multilineTextAlignment(.center).padding(.horizontal, 24)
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
            .onAppear { model.layoutDefault(geo.size); avatar.setAccount(model.account) }
            .onChange(of: model.account) { _, new in avatar.setAccount(new) }
        }
        // Keyboard avoidance lives in WebViewController (full-height web
        // view + dismiss transform); SwiftUI safe area stays put.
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
    var dispSize: CGSize { effSize }
    var dispOffset: CGSize { effOffset }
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
            ZStack(alignment: .top) {
                Color(red: 0.09, green: 0.09, blue: 0.10)
                WindowContent(kind: win.kind, account: model.account,
                              avatarState: model.avatarState, avatar: avatar) { state in
                    model.avatarState = state; avatar.play(state)
                }
                .equatable()
                .frame(width: effSize.width, height: max(120, effSize.height - 42))
            }
            .frame(width: effSize.width, height: max(120, effSize.height - 42))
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
                                    storeID: accountStores[i], accountIndex: i)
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
