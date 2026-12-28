import SwiftUI
import WebKit

extension Notification.Name {
    static let adBlockReady = Notification.Name("grabvid.adBlockReady")
}

struct Bookmark: Codable, Identifiable, Hashable {
    var id = UUID()
    var title: String
    var url: String
}

struct HistoryEntry: Codable, Identifiable {
    var id = UUID()
    var title: String
    var url: String
    var date: Date
}

// MARK: - Ad blocker (WebKit content rules + popup blocking in the tab delegate)

final class AdBlocker {
    static let shared = AdBlocker()
    private(set) var ruleList: WKContentRuleList?
    var enabled: Bool { UserDefaults.standard.bool(forKey: "adBlock") }

    private let domains = [
        "doubleclick.net", "googlesyndication.com", "googleadservices.com", "adservice.google.com",
        "adnxs.com", "adsrvr.org", "taboola.com", "outbrain.com", "popads.net", "popcash.net",
        "exoclick.com", "exosrv.com", "juicyads.com", "trafficjunky.com", "adsterra.com",
        "propellerads.com", "onclickads.net", "hilltopads.net", "clickadu.com", "mgid.com",
        "revcontent.com", "criteo.com", "pubmatic.com", "rubiconproject.com", "openx.net",
        "adform.net", "scorecardresearch.com", "adcash.com", "ad-maven.com", "bidvertiser.com",
        "yllix.com", "popunder.net", "tsyndicate.com", "realsrv.com", "magsrv.com"
    ]

    func prepare() {
        guard ruleList == nil else { return }
        let rules: [[String: Any]] = domains.map { d in
            ["trigger": ["url-filter": d.replacingOccurrences(of: ".", with: "\\."),
                         "load-type": ["third-party"]],
             "action": ["type": "block"]]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: rules),
              let json = String(data: data, encoding: .utf8) else { return }
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "grabvid-ads", encodedContentRuleList: json) { list, _ in
            DispatchQueue.main.async {
                self.ruleList = list
                NotificationCenter.default.post(name: .adBlockReady, object: nil)
            }
        }
    }
}

// MARK: - Script handler proxy (avoids a retain cycle with the web view)

final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ t: WKScriptMessageHandler) { target = t }
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        target?.userContentController(c, didReceive: m)
    }
}

// MARK: - One browser tab

final class BrowserTab: NSObject, ObservableObject, Identifiable,
                        WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    let id = UUID()
    let webView: WKWebView
    weak var store: BrowserStore?
    @Published var address = ""
    @Published var title = ""
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var started = false
    @Published var candidates: [VideoCandidate] = []
    @Published var showSheet = false
    @Published var showUnsupported = false

    override init() {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        let ucc = WKUserContentController()
        ucc.addUserScript(WKUserScript(source: detectorJS, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        if AdBlocker.shared.enabled, let l = AdBlocker.shared.ruleList { ucc.add(l) }
        config.userContentController = ucc
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        ucc.add(WeakScriptHandler(self), name: "grabvid")
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        NotificationCenter.default.addObserver(self, selector: #selector(adReady),
                                               name: .adBlockReady, object: nil)
    }

    @objc private func adReady() {
        if AdBlocker.shared.enabled, let l = AdBlocker.shared.ruleList {
            webView.configuration.userContentController.add(l)
        }
    }

    func load(_ text: String) {
        var t = text.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return }
        var url: URL?
        if t.contains(" ") || !t.contains(".") {
            let q = t.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? t
            url = URL(string: "https://www.google.com/search?q=" + q)
        } else {
            if !t.hasPrefix("http") { t = "https://" + t }
            url = URL(string: t)
        }
        if let url = url {
            started = true
            webView.load(URLRequest(url: url))
        }
    }

    private func sync() {
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        if let u = webView.url?.absoluteString { address = u }
    }

    func webView(_ w: WKWebView, didCommit n: WKNavigation!) { sync() }

    func webView(_ w: WKWebView, didFinish n: WKNavigation!) {
        sync()
        title = w.title ?? ""
        if let u = w.url { store?.recordHistory(title: title, url: u.absoluteString) }
    }

    // Links that ask for a new window open in a new tab; script popups are ignored.
    func webView(_ w: WKWebView, createWebViewWith c: WKWebViewConfiguration,
                 for a: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if a.targetFrame == nil, a.navigationType == .linkActivated, let u = a.request.url {
            store?.newTab(url: u)
        }
        return nil
    }

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let d = message.body as? [String: Any] else { return }
        let urls = (d["urls"] as? [String] ?? []).compactMap { URL(string: $0) }
        DispatchQueue.main.async {
            if urls.isEmpty {
                self.showUnsupported = true
            } else {
                self.candidates = urls.map { VideoCandidate(url: $0) }
                self.showSheet = true
            }
        }
    }

    func requestHeaders(for url: URL, completion: @escaping ([String: String]) -> Void) {
        let referer = webView.url
        let host = url.host ?? ""
        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
            let mine = cookies.filter { ck in
                let d = ck.domain.trimmingCharacters(in: CharacterSet(charactersIn: "."))
                return host.hasSuffix(d)
            }
            var h: [String: String] = ["User-Agent": appUserAgent]
            if let r = referer { h["Referer"] = r.absoluteString }
            if let c = HTTPCookie.requestHeaderFields(with: mine)["Cookie"] { h["Cookie"] = c }
            DispatchQueue.main.async { completion(h) }
        }
    }

    func download(_ c: VideoCandidate, to dm: DownloadManager) {
        let pageTitle = cleanName(webView.title)
        requestHeaders(for: c.url) { h in
            if c.isHLS {
                dm.startHLS(url: c.url, headers: h, title: pageTitle)
            } else {
                var name: String?
                if let t = pageTitle {
                    let ext = c.url.pathExtension.lowercased()
                    name = t + "." + (["mp4", "m4v", "mov", "webm"].contains(ext) ? ext : "mp4")
                }
                dm.start(url: c.url, headers: h, name: name)
            }
        }
    }

    func play(_ c: VideoCandidate, in coordinator: PlayerCoordinator) {
        let t = webView.title
        requestHeaders(for: c.url) { h in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                coordinator.open(url: c.url, title: t, headers: h)
            }
        }
    }
}

func cleanName(_ s: String?) -> String? {
    guard var t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
    t = t.components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|")).joined(separator: "-")
    return String(t.prefix(80))
}

// MARK: - Tabs, bookmarks, history

final class BrowserStore: ObservableObject {
    @Published var tabs: [BrowserTab] = []
    @Published var selected = UUID()
    @Published var bookmarks: [Bookmark] = []
    @Published var history: [HistoryEntry] = []

    init() {
        if let d = UserDefaults.standard.data(forKey: "bookmarks"),
           let b = try? JSONDecoder().decode([Bookmark].self, from: d) { bookmarks = b }
        if let d = UserDefaults.standard.data(forKey: "history"),
           let h = try? JSONDecoder().decode([HistoryEntry].self, from: d) { history = h }
        newTab()
    }

    var current: BrowserTab { tabs.first { $0.id == selected } ?? tabs[0] }

    func newTab(url: URL? = nil) {
        let t = BrowserTab()
        t.store = self
        tabs.append(t)
        selected = t.id
        if let u = url { t.load(u.absoluteString) }
    }

    func close(_ id: UUID) {
        guard let i = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs.remove(at: i)
        if tabs.isEmpty {
            newTab()
        } else if selected == id {
            selected = tabs[min(i, tabs.count - 1)].id
        }
    }

    func isBookmarked(_ url: String) -> Bool { bookmarks.contains { $0.url == url } }

    func toggleBookmark(title: String, url: String) {
        guard !url.isEmpty else { return }
        if let i = bookmarks.firstIndex(where: { $0.url == url }) {
            bookmarks.remove(at: i)
        } else {
            bookmarks.insert(Bookmark(title: title.isEmpty ? url : title, url: url), at: 0)
        }
        if let d = try? JSONEncoder().encode(bookmarks) { UserDefaults.standard.set(d, forKey: "bookmarks") }
    }

    func removeBookmarks(at offsets: IndexSet) {
        bookmarks.remove(atOffsets: offsets)
        if let d = try? JSONEncoder().encode(bookmarks) { UserDefaults.standard.set(d, forKey: "bookmarks") }
    }

    func recordHistory(title: String, url: String) {
        if history.first?.url == url { return }
        history.insert(HistoryEntry(title: title.isEmpty ? url : title, url: url, date: Date()), at: 0)
        if history.count > 200 { history.removeLast(history.count - 200) }
        saveHistory()
    }

    func clearHistory() {
        history = []
        saveHistory()
    }

    private func saveHistory() {
        if let d = try? JSONEncoder().encode(history) { UserDefaults.standard.set(d, forKey: "history") }
    }
}
