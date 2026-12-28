import SwiftUI
import WebKit

struct WebContainer: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ ui: WKWebView, context: Context) {}
}

struct BrowserView: View {
    @StateObject private var store = BrowserStore()
    @State private var showTabs = false
    @State private var showBookmarks = false

    var body: some View {
        TabScreen(store: store, tab: store.current, showTabs: $showTabs, showBookmarks: $showBookmarks)
            .id(store.selected)
            .sheet(isPresented: $showTabs) { TabsSheet(store: store, isPresented: $showTabs) }
            .sheet(isPresented: $showBookmarks) { BookmarksSheet(store: store, isPresented: $showBookmarks) }
    }
}

struct TabScreen: View {
    @ObservedObject var store: BrowserStore
    @ObservedObject var tab: BrowserTab
    @Binding var showTabs: Bool
    @Binding var showBookmarks: Bool
    @EnvironmentObject var dm: DownloadManager
    @EnvironmentObject var player: PlayerCoordinator
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                TextField("Search or enter address", text: $tab.address)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.webSearch)
                    .submitLabel(.go)
                    .focused($focused)
                    .onSubmit { tab.load(tab.address); focused = false }
                    .padding(.horizontal, 16).frame(height: 44)
                    .background(Color(white: 0.12)).clipShape(Capsule())
                Button { store.toggleBookmark(title: tab.title, url: tab.address) } label: {
                    Image(systemName: store.isBookmarked(tab.address) ? "star.fill" : "star")
                        .frame(width: 40, height: 44)
                }
                Button { tab.webView.reload() } label: {
                    Image(systemName: "arrow.clockwise").frame(width: 40, height: 44)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)

            ZStack {
                WebContainer(webView: tab.webView)
                if !tab.started { StartView(store: store, tab: tab) }
            }

            HStack {
                Button { tab.webView.goBack() } label: {
                    Image(systemName: "chevron.left").frame(width: 52, height: 44)
                }.disabled(!tab.canGoBack)
                Button { tab.webView.goForward() } label: {
                    Image(systemName: "chevron.right").frame(width: 52, height: 44)
                }.disabled(!tab.canGoForward)
                Spacer()
                Button { showBookmarks = true } label: {
                    Image(systemName: "book").frame(width: 52, height: 44)
                }
                Button { showTabs = true } label: {
                    Image(systemName: "square.on.square").frame(width: 52, height: 44)
                        .overlay(Text("\(store.tabs.count)").font(.system(size: 9, weight: .bold)).offset(x: -1, y: 1))
                }
            }
            .padding(.horizontal, 16)
            .background(Color(white: 0.07))
        }
        .sheet(isPresented: $tab.showSheet) {
            CandidateSheet(tab: tab).environmentObject(dm).environmentObject(player)
                .presentationDetents([.medium, .large])
        }
        .alert("Can't download this video", isPresented: $tab.showUnsupported) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("This site delivers the video in pieces (blob or protected stream), which this version can't capture.")
        }
    }
}

struct StartView: View {
    @ObservedObject var store: BrowserStore
    @ObservedObject var tab: BrowserTab
    private let fallback = ["wikipedia.org", "archive.org", "vimeo.com"]
    private let cols = Array(repeating: GridItem(.flexible(), spacing: 12), count: 4)

    var body: some View {
        VStack(spacing: 24) {
            Text("GrabVid").font(.system(size: 34, weight: .bold))
            Text("Open any site, tap a video, and download it.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
            LazyVGrid(columns: cols, spacing: 16) {
                if store.bookmarks.isEmpty {
                    ForEach(fallback, id: \.self) { s in tile(s, s) }
                } else {
                    ForEach(store.bookmarks.prefix(8)) { b in tile(b.title, b.url) }
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.04, green: 0.05, blue: 0.07))
    }

    private func tile(_ label: String, _ target: String) -> some View {
        Button { tab.load(target) } label: {
            VStack(spacing: 8) {
                Image(systemName: "globe").font(.title2)
                    .frame(width: 56, height: 56)
                    .background(Color(white: 0.12)).clipShape(Circle())
                Text(label).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }
}

struct CandidateSheet: View {
    @ObservedObject var tab: BrowserTab
    @EnvironmentObject var dm: DownloadManager
    @EnvironmentObject var player: PlayerCoordinator

    var body: some View {
        NavigationStack {
            List(tab.candidates) { c in
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(c.label).font(.headline)
                        Text(c.url.host ?? "").font(.caption).foregroundStyle(.secondary)
                        Text(c.url.lastPathComponent).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                    HStack(spacing: 10) {
                        Button("Play") {
                            tab.showSheet = false
                            tab.play(c, in: player)
                        }.buttonStyle(.bordered)
                        Button("Download") {
                            tab.download(c, to: dm)
                            tab.showSheet = false
                        }.buttonStyle(.borderedProminent)
                    }
                }
                .padding(.vertical, 4)
            }
            .navigationTitle("Video detected")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

struct TabsSheet: View {
    @ObservedObject var store: BrowserStore
    @Binding var isPresented: Bool

    var body: some View {
        NavigationStack {
            List {
                ForEach(store.tabs) { t in
                    Button {
                        store.selected = t.id
                        isPresented = false
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(t.title.isEmpty ? "New tab" : t.title).lineLimit(1)
                                Text(t.webView.url?.host ?? "").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if t.id == store.selected { Image(systemName: "checkmark") }
                        }
                    }
                }
                .onDelete { idx in idx.map { store.tabs[$0].id }.forEach { store.close($0) } }
            }
            .navigationTitle("Tabs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { store.newTab(); isPresented = false } label: { Image(systemName: "plus") }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

struct BookmarksSheet: View {
    @ObservedObject var store: BrowserStore
    @Binding var isPresented: Bool
    @State private var mode = 0

    var body: some View {
        NavigationStack {
            VStack {
                Picker("", selection: $mode) {
                    Text("Bookmarks").tag(0)
                    Text("History").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                List {
                    if mode == 0 {
                        if store.bookmarks.isEmpty {
                            Text("Tap the star in the address bar to save a page.").foregroundStyle(.secondary)
                        }
                        ForEach(store.bookmarks) { b in row(b.title, b.url) }
                            .onDelete { store.removeBookmarks(at: $0) }
                    } else {
                        ForEach(store.history) { h in row(h.title, h.url) }
                        if !store.history.isEmpty {
                            Button("Clear history", role: .destructive) { store.clearHistory() }
                        }
                    }
                }
            }
            .navigationTitle(mode == 0 ? "Bookmarks" : "History")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
    }

    private func row(_ title: String, _ url: String) -> some View {
        Button {
            store.current.load(url)
            isPresented = false
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).lineLimit(1)
                Text(url).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }
}
