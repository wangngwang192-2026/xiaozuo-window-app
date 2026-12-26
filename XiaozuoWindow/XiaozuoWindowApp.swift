import SwiftUI
import WebKit
import AVFoundation

@main
struct XiaozuoWindowApp: App {
    var body: some Scene {
        WindowGroup { DesktopView() }
    }
}

// MARK: - App model
final class DesktopModel: ObservableObject {
    @Published var account = 0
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
    var gravity: AVLayerVideoGravity = .resizeAspectFill
    func makeUIView(context: Context) -> PlayerUIView { let v = PlayerUIView(); v.backgroundColor = .clear; v.isOpaque = false; v.playerLayer.player = player; v.playerLayer.videoGravity = gravity; v.playerLayer.backgroundColor = UIColor.clear.cgColor; return v }
    func updateUIView(_ v: PlayerUIView, context: Context) { v.playerLayer.videoGravity = gravity }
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
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        weak var webView: WKWebView?
        private var lastDiag = ""
        func userContentController(_ ucc: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard message.name == "xzDiag", let body = message.body as? String,
                  body != lastDiag else { return }
            lastDiag = body
            NSLog("[xzDiag] %@", body)
            guard let data = body.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let bgStr = obj["bg"] as? String else { return }
            let nums = bgStr.replacingOccurrences(of: "rgba(", with: "")
                .replacingOccurrences(of: "rgb(", with: "")
                .replacingOccurrences(of: ")", with: "")
                .split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            guard nums.count >= 3 else { return }
            let color = UIColor(red: nums[0] / 255, green: nums[1] / 255,
                                blue: nums[2] / 255, alpha: 1)
            DispatchQueue.main.async { [weak self] in
                guard let wv = self?.webView else { return }
                wv.backgroundColor = color
                wv.scrollView.backgroundColor = color
                wv.superview?.backgroundColor = color
                wv.window?.backgroundColor = color
                NotificationCenter.default.post(
                    name: Notification.Name("xzPageBg"), object: color)
            }
        }
        let accountIndex: Int?
        init(accountIndex: Int?) { self.accountIndex = accountIndex }
        func webView(_ w: WKWebView, didFinish n: WKNavigation!) {
            let top = w.safeAreaInsets.top
            if top > 0 {
                w.evaluateJavaScript(
                    "window.__xzSafeTop=\(top);window.__xzApplyTop&&window.__xzApplyTop()",
                    completionHandler: nil)
            }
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
            let hideTop = """
            (function () {
              if (window.__xzHideTop) return; window.__xzHideTop = true;
              var css = '[data-hatch-avatar-host],[data-hatch-media-owner="avatar-layer"],'
                + '[data-hatch-avatar-media-static],[class*="hatch-avatar"]'
                + '{opacity:0 !important;pointer-events:none !important;}'
                // The native shell locks the outer WKWebView scroll view;
                // stop scroll chaining / rubber-banding inside the page
                // too, while leaving the message list itself scrollable.
                // Near-black page base matches the avatar video's black
                // so the status-bar strip is not a grey slab.
                + 'html,body{overscroll-behavior:none !important;}'
                + '*{overscroll-behavior:none !important;}';
              var sels = ['[data-hatch-avatar-host] video', '[data-hatch-avatar-host] img',
                '[data-hatch-avatar-media-static] video', '[data-hatch-avatar-media-static] img',
                '[class*="hatch-avatar"] video', '[class*="hatch-avatar"] img'];
              var apply = function () { try {
                if (!document.getElementById('xz-hide-style')) {
                  var st = document.createElement('style');
                  st.id = 'xz-hide-style'; st.textContent = css;
                  (document.head || document.documentElement).appendChild(st);
                }
                // Name card: short text sibling next to the avatar inside a
                // small top pill. Never touch anything containing a button
                // (web menu / phone / gift stay usable).
                for (var i = 0; i < sels.length; i++) {
                  var els = document.querySelectorAll(sels[i]);
                  for (var j = 0; j < els.length; j++) {
                    var el = els[j], r = el.getBoundingClientRect();
                    if (r.top > 180 || r.width === 0) continue;
                    var node = el;
                    for (var d = 0; node && d < 4; d++, node = node.parentElement) {
                      if (d === 0) continue;
                      var nr = node.getBoundingClientRect();
                      if (nr.height > 140 || nr.width > 320 || nr.top > 180) continue;
                      var kids = node.querySelectorAll(':scope > *');
                      for (var k = 0; k < kids.length; k++) {
                        var kid = kids[k];
                        if (kid.contains(el) || kid.tagName === 'BUTTON') continue;
                        if (kid.querySelector('video,button')) continue;
                        var t = (kid.textContent || '').replace(/\\s+/g, ' ').trim();
                        var kr = kid.getBoundingClientRect();
                        if (t.length >= 1 && t.length <= 30 && kr.height <= 80 && kr.top <= 180) {
                          kid.style.opacity = '0';
                          kid.style.pointerEvents = 'none';
                        }
                      }
                    }
                  }
                }
                // Web top controls (menu / phone / gift): align them on
                // the row just below the Dynamic Island, level with the
                // native ellipsis button. Right-side controls shift left
                // 52px to leave the far-right slot to that native button.
                // The native avatar overlay has feathered transparent
                // windows over these slots, so the real web buttons show
                // through and stay clickable (overlay ignores touches).
                // env(safe-area-inset-top) is 0 in WKWebView unless the
                // page opts into viewport-fit=cover, which dropped the
                // menu button behind the status-bar clock. Native side
                // injects the real inset as __xzSafeTop; fall back to
                // env(), then to the Dynamic Island inset on tall phones.
                var safeTop = window.__xzSafeTop || 0;
                if (!safeTop) {
                  try {
                    var probe = document.createElement('div');
                    probe.style.cssText = 'position:fixed;top:0;left:0;width:0;height:0;'
                      + 'padding-top:env(safe-area-inset-top);visibility:hidden;pointer-events:none;';
                    document.documentElement.appendChild(probe);
                    safeTop = parseFloat(getComputedStyle(probe).paddingTop) || 0;
                    probe.remove();
                  } catch (_) {}
                }
                if (safeTop < 40) safeTop = window.innerHeight > 700 ? 59 : 20;
                var targetY = safeTop + 26;
                // Recompute the untransformed base every scan by
                // subtracting the translate we already applied: a base
                // recorded once at documentEnd goes stale when the SPA
                // re-renders or lays out late, which left the left
                // hamburger behind the status-bar clock while phone /
                // gift (recorded correctly) moved down. Icon <img>
                // buttons and labelled buttons are controls too; only
                // the avatar host itself is excluded.
                var controls = document.querySelectorAll('button,[role="button"],a');
                var aligned = [];
                for (var c = 0; c < controls.length; c++) {
                  var btn = controls[c];
                  if (btn.closest && btn.closest('[data-hatch-avatar-host],[class*="hatch-avatar"]')) continue;
                  var br = btn.getBoundingClientRect();
                  if (br.width === 0 || br.height === 0) continue;
                  // Natural (unpinned) centre: once pinned fixed, the
                  // desired centre is remembered on the node; a fresh
                  // SPA node computes it from its natural position.
                  var cx = parseFloat(btn.dataset.xzCx || '');
                  if (!cx) {
                    var baseX = br.left + br.width / 2;
                    var baseY = br.top + br.height / 2;
                    if (baseY > 180 || br.width < 20 || br.width > 90
                        || br.height < 20 || br.height > 80) continue;
                    if (baseX > 110 && baseX < window.innerWidth - 170) continue;
                    if (btn.querySelector('video')) continue;
                    if (btn.querySelector('img') && br.width > 56) continue;
                    var bt = (btn.textContent || '').replace(/\\s+/g, '').trim();
                    if (bt.length > 12) continue;
                    cx = baseX > window.innerWidth / 2 ? baseX - 52 : 36;
                    btn.dataset.xzCx = String(cx);
                  }
                  // The page header bar carries a backdrop blur and
                  // scrolls with the chat list: buttons inside it
                  // vanished / half-clipped while scrolling, under a
                  // blurred slab. Strip backdrop blur and translucent
                  // backgrounds from top-bar ancestors, and clear
                  // ancestor transforms/filters that would break
                  // position:fixed pinning.
                  var anc = btn.parentElement;
                  for (var a = 0; anc && a < 8; a++, anc = anc.parentElement) {
                    var acs = getComputedStyle(anc);
                    if (acs.backdropFilter && acs.backdropFilter !== 'none') {
                      anc.style.backdropFilter = 'none';
                      anc.style.webkitBackdropFilter = 'none';
                    }
                    var ar = anc.getBoundingClientRect();
                    if (ar.top < 180 && ar.height < 200
                        && ar.width > window.innerWidth * 0.8) {
                      anc.style.background = 'transparent';
                      anc.style.backgroundColor = 'transparent';
                    }
                    if (anc !== document.body && anc !== document.documentElement
                        && acs.transform && acs.transform !== 'none'
                        && !anc.closest('[data-hatch-avatar-host]')) {
                      anc.style.transform = 'none';
                    }
                  }
                  // Pin to the viewport row below the Dynamic Island:
                  // fixed positioning keeps all three buttons fully
                  // visible and clickable while the chat scrolls.
                  btn.style.position = 'fixed';
                  btn.style.left = Math.round(cx - br.width / 2) + 'px';
                  btn.style.top = Math.round(targetY - br.height / 2) + 'px';
                  btn.style.right = 'auto';
                  btn.style.bottom = 'auto';
                  btn.style.margin = '0';
                  btn.style.transform = 'none';
                  btn.style.zIndex = '2147483647';
                  btn.style.opacity = '1';
                  btn.style.visibility = 'visible';
                  btn.style.pointerEvents = 'auto';
                  aligned.push(btn);
                }
                // Report the three top buttons' real rects after
                // alignment so top equality is checkable in the log /
                // diagnostics instead of by eye.
                var rects = aligned.map(function (b) {
                  var r = b.getBoundingClientRect();
                  return {left: Math.round(r.left), top: Math.round(r.top),
                          width: Math.round(r.width), height: Math.round(r.height),
                          label: (b.getAttribute('aria-label') || b.textContent || '')
                            .replace(/\\s+/g, ' ').trim().slice(0, 24)};
                }).sort(function (a, b) { return a.left - b.left; });
                window.__xzTopRects = rects;
                // Sample the page's real background (body, then a
                // full-viewport root child, then html) and hand it to
                // native: keyboard corners / dismiss strip must match
                // the page, not a hard-coded color. Theme changes are
                // picked up by the 2s rescan.
                var pageBg = '';
                var bgCands = [document.body, document.documentElement];
                if (document.body) {
                  for (var q = 0; q < document.body.children.length; q++) {
                    var ch = document.body.children[q], cr = ch.getBoundingClientRect();
                    if (cr.width > window.innerWidth * 0.8
                        && cr.height > window.innerHeight * 0.8) bgCands.splice(1, 0, ch);
                  }
                }
                for (var q2 = 0; q2 < bgCands.length && !pageBg; q2++) {
                  if (!bgCands[q2]) continue;
                  var cbg = getComputedStyle(bgCands[q2]).backgroundColor || '';
                  var mm = cbg.match(/rgba?\\(([^)]+)\\)/);
                  if (mm) {
                    var nums = mm[1].split(',').map(Number);
                    if (nums.length < 4 || nums[3] > 0.05) pageBg = cbg;
                  }
                }
                window.__xzPageBg = pageBg;
                try {
                  if (window.webkit && window.webkit.messageHandlers
                      && window.webkit.messageHandlers.xzDiag) {
                    window.webkit.messageHandlers.xzDiag.postMessage(
                      JSON.stringify({rects: rects, bg: pageBg}));
                  }
                } catch (_) {}
                if (window.__xzPadExtra !== undefined && window.__xzSetPad) {
                  window.__xzSetPad(window.__xzPadExtra, 0);
                }
              } catch (_) {} };
              window.__xzApplyTop = apply;
              apply();
              setInterval(apply, 2000);
            })();
            """
            cfg.userContentController.addUserScript(WKUserScript(source: hideTop, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
            cfg.userContentController.add(context.coordinator, name: "xzDiag")
        }
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.navigationDelegate = context.coordinator
        context.coordinator.webView = wv
        if accountIndex != nil {
            // Appearance follows the system (light/dark); no forced
            // style. Native layers follow the sampled page color.
            wv.overrideUserInterfaceStyle = .unspecified
        }
        if let a = accountIndex { ChatWebRegistry.shared.register(a, wv) }
        // Keyboard: web view stays full height; the page's own
        // visualViewport lift handles opening (silky). Dismiss is
        // animated natively in WebViewController via transform, so no
        // height constraint follows the keyboard. SwiftUI outer layer
        // ignoresSafeArea(.keyboard).
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        if accountIndex != nil {
            // Chat shell: the page must never drag as a whole (the
            // bottom icon row slid above the composer). Outer scroll
            // view locked at zero; the message list scrolls inside
            // the page. Browser window keeps normal scrolling.
            wv.scrollView.isScrollEnabled = false
            wv.scrollView.bounces = false
            wv.scrollView.alwaysBounceVertical = false
            wv.scrollView.alwaysBounceHorizontal = false
            wv.scrollView.contentOffset = .zero
        }
        WKWebView.removeInputAccessoryBar()
        // Cold start: transparent web view over the system background
        // (launch screen uses the same adaptive color), so no white
        // flash in dark mode / black flash in light mode while the
        // page loads. Once the page paints, the sampled page color
        // recolors window/root/web layers, keeping keyboard rounded
        // corners and the dismiss strip matched to the page.
        wv.isOpaque = false
        let bg: UIColor = .systemBackground
        wv.backgroundColor = bg
        wv.scrollView.backgroundColor = bg
        wv.load(URLRequest(url: url))
        return WebViewController(webView: wv, lockOuterScroll: accountIndex != nil)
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
    private let lockOuterScroll: Bool
    private var scrollLockObs: NSKeyValueObservation?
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
    init(webView: WKWebView, lockOuterScroll: Bool = false) {
        self.webView = webView
        self.lockOuterScroll = lockOuterScroll
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // Keyboard rounded corners reveal the app window behind them;
        // it must carry the page base color, not default black.
        if lockOuterScroll { view.window?.backgroundColor = webView.backgroundColor }
    }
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
        if lockOuterScroll {
            // Pin the outer offset at zero for good: user drags, WebKit
            // focus pans and keyboard transitions can never leave the
            // page (and its bottom icon row) displaced. Registered
            // before the baseline observer so the baseline stays zero.
            let sv = webView.scrollView
            sv.isScrollEnabled = false
            sv.bounces = false
            sv.alwaysBounceVertical = false
            sv.alwaysBounceHorizontal = false
            sv.contentOffset = .zero
            scrollLockObs = sv.observe(\.contentOffset, options: [.new]) { sv, _ in
                if sv.contentOffset != .zero { sv.contentOffset = .zero }
            }
        }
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
    private var lastSafeTop: CGFloat = 0
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let top = view.safeAreaInsets.top
        if lockOuterScroll, top > 0, abs(top - lastSafeTop) > 0.5 {
            lastSafeTop = top
            webView.evaluateJavaScript(
                "window.__xzSafeTop=\(top);window.__xzApplyTop&&window.__xzApplyTop()",
                completionHandler: nil)
        }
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

// MARK: - Immersive shell
// Chat web view fills the whole screen at a constant size (keyboard
// handling in WebViewController assumes that and is untouched). The
// synced avatar floats over the top ~40% with a gradient into the chat
// background; it never intercepts touches. Keyboard up: avatar shrinks
// to a small circle at the top, animated with the keyboard's own
// duration/curve from the notification. Account / browser / update /
// diagnostics live in one frosted menu button on the same row as the
// web page's own top controls (menu / phone / gift), just below the
// Dynamic Island; the avatar overlay has transparent windows over the
// web controls so they show through and stay clickable.
struct DesktopView: View {
    @StateObject var model = DesktopModel()
    @StateObject var avatar = AvatarPlayer()
    @StateObject var updater = Updater()
    @State private var avatarProgress: CGFloat = 0  // 0 big, 1 small circle
    @State private var displayName = ""
    @State private var browserMounted = false
    @State private var browserShown = false

    @State private var bg = Color(UIColor.systemBackground)
    private var chatBg: Color { bg }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .top) {
                bg.ignoresSafeArea()

                // Chat page, full screen to the bottom edge. Only the
                // page's own icon row remains; no app bottom bar.
                ChatWebViews(account: model.account)
                    .ignoresSafeArea()

                avatarOverlay(geo: geo)

                // Browser, mounted once and kept alive like the chats.
                if browserMounted {
                    ZStack(alignment: .top) {
                        bg.ignoresSafeArea()
                        IsolatedWebView(url: URL(string: "https://www.baidu.com")!, storeID: nil)
                            .padding(.top, 48)
                            .ignoresSafeArea(.container, edges: .bottom)
                        HStack {
                            Button {
                                withAnimation(.easeOut(duration: 0.25)) { browserShown = false }
                            } label: {
                                Label("返回聊天", systemImage: "chevron.left")
                                    .font(.subheadline)
                                    .padding(.horizontal, 12).padding(.vertical, 7)
                                    .background(.ultraThinMaterial, in: Capsule())
                            }
                            Spacer()
                            Text("浏览器").font(.subheadline.bold()).foregroundColor(.primary)
                            Spacer()
                            Color.clear.frame(width: 92, height: 1)
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, 6)
                    }
                    .opacity(browserShown ? 1 : 0)
                    .allowsHitTesting(browserShown)
                }

                // One frosted menu button on the web controls' row,
                // just below the Dynamic Island (safe-area top + 6,
                // center +26 — the injected script aligns the web
                // menu / phone / gift buttons to the same center).
                if !browserShown {
                    HStack {
                        Spacer()
                        menuButton
                    }
                    .padding(.trailing, 12)
                    .padding(.top, 6)
                }
            }
            .onAppear {
                avatar.setAccount(model.account)
                for scene in UIApplication.shared.connectedScenes {
                    (scene as? UIWindowScene)?.windows.forEach {
                        $0.backgroundColor = .systemBackground
                        $0.overrideUserInterfaceStyle = .unspecified
                    }
                }
                setChatTopPad(big: true, duration: 0)
            }
            .onChange(of: model.account) { _, new in displayName = ""; avatar.setAccount(new); setChatTopPad(big: avatarProgress < 0.5, duration: 0) }
            .task(id: model.account) { await nameLoop() }
            .onReceive(NotificationCenter.default.publisher(
                for: Notification.Name("xzPageBg"))) { n in
                if let c = n.object as? UIColor { bg = Color(c) }
            }
            .onReceive(NotificationCenter.default.publisher(
                for: UIResponder.keyboardWillShowNotification)) { n in
                animateKeyboard(n, up: true)
            }
            .onReceive(NotificationCenter.default.publisher(
                for: UIResponder.keyboardWillHideNotification)) { n in
                animateKeyboard(n, up: false)
            }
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

    private func animateKeyboard(_ n: Notification, up: Bool) {
        let duration = (n.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? NSNumber)?.doubleValue ?? 0.25
        // Same duration/curve as the keyboard; re-targeting mid-flight
        // (rapid open/close) animates from the current interpolated
        // value, so the avatar never sticks between states.
        withAnimation(.timingCurve(0.38, 0.7, 0.125, 1.0, duration: max(duration, 0.05))) {
            avatarProgress = up ? 1 : 0
        }
        setChatTopPad(big: !up, duration: duration)
    }

    // Chat message list top whitespace follows the avatar height with
    // the keyboard's duration/curve, so messages are never under the
    // expanding avatar (the ghosting) and never jump when it shrinks.
    private func setChatTopPad(big: Bool, duration: Double) {
        guard let wv = ChatWebRegistry.shared.webView(model.account) else { return }
        let bigH = UIScreen.main.bounds.height * 0.40
        let extra = big ? max(0, bigH - 59 - 52) : 0
        let ms = Int(max(duration, 0) * 1000)
        wv.evaluateJavaScript("""
        window.__xzPadExtra = \(Int(extra));
        window.__xzSetPad = function(extra, ms) { try {
          var els = document.querySelectorAll('div,main,section');
          var best = null, bestScore = 0;
          for (var i = 0; i < els.length; i++) {
            var el = els[i], cs = getComputedStyle(el);
            if (!/(auto|scroll)/.test(cs.overflowY)) continue;
            if (el.scrollHeight <= el.clientHeight + 40) continue;
            var r = el.getBoundingClientRect();
            if (r.width < window.innerWidth * 0.7 || r.height < window.innerHeight * 0.3) continue;
            var score = el.clientHeight * el.clientWidth;
            if (score > bestScore) { bestScore = score; best = el; }
          }
          if (!best) return;
          window.__xzPadEl = best;
          if (best.dataset.xzPadBase === undefined) {
            best.dataset.xzPadBase = parseFloat(getComputedStyle(best).paddingTop) || 0;
          }
          var target = parseFloat(best.dataset.xzPadBase) + extra;
          if (ms === 0 && Math.abs((parseFloat(best.style.paddingTop) || 0) - target) < 1) return;
          best.style.transition = 'padding-top ' + ms + 'ms cubic-bezier(0.38,0.7,0.125,1)';
          best.style.paddingTop = target + 'px';
        } catch (_) {} };
        window.__xzSetPad(\(Int(extra)), \(ms));
        """, completionHandler: nil)
    }

    // Big avatar from the very top of the screen, full width, ~40%
    // tall. The square video/poster is laid out at full width and
    // top-aligned (only its bottom is clipped by the 40% frame, the
    // head is never cropped), over a pure-black -> chat-background
    // gradient. All four edges fade out through a gradient mask
    // (top ~60, sides ~30, bottom ~100) so no rectangle boundary or
    // grey side seams remain. Feathered transparent windows in the
    // mask reveal the web page's own top controls (menu left,
    // phone/gift right, shifted left by the injected script) on the
    // row below the Dynamic Island; the overlay never intercepts
    // touches, so those buttons stay clickable. Keyboard up: small
    // circle at the top instead, no mask fades or windows.
    @ViewBuilder
    private func avatarOverlay(geo: GeometryProxy) -> some View {
        // One view for both states: only position, size and corner
        // radius interpolate (driven by avatarProgress with the
        // keyboard's duration/curve). Poster/video keep one constant
        // aspect-fit, so nothing pops mid-animation.
        let bigH = (geo.size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom) * 0.40
        let t = avatarProgress
        let w = geo.size.width + (56 - geo.size.width) * t
        let h = bigH + (56 - bigH) * t
        ZStack(alignment: .bottom) {
            ZStack(alignment: .top) {
                // Opaque backing: chat text never shows through the
                // person; bottom melts into the chat base color.
                LinearGradient(
                    stops: [.init(color: .black, location: 0),
                            .init(color: .black, location: 0.55),
                            .init(color: chatBg, location: 1)],
                    startPoint: .top, endPoint: .bottom)
                    .frame(width: w, height: h)
                ZStack {
                    if let poster = avatar.poster {
                        Image(uiImage: poster)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                    }
                    if avatar.hasVideo && avatar.videoReady {
                        AvatarVideoView(player: avatar.player,
                                        gravity: .resizeAspect)
                    }
                }
                .frame(width: w, height: w)
                .clipped()
            }
            .frame(width: w, height: h, alignment: .top)
            .clipped()
            .mask(avatarMask(w: w, h: h, safeTop: geo.safeAreaInsets.top, t: t))
            Text(displayName)
                .font(.headline)
                .foregroundColor(.white)
                .shadow(color: .black.opacity(0.6), radius: 4, y: 1)
                .padding(.bottom, 10)
                .opacity(1 - t)
        }
        .frame(width: w, height: h)
        .clipShape(RoundedRectangle(cornerRadius: 28 * t))
        .padding(.top, 2 * t)
        // Expanded: physical top edge. Small: inside the safe area.
        .offset(y: -geo.safeAreaInsets.top * (1 - t))
        .allowsHitTesting(false)
    }

    // Four-edge gradient fade multiplied together, with destination-out
    // windows over the web top controls. Fade lengths and window
    // opacity scale with (1 - t) so the shrink/expand is continuous.
    @ViewBuilder
    private func avatarMask(w: CGFloat, h: CGFloat, safeTop: CGFloat, t: CGFloat) -> some View {
        let topFade: CGFloat = 60 * (1 - t)
        let sideFade: CGFloat = 30 * (1 - t)
        let bottomFade: CGFloat = 100 * (1 - t)
        ZStack {
            Rectangle()
                .fill(LinearGradient(
                    stops: [.init(color: .clear, location: 0),
                            .init(color: .black, location: min(topFade / max(h, 1), 0.45)),
                            .init(color: .black, location: max(1 - bottomFade / max(h, 1), 0.55)),
                            .init(color: .clear, location: 1)],
                    startPoint: .top, endPoint: .bottom))
                .mask(Rectangle().fill(LinearGradient(
                    stops: [.init(color: .clear, location: 0),
                            .init(color: .black, location: min(sideFade / max(w, 1), 0.45)),
                            .init(color: .black, location: max(1 - sideFade / max(w, 1), 0.55)),
                            .init(color: .clear, location: 1)],
                    startPoint: .leading, endPoint: .trailing)))
            // Transparent windows for the web menu (left) and
            // phone/gift (right, shifted left of the native ellipsis),
            // centered on the controls row below the Dynamic Island.
            RoundedRectangle(cornerRadius: 22)
                .fill(Color.black)
                .frame(width: 100, height: 76)
                .blur(radius: 2)
                .blendMode(.destinationOut)
                .position(x: 36, y: safeTop + 26)
                .opacity(1 - t)
            RoundedRectangle(cornerRadius: 22)
                .fill(Color.black)
                .frame(width: 170, height: 76)
                .blur(radius: 2)
                .blendMode(.destinationOut)
                .position(x: w - 104, y: safeTop + 26)
                .opacity(1 - t)
        }
        .frame(width: w, height: h)
        .compositingGroup()
    }

    private var menuButton: some View {
        Menu {
            Section("账号") {
                ForEach(0..<3, id: \.self) { i in
                    Button {
                        model.account = i
                    } label: {
                        if model.account == i {
                            Label("号\(i + 1)", systemImage: "checkmark")
                        } else {
                            Text("号\(i + 1)")
                        }
                    }
                }
            }
            Button {
                browserMounted = true
                withAnimation(.easeOut(duration: 0.25)) { browserShown = true }
            } label: {
                Label("浏览器", systemImage: "globe")
            }
            Button {
                updater.check()
            } label: {
                Label(updater.progress != nil ? "下载\(Int((updater.progress ?? 0) * 100))%"
                      : updater.busy ? "检查中" : "更新",
                      systemImage: "arrow.down.circle")
            }
            .disabled(updater.busy)
            Divider()
            Button {
                UIPasteboard.general.string = avatar.diag
            } label: {
                Label("诊断：\(avatar.diag)", systemImage: "info.circle")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(.white)
                .frame(width: 40, height: 40)
                .background(.ultraThinMaterial, in: Circle())
        }
    }

    // Display name for the big avatar's bottom label, read from the page
    // (short text next to the web avatar, else the page title). Separate
    // from the avatar probe; capture/sync logic is untouched.
    private func nameLoop() async {
        while !Task.isCancelled {
            if let wv = ChatWebRegistry.shared.webView(model.account),
               let r = try? await wv.callAsyncJavaScript(
                    Self.nameJS, arguments: [:], in: nil, contentWorld: .page),
               let name = r as? String {
                // No default and no cached old name: blank until the
                // current Muse's real name is read from the page.
                displayName = name
            }
            try? await Task.sleep(nanoseconds: 15_000_000_000)
        }
    }

    private static let nameJS = """
    const bad = ['Meta','Hark','Muse','Home','Chat','Settings','Profile','Account','User','Avatar','Loading','Unknown','New Chat','设置','通用'];
    const clean = (v) => {
      if (typeof v !== 'string') return '';
      const t = v.replace(/\\s+/g, ' ').trim();
      if (t.length < 1 || t.length > 24) return '';
      if (bad.includes(t) || t.includes('@')) return '';
      if (/^https?:/i.test(t) || /^\\d+$/.test(t)) return '';
      return t;
    };
    const sels = [
      '[data-hatch-avatar-host] video', '[data-hatch-avatar-host] img',
      '[data-hatch-avatar-media-static] video', '[data-hatch-avatar-media-static] img',
      '[class*="hatch-avatar"] video', '[class*="hatch-avatar"] img'
    ];
    for (const sel of sels) {
      for (const el of document.querySelectorAll(sel)) {
        const r = el.getBoundingClientRect();
        if (r.top > 180 || r.width === 0) continue;
        let node = el;
        for (let d = 0; node && d < 6; d++, node = node.parentElement) {
          if (d === 0) continue;
          const nr = node.getBoundingClientRect();
          if (nr.height > 220 || nr.width > 360) continue;
          for (const kid of node.querySelectorAll(':scope > *')) {
            if (kid.contains(el) || kid.tagName === 'BUTTON') continue;
            if (kid.querySelector('video,img,button')) continue;
            const v = clean(kid.textContent || '');
            if (v && !/[。！？.!?，,；;：:]/.test(v)) return v;
          }
        }
      }
    }
    if (document.title) {
      const parts = document.title.split(/[·|—–-]/).map(x => clean(x)).filter(Boolean);
      const cand = parts.find(x => !/^Muse$/i.test(x));
      if (cand) return cand;
    }
    return '';
    """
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
