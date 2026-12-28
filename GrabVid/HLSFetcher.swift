import Foundation

struct HLSPlan {
    var segments: [URL]
    var initSegment: URL?
    var fmp4: Bool        // true when the stream can be saved directly as one MP4 file
    var encrypted: Bool
}

enum HLSError: Error { case bad }

/// Reads an HLS playlist and, for simple fragmented-MP4 streams, downloads and joins the pieces
/// into a single .mp4 file. Other streams (MPEG-TS, encrypted, separate audio) use the system downloader.
enum HLSFetcher {
    static func request(_ url: URL, _ headers: [String: String]) -> URLRequest {
        var r = URLRequest(url: url)
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        return r
    }

    static func fetchData(_ url: URL, _ headers: [String: String]) async throws -> Data {
        let (d, resp) = try await URLSession.shared.data(for: request(url, headers))
        if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) { throw HLSError.bad }
        return d
    }

    static func attribute(_ line: String, _ key: String) -> String? {
        guard let r = line.range(of: key + "=") else { return nil }
        var rest = line[r.upperBound...]
        if rest.hasPrefix("\"") {
            rest = rest.dropFirst()
            return String(rest.prefix(while: { $0 != "\"" }))
        }
        return String(rest.prefix(while: { $0 != "," }))
    }

    static func plan(url: URL, headers: [String: String]) async throws -> HLSPlan {
        var text = String(decoding: try await fetchData(url, headers), as: UTF8.self)
        var base = url
        var forcePackage = false
        if text.contains("#EXT-X-STREAM-INF") {
            if text.contains("TYPE=AUDIO") && text.contains("URI=") { forcePackage = true }
            let lines = text.components(separatedBy: .newlines)
            var best: (Int, String)?
            var i = 0
            while i < lines.count {
                let l = lines[i].trimmingCharacters(in: .whitespaces)
                if l.hasPrefix("#EXT-X-STREAM-INF") {
                    let bw = Int(attribute(l, "BANDWIDTH") ?? "") ?? 0
                    var j = i + 1
                    while j < lines.count, lines[j].trimmingCharacters(in: .whitespaces).isEmpty
                            || lines[j].hasPrefix("#") { j += 1 }
                    if j < lines.count, best == nil || bw > best!.0 {
                        best = (bw, lines[j].trimmingCharacters(in: .whitespaces))
                    }
                    i = j
                }
                i += 1
            }
            guard let b = best, let u = URL(string: b.1, relativeTo: url)?.absoluteURL else { throw HLSError.bad }
            base = u
            text = String(decoding: try await fetchData(u, headers), as: UTF8.self)
        }
        var segs: [URL] = []
        var initSeg: URL?
        var encrypted = false
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("#EXT-X-MAP") {
                if let u = attribute(line, "URI") { initSeg = URL(string: u, relativeTo: base)?.absoluteURL }
            } else if line.hasPrefix("#EXT-X-KEY") {
                if let m = attribute(line, "METHOD"), m != "NONE" { encrypted = true }
            } else if !line.hasPrefix("#"), let u = URL(string: line, relativeTo: base)?.absoluteURL {
                segs.append(u)
            }
        }
        guard !segs.isEmpty else { throw HLSError.bad }
        let vod = text.contains("#EXT-X-ENDLIST")
        let ranges = text.contains("#EXT-X-BYTERANGE")
        return HLSPlan(segments: segs, initSegment: initSeg,
                       fmp4: initSeg != nil && vod && !ranges && !forcePackage, encrypted: encrypted)
    }

    static func download(plan: HLSPlan, headers: [String: String], to file: URL,
                         progress: @escaping (Double) -> Void) async throws {
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let fh = try FileHandle(forWritingTo: file)
        defer { try? fh.close() }
        var parts: [URL] = []
        if let i = plan.initSegment { parts.append(i) }
        parts += plan.segments
        for (n, u) in parts.enumerated() {
            try Task.checkCancellation()
            let data = try await fetchData(u, headers)
            try fh.write(contentsOf: data)
            progress(Double(n + 1) / Double(parts.count))
        }
    }
}
