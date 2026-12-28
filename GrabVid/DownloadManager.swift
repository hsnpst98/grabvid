import AVFoundation
import CryptoKit
import Foundation
import Photos
import UIKit

let appUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

struct DownloadItem: Identifiable {
    enum Kind: String { case file, hls, hlsDirect }
    var id = UUID()
    var name: String
    var kind: Kind = .file
    var progress = 0.0
    var done = false
    var failed = false
    var paused = false
    var resumeData: Data?
}

struct LibraryEntry: Identifiable {
    let id: String
    let name: String
    let playURL: URL
    let isHLS: Bool
    let fileURL: URL?   // nil for offline HLS packages
    let date: Date
}

struct LibraryContents {
    var folders: [URL]
    var entries: [LibraryEntry]
}

final class DownloadManager: NSObject, ObservableObject, URLSessionDownloadDelegate, AVAssetDownloadDelegate {
    @Published var active: [DownloadItem] = []
    @Published var revision = 0
    private var session: URLSession!
    private var hlsSession: AVAssetDownloadURLSession!
    private var running: [UUID: URLSessionTask] = [:]
    private var requests: [UUID: URLRequest] = [:]
    private var hlsTasks: [UUID: Task<Void, Never>] = [:]
    private var cache: [String: LibraryContents] = [:]
    private let exts = ["mp4", "m4v", "mov", "webm"]

    private var docs: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }
    private var home: URL { URL(fileURLWithPath: NSHomeDirectory()) }

    override init() {
        super.init()
        let cfg = URLSessionConfiguration.background(withIdentifier: "grabvid.files")
        cfg.sessionSendsLaunchEvents = true
        cfg.isDiscretionary = false
        session = URLSession(configuration: cfg, delegate: self, delegateQueue: .main)
        let hcfg = URLSessionConfiguration.background(withIdentifier: "grabvid.hls")
        hlsSession = AVAssetDownloadURLSession(configuration: hcfg, assetDownloadDelegate: self, delegateQueue: .main)
        restore()
    }

    // MARK: task bookkeeping

    private func tag(_ item: DownloadItem) -> String { "\(item.id.uuidString)|\(item.kind.rawValue)|\(item.name)" }

    private func meta(_ t: URLSessionTask) -> (id: UUID, kind: DownloadItem.Kind, name: String)? {
        guard let s = t.taskDescription else { return nil }
        let p = s.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard p.count == 3, let id = UUID(uuidString: p[0]), let k = DownloadItem.Kind(rawValue: p[1]) else { return nil }
        return (id, k, p[2])
    }

    private func restore() {
        session.getAllTasks { [weak self] tasks in
            DispatchQueue.main.async { tasks.forEach { self?.adopt($0) } }
        }
        hlsSession.getAllTasks { [weak self] tasks in
            DispatchQueue.main.async { tasks.forEach { self?.adopt($0) } }
        }
    }

    private func adopt(_ t: URLSessionTask) {
        guard let m = meta(t), !active.contains(where: { $0.id == m.id }) else { return }
        var item = DownloadItem(id: m.id, name: m.name, kind: m.kind)
        if t.countOfBytesExpectedToReceive > 0 {
            item.progress = Double(t.countOfBytesReceived) / Double(t.countOfBytesExpectedToReceive)
        }
        active.append(item)
        running[m.id] = t
    }

    // MARK: starting, pausing, cancelling

    func start(url: URL, headers: [String: String], name: String? = nil) {
        var req = URLRequest(url: url)
        req.allowsCellularAccess = !UserDefaults.standard.bool(forKey: "wifiOnly")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if req.value(forHTTPHeaderField: "User-Agent") == nil {
            req.setValue(appUserAgent, forHTTPHeaderField: "User-Agent")
        }
        let item = DownloadItem(name: name ?? displayName(url))
        let task = session.downloadTask(with: req)
        task.taskDescription = tag(item)
        requests[item.id] = req
        running[item.id] = task
        active.insert(item, at: 0)
        task.resume()
    }

    func togglePause(_ id: UUID) {
        guard let i = active.firstIndex(where: { $0.id == id }) else { return }
        let item = active[i]
        if item.paused {
            active[i].paused = false
            switch item.kind {
            case .hls:
                running[id]?.resume()
            case .file:
                let task: URLSessionDownloadTask
                if let d = item.resumeData {
                    task = session.downloadTask(withResumeData: d)
                } else if let r = requests[id] {
                    task = session.downloadTask(with: r)
                } else {
                    active[i].failed = true
                    return
                }
                task.taskDescription = tag(item)
                running[id] = task
                active[i].resumeData = nil
                task.resume()
            case .hlsDirect:
                break
            }
        } else {
            switch item.kind {
            case .file:
                active[i].paused = true
                (running[id] as? URLSessionDownloadTask)?.cancel(byProducingResumeData: { [weak self] data in
                    DispatchQueue.main.async {
                        guard let self = self, let j = self.active.firstIndex(where: { $0.id == id }) else { return }
                        self.active[j].resumeData = data
                    }
                })
            case .hls:
                active[i].paused = true
                running[id]?.suspend()
            case .hlsDirect:
                break
            }
        }
    }

    func cancel(_ id: UUID) {
        hlsTasks[id]?.cancel()
        hlsTasks[id] = nil
        running[id]?.cancel()
        running[id] = nil
        requests[id] = nil
        active.removeAll { $0.id == id }
    }

    // MARK: HLS

    /// fMP4 streams are joined into one .mp4 file; everything else is saved as an offline package.
    func startHLS(url: URL, headers: [String: String], title: String?) {
        let item = DownloadItem(name: title ?? (url.host ?? "Stream"), kind: .hls)
        let id = item.id
        active.insert(item, at: 0)
        Task {
            let plan = try? await HLSFetcher.plan(url: url, headers: headers)
            await MainActor.run {
                guard self.active.contains(where: { $0.id == id }) else { return }
                if let p = plan, p.fmp4, !p.encrypted {
                    self.runDirect(id, p, headers)
                } else {
                    self.runPackage(id, url, headers)
                }
            }
        }
    }

    private func runPackage(_ id: UUID, _ url: URL, _ headers: [String: String]) {
        guard let i = active.firstIndex(where: { $0.id == id }) else { return }
        var opts: [String: Any] = [:]
        if !headers.isEmpty { opts["AVURLAssetHTTPHeaderFieldsKey"] = headers }
        let asset = AVURLAsset(url: url, options: opts)
        guard let task = hlsSession.makeAssetDownloadTask(asset: asset, assetTitle: active[i].name,
                                                          assetArtworkData: nil, options: nil) else {
            active[i].failed = true
            return
        }
        task.taskDescription = tag(active[i])
        running[id] = task
        task.resume()
    }

    private func runDirect(_ id: UUID, _ plan: HLSPlan, _ headers: [String: String]) {
        guard let i = active.firstIndex(where: { $0.id == id }) else { return }
        active[i].kind = .hlsDirect
        let name = active[i].name
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        hlsTasks[id] = Task {
            do {
                try await HLSFetcher.download(plan: plan, headers: headers, to: tmp) { p in
                    DispatchQueue.main.async { self.setProgress(id, p) }
                }
                try Task.checkCancellation()
                await MainActor.run { self.finishDirect(id, name: name, tmp: tmp) }
            } catch {
                try? FileManager.default.removeItem(at: tmp)
                await MainActor.run { self.failItem(id) }
            }
        }
    }

    private func setProgress(_ id: UUID, _ p: Double) {
        if let i = active.firstIndex(where: { $0.id == id }) { active[i].progress = p }
    }

    private func failItem(_ id: UUID) {
        if let i = active.firstIndex(where: { $0.id == id }) { active[i].failed = true }
        hlsTasks[id] = nil
    }

    private func finishDirect(_ id: UUID, name: String, tmp: URL) {
        let dest = uniqueURL(name + ".mp4")
        do {
            try FileManager.default.moveItem(at: tmp, to: dest)
            active.removeAll { $0.id == id }
            refreshLibrary()
        } catch {
            failItem(id)
        }
        hlsTasks[id] = nil
    }

    // MARK: library

    private func hlsStore() -> [[String: String]] {
        (UserDefaults.standard.array(forKey: "hlsLibrary") as? [[String: String]]) ?? []
    }

    func refreshLibrary() {
        cache.removeAll()
        revision += 1
    }

    func contents(of dir: URL?) -> LibraryContents {
        let key = dir?.path ?? "/"
        if let c = cache[key] { return c }
        let keys: [URLResourceKey] = [.creationDateKey, .isDirectoryKey]
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: dir ?? docs, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
        var folders: [URL] = []
        var entries: [LibraryEntry] = []
        for u in urls {
            let v = try? u.resourceValues(forKeys: Set(keys))
            if v?.isDirectory == true { folders.append(u); continue }
            guard exts.contains(u.pathExtension.lowercased()) else { continue }
            entries.append(LibraryEntry(id: u.path, name: u.lastPathComponent, playURL: u, isHLS: false,
                                        fileURL: u, date: v?.creationDate ?? .distantPast))
        }
        if dir == nil {
            for d in hlsStore() {
                let path = d["path"] ?? ""
                let url = home.appendingPathComponent(path)
                guard FileManager.default.fileExists(atPath: url.path) else { continue }
                entries.append(LibraryEntry(id: path, name: d["name"] ?? "Stream", playURL: url, isHLS: true,
                                            fileURL: nil,
                                            date: Date(timeIntervalSince1970: Double(d["date"] ?? "") ?? 0)))
            }
        }
        folders.sort { $0.lastPathComponent.lowercased() < $1.lastPathComponent.lowercased() }
        entries.sort { $0.date > $1.date }
        let c = LibraryContents(folders: folders, entries: entries)
        cache[key] = c
        return c
    }

    func allFolders() -> [URL] { contents(of: nil).folders }

    func createFolder(_ name: String) {
        guard let n = cleanName(name) else { return }
        try? FileManager.default.createDirectory(at: docs.appendingPathComponent(n), withIntermediateDirectories: false)
        refreshLibrary()
    }

    func deleteFolder(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        refreshLibrary()
    }

    func delete(_ e: LibraryEntry) {
        if let f = e.fileURL {
            try? FileManager.default.removeItem(at: f)
        } else {
            try? FileManager.default.removeItem(at: e.playURL)
            let rest = hlsStore().filter { ($0["path"] ?? "") != e.id }
            UserDefaults.standard.set(rest, forKey: "hlsLibrary")
        }
        refreshLibrary()
    }

    func rename(_ e: LibraryEntry, to newName: String) {
        guard var n = cleanName(newName) else { return }
        if let f = e.fileURL {
            let ext = f.pathExtension
            if !n.lowercased().hasSuffix("." + ext.lowercased()) { n += "." + ext }
            let dest = f.deletingLastPathComponent().appendingPathComponent(n)
            if !FileManager.default.fileExists(atPath: dest.path) { try? FileManager.default.moveItem(at: f, to: dest) }
        } else {
            var store = hlsStore()
            if let i = store.firstIndex(where: { ($0["path"] ?? "") == e.id }) {
                store[i]["name"] = n
                UserDefaults.standard.set(store, forKey: "hlsLibrary")
            }
        }
        refreshLibrary()
    }

    func move(_ e: LibraryEntry, to dir: URL?) {
        guard let f = e.fileURL else { return }
        let target = dir ?? docs
        var dest = target.appendingPathComponent(f.lastPathComponent)
        if dest == f { return }
        var i = 1
        let base = f.deletingPathExtension().lastPathComponent
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = target.appendingPathComponent("\(base) (\(i)).\(f.pathExtension)")
            i += 1
        }
        try? FileManager.default.moveItem(at: f, to: dest)
        refreshLibrary()
    }

    // MARK: helpers

    private func displayName(_ url: URL) -> String {
        var n = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
        if n.isEmpty || n == "/" { n = "video-\(Int(Date().timeIntervalSince1970))" }
        if !exts.contains((n as NSString).pathExtension.lowercased()) { n += ".mp4" }
        return n
    }

    private func uniqueURL(_ name: String) -> URL {
        var dest = docs.appendingPathComponent(name)
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var i = 1
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = docs.appendingPathComponent("\(base) (\(i)).\(ext)")
            i += 1
        }
        return dest
    }

    private func saveToPhotos(_ url: URL) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else { return }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }, completionHandler: { _, _ in })
        }
    }

    // MARK: delegates (callbacks arrive on the main queue)

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            AppDelegate.bgCompletion?()
            AppDelegate.bgCompletion = nil
        }
    }

    func urlSession(_ s: URLSession, downloadTask t: URLSessionDownloadTask, didWriteData _: Int64,
                    totalBytesWritten w: Int64, totalBytesExpectedToWrite e: Int64) {
        guard e > 0, let m = meta(t) else { return }
        setProgress(m.id, Double(w) / Double(e))
    }

    func urlSession(_ s: URLSession, downloadTask t: URLSessionDownloadTask, didFinishDownloadingTo loc: URL) {
        guard let m = meta(t) else { return }
        if let http = t.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            failItem(m.id)
            return
        }
        let dest = uniqueURL(m.name)
        do {
            try FileManager.default.moveItem(at: loc, to: dest)
            if let i = active.firstIndex(where: { $0.id == m.id }) {
                active[i].done = true
                active[i].progress = 1
            }
            refreshLibrary()
            if UserDefaults.standard.bool(forKey: "saveToPhotos") { saveToPhotos(dest) }
        } catch {
            failItem(m.id)
        }
    }

    func urlSession(_ s: URLSession, assetDownloadTask t: AVAssetDownloadTask,
                    didLoad timeRange: CMTimeRange, totalTimeRangesLoaded loaded: [NSValue],
                    timeRangeExpectedToLoad expected: CMTimeRange) {
        guard let m = meta(t) else { return }
        let done = loaded.reduce(0.0) { $0 + $1.timeRangeValue.duration.seconds }
        let total = expected.duration.seconds
        if total > 0 { setProgress(m.id, min(done / total, 1)) }
    }

    func urlSession(_ s: URLSession, assetDownloadTask t: AVAssetDownloadTask, didFinishDownloadingTo location: URL) {
        guard let m = meta(t) else { return }
        var rel = location.relativePath
        let homePath = NSHomeDirectory()
        if rel.hasPrefix(homePath) { rel = String(rel.dropFirst(homePath.count)) }
        var store = hlsStore()
        store.append(["name": m.name, "path": rel, "date": String(Date().timeIntervalSince1970)])
        UserDefaults.standard.set(store, forKey: "hlsLibrary")
        if let i = active.firstIndex(where: { $0.id == m.id }) {
            active[i].done = true
            active[i].progress = 1
        }
        refreshLibrary()
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let m = meta(task), let i = active.firstIndex(where: { $0.id == m.id }) else { return }
        if active[i].paused { return }
        if active[i].done {
            active.remove(at: i)
            running[m.id] = nil
            requests[m.id] = nil
            return
        }
        if error != nil { active[i].failed = true }
        running[m.id] = nil
    }
}

// MARK: - Thumbnails for the library

enum Thumbs {
    private static var dir: URL {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("thumbs")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    static func load(for url: URL) async -> UIImage? {
        let key = SHA256.hash(data: Data(url.path.utf8)).map { String(format: "%02x", $0) }.joined()
        let file = dir.appendingPathComponent(key + ".jpg")
        if let d = try? Data(contentsOf: file), let img = UIImage(data: d) { return img }
        let asset = AVURLAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 240, height: 240)
        let dur = (try? await asset.load(.duration))?.seconds ?? 0
        let t = CMTime(seconds: dur.isFinite && dur > 20 ? dur * 0.1 : 1, preferredTimescale: 600)
        guard let cg = try? await gen.image(at: t).image else { return nil }
        let img = UIImage(cgImage: cg)
        try? img.jpegData(compressionQuality: 0.7)?.write(to: file)
        return img
    }
}
