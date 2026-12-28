import SwiftUI

struct DownloadsView: View {
    var body: some View {
        NavigationStack { LibraryList(dir: nil) }
    }
}

struct LibraryList: View {
    let dir: URL?
    @EnvironmentObject var dm: DownloadManager
    @EnvironmentObject var player: PlayerCoordinator
    @State private var showOpenURL = false
    @State private var showNewFolder = false
    @State private var folderName = ""
    @State private var renaming: LibraryEntry?
    @State private var renameText = ""
    @State private var moving: LibraryEntry?

    private var inProgress: [DownloadItem] { dm.active.filter { !$0.done } }

    var body: some View {
        let c = dm.contents(of: dir)
        List {
            if dir == nil && !inProgress.isEmpty {
                Section("In progress") {
                    ForEach(inProgress) { item in ActiveRow(item: item) }
                }
            }
            if !c.folders.isEmpty {
                Section("Folders") {
                    ForEach(c.folders, id: \.self) { f in
                        NavigationLink(destination: LibraryList(dir: f)) {
                            Label(f.lastPathComponent, systemImage: "folder")
                        }
                    }
                    .onDelete { idx in idx.map { c.folders[$0] }.forEach { dm.deleteFolder($0) } }
                }
            }
            Section("Videos") {
                if c.entries.isEmpty {
                    Text("No videos here yet. Open a site, tap a video, and download it.")
                        .foregroundStyle(.secondary)
                }
                ForEach(c.entries) { e in
                    LibraryRow(entry: e, playlist: c.entries)
                        .contextMenu {
                            Button { renameText = e.name; renaming = e } label: { Label("Rename", systemImage: "pencil") }
                            if !e.isHLS {
                                Button { moving = e } label: { Label("Move to folder", systemImage: "folder") }
                            }
                            Button(role: .destructive) { dm.delete(e) } label: { Label("Delete", systemImage: "trash") }
                        }
                }
                .onDelete { idx in idx.map { c.entries[$0] }.forEach { dm.delete($0) } }
            }
        }
        .navigationTitle(dir?.lastPathComponent ?? "Library")
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if dir == nil {
                    Button { folderName = ""; showNewFolder = true } label: { Image(systemName: "folder.badge.plus") }
                }
                Button { showOpenURL = true } label: { Image(systemName: "link.badge.plus") }
            }
        }
        .sheet(isPresented: $showOpenURL) { OpenURLSheet() }
        .sheet(item: $moving) { e in MoveSheet(entry: e).environmentObject(dm) }
        .alert("New folder", isPresented: $showNewFolder) {
            TextField("Name", text: $folderName)
            Button("Create") { dm.createFolder(folderName) }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $renameText)
            Button("Save") {
                if let e = renaming { dm.rename(e, to: renameText) }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
    }
}

struct ThumbView: View {
    let url: URL
    @State private var img: UIImage?

    var body: some View {
        ZStack {
            Color(white: 0.15)
            if let img = img {
                Image(uiImage: img).resizable().scaledToFill()
            } else {
                Image(systemName: "play.fill").foregroundStyle(.secondary)
            }
        }
        .frame(width: 64, height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .task { img = await Thumbs.load(for: url) }
    }
}

struct ActiveRow: View {
    @EnvironmentObject var dm: DownloadManager
    let item: DownloadItem

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(item.name).font(.headline).lineLimit(1)
                Spacer()
                if item.kind != .hlsDirect && !item.failed {
                    Button { dm.togglePause(item.id) } label: {
                        Image(systemName: item.paused ? "play.circle.fill" : "pause.circle.fill")
                    }.buttonStyle(.borderless)
                }
                Button { dm.cancel(item.id) } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless)
            }
            if item.failed {
                Text("Download failed").font(.caption).foregroundStyle(.red)
            } else {
                ProgressView(value: item.progress)
                Text(item.paused ? "Paused" : "\(Int(item.progress * 100))%\(item.kind == .file ? "" : " · stream")")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct LibraryRow: View {
    @EnvironmentObject var player: PlayerCoordinator
    let entry: LibraryEntry
    let playlist: [LibraryEntry]

    private var subtitle: String {
        guard let f = entry.fileURL else { return "Offline stream" }
        let n = (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file)
    }

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 12) {
                ThumbView(url: entry.playURL)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.name).lineLimit(2)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .contentShape(Rectangle())
            .onTapGesture {
                let q = playlist.map { QueueEntry(url: $0.playURL, title: $0.name) }
                let idx = playlist.firstIndex { $0.id == entry.id } ?? 0
                player.open(url: entry.playURL, title: entry.name, queue: q, index: idx)
            }

            if let f = entry.fileURL {
                ShareLink(item: f) { Image(systemName: "square.and.arrow.up") }
                    .buttonStyle(.borderless)
            }
        }
    }
}

struct MoveSheet: View {
    let entry: LibraryEntry
    @EnvironmentObject var dm: DownloadManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Button { dm.move(entry, to: nil); dismiss() } label: { Label("Library", systemImage: "tray") }
                ForEach(dm.allFolders(), id: \.self) { f in
                    Button { dm.move(entry, to: f); dismiss() } label: {
                        Label(f.lastPathComponent, systemImage: "folder")
                    }
                }
            }
            .navigationTitle("Move to")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .presentationDetents([.medium])
    }
}

/// Play any direct video link (.mp4, .m3u8, ...) without downloading it.
struct OpenURLSheet: View {
    @EnvironmentObject var player: PlayerCoordinator
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var invalid = false
    @AppStorage("recentStreams") private var recentRaw = ""

    private var recents: [String] { recentRaw.split(separator: "\n").map(String.init) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://example.com/video.mp4", text: $text)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.go)
                        .onSubmit { play(text) }
                    Button("Paste from clipboard") {
                        if let s = UIPasteboard.general.string { text = s }
                    }
                    Button("Play") { play(text) }
                        .buttonStyle(.borderedProminent)
                        .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
                } footer: {
                    Text(invalid ? "Enter a valid http or https link." :
                            "Works with direct video links such as .mp4, .mov and .m3u8. Page links (like a watch page) won't play.")
                }
                if !recents.isEmpty {
                    Section("Recent") {
                        ForEach(recents, id: \.self) { r in
                            Button { play(r) } label: { Text(r).lineLimit(1) }
                        }
                        Button("Clear history", role: .destructive) { recentRaw = "" }
                    }
                }
            }
            .navigationTitle("Play from URL")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func play(_ raw: String) {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: s), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host != nil else {
            invalid = true
            return
        }
        var list = recents.filter { $0 != s }
        list.insert(s, at: 0)
        recentRaw = list.prefix(10).joined(separator: "\n")
        dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            player.open(url: url, headers: ["User-Agent": appUserAgent])
        }
    }
}
