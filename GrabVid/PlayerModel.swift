import AVFoundation
import AVKit
import Combine
import MediaPlayer
import UIKit

struct QueueEntry {
    let url: URL
    let title: String
}

struct PlayerSource: Identifiable {
    let id = UUID()
    let url: URL
    let title: String
    var headers: [String: String] = [:]
    var queue: [QueueEntry] = []
    var queueIndex = 0
}

final class PlayerCoordinator: ObservableObject {
    @Published var source: PlayerSource?

    func open(url: URL, title: String? = nil, headers: [String: String] = [:],
              queue: [QueueEntry] = [], index: Int = 0) {
        let t = (title?.isEmpty == false ? title : nil)
            ?? (url.lastPathComponent.isEmpty ? (url.host ?? "Video") : url.lastPathComponent)
        source = PlayerSource(url: url, title: t, headers: headers, queue: queue, queueIndex: index)
    }
}

struct Feedback: Equatable {
    let text: String
    let right: Bool
}

struct HUD: Equatable {
    let icon: String
    let value: Double
}

func fmtTime(_ s: Double) -> String {
    guard s.isFinite, s >= 0 else { return "0:00" }
    let t = Int(s)
    let h = t / 3600, m = (t % 3600) / 60, sec = t % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
}

final class PlayerModel: ObservableObject {
    let player = AVPlayer()
    let volumeView = MPVolumeView(frame: CGRect(x: -3000, y: -3000, width: 10, height: 10))
    weak var layer: AVPlayerLayer?
    var pip: AVPictureInPictureController?

    private var asset: AVURLAsset!
    private var generator: AVAssetImageGenerator!
    private var resumeKey = ""
    private var timeObserver: Any?
    private var bag = Set<AnyCancellable>()
    private var itemBag = Set<AnyCancellable>()
    private var seeking = false
    private var pending: Double?
    private var didResume = false
    private var tornDown = false
    private var tickCount = 0
    private var holdWasPlaying = false
    private var jogWasPlaying = false
    private var scrubWasPlaying = false
    private var scrubLastX: CGFloat = 0
    private var vValue = 0.0
    private var hudToken = 0
    private var noticeToken = 0
    private var cues: [Cue] = []
    private var audioGroup: AVMediaSelectionGroup?
    private var legibleGroup: AVMediaSelectionGroup?
    private var remoteTokens: [(MPRemoteCommand, Any)] = []
    private var notifTokens: [NSObjectProtocol] = []
    private var queue: [QueueEntry] = []

    @Published var title = ""
    @Published var queueIndex = 0
    @Published var current: Double = 0
    @Published var duration: Double = 0
    @Published var isPlaying = false
    @Published var ended = false
    @Published var rate: Float = 1
    @Published var isLandscapeVideo: Bool?
    @Published var holding = false
    @Published var holdText = "2x"
    @Published var jogging = false
    @Published var feedback: Feedback?
    @Published var hud: HUD?
    @Published var notice: String?
    @Published var scrubbing = false
    @Published var scrubTime: Double = 0
    @Published var scrubLabel = ""
    @Published var thumb: UIImage?
    @Published var failed = false
    @Published var subtitleText: String?
    @Published var externalSubName: String?
    @Published var audioOptions: [AVMediaSelectionOption] = []
    @Published var subtitleOptions: [AVMediaSelectionOption] = []
    @Published var selectedAudio: AVMediaSelectionOption?
    @Published var selectedSubtitle: AVMediaSelectionOption?

    var hasNext: Bool { queueIndex + 1 < queue.count }
    var hasPrev: Bool { queueIndex > 0 }
    var subtitlesOff: Bool { selectedSubtitle == nil && externalSubName == nil }
    var pipSupported: Bool { pip != nil }

    init(source: PlayerSource) {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        queue = source.queue
        queueIndex = source.queueIndex
        observePlayer()
        setupRemote()
        observeAppState()
        load(source)
    }

    // MARK: loading

    private func load(_ s: PlayerSource) {
        if asset != nil { saveResume() }
        itemBag.removeAll()
        title = s.title
        var opts: [String: Any] = [:]
        if !s.headers.isEmpty { opts["AVURLAssetHTTPHeaderFieldsKey"] = s.headers }
        asset = AVURLAsset(url: s.url, options: opts)
        let item = AVPlayerItem(asset: asset)
        generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 1, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)
        resumeKey = s.url.absoluteString
        didResume = false
        duration = 0
        current = 0
        ended = false
        thumb = nil
        cues = []
        subtitleText = nil
        externalSubName = nil
        audioOptions = []
        subtitleOptions = []
        selectedAudio = nil
        selectedSubtitle = nil
        observeItem(item)
        player.replaceCurrentItem(with: item)
        player.defaultRate = rate
        loadSelectionGroups()
        loadSidecarSubtitles(s.url)
        player.play()
        updateNowPlaying()
    }

    func next() {
        guard hasNext else { return }
        queueIndex += 1
        let e = queue[queueIndex]
        load(PlayerSource(url: e.url, title: e.title, headers: [:], queue: queue, queueIndex: queueIndex))
    }

    func previous() {
        if current > 3 || !hasPrev { seek(0); return }
        queueIndex -= 1
        let e = queue[queueIndex]
        load(PlayerSource(url: e.url, title: e.title, headers: [:], queue: queue, queueIndex: queueIndex))
    }

    // MARK: observers

    private func observePlayer() {
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main
        ) { [weak self] t in self?.tick(t) }
        player.publisher(for: \.timeControlStatus)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] s in
                self?.isPlaying = (s != .paused)
                self?.updateNowPlaying()
            }
            .store(in: &bag)
    }

    private func observeItem(_ item: AVPlayerItem) {
        item.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] s in if s == .failed { self?.failed = true } }
            .store(in: &itemBag)
        item.publisher(for: \.duration)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] d in
                guard let self = self, d.seconds.isFinite, d.seconds > 0 else { return }
                self.duration = d.seconds
                self.resumeIfNeeded()
                self.updateNowPlaying()
            }
            .store(in: &itemBag)
        item.publisher(for: \.presentationSize)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] size in
                guard let self = self, size.width > 0, size.height > 0 else { return }
                self.isLandscapeVideo = size.width >= size.height
            }
            .store(in: &itemBag)
        NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime, object: item)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self = self else { return }
                if self.hasNext { self.next() } else { self.ended = true }
            }
            .store(in: &itemBag)
    }

    private func tick(_ t: CMTime) {
        let sec = t.seconds.isFinite ? t.seconds : 0
        if !scrubbing, !seeking, pending == nil { current = sec }
        if !cues.isEmpty {
            let txt = cues.first { $0.start <= sec && sec <= $0.end }?.text
            if txt != subtitleText { subtitleText = txt }
        }
        tickCount += 1
        if tickCount % 4 == 0 { updateNowPlaying() }
    }

    private func observeAppState() {
        let nc = NotificationCenter.default
        notifTokens.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                          object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            // Detach the video so audio keeps playing in the background (unless Picture in Picture is active).
            if !(self.pip?.isPictureInPictureActive ?? false) { self.layer?.player = nil }
        })
        notifTokens.append(nc.addObserver(forName: UIApplication.willEnterForegroundNotification,
                                          object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            self.layer?.player = self.player
        })
    }

    // MARK: lock screen / Control Center

    private func updateNowPlaying() {
        guard !tornDown else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: current,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(rate) : 0.0
        ]
    }

    private func setupRemote() {
        let c = MPRemoteCommandCenter.shared()
        let skipS = NSNumber(value: max(1, UserDefaults.standard.integer(forKey: "skipSeconds")))
        c.skipForwardCommand.preferredIntervals = [skipS]
        c.skipBackwardCommand.preferredIntervals = [skipS]
        func add(_ cmd: MPRemoteCommand, _ action: @escaping (MPRemoteCommandEvent) -> Void) {
            let token = cmd.addTarget { e in
                DispatchQueue.main.async { action(e) }
                return .success
            }
            remoteTokens.append((cmd, token))
        }
        add(c.playCommand) { [weak self] _ in self?.player.play() }
        add(c.pauseCommand) { [weak self] _ in self?.player.pause() }
        add(c.togglePlayPauseCommand) { [weak self] _ in self?.togglePlay() }
        add(c.skipForwardCommand) { [weak self] _ in self?.skip(true) }
        add(c.skipBackwardCommand) { [weak self] _ in self?.skip(false) }
        add(c.changePlaybackPositionCommand) { [weak self] e in
            if let e = e as? MPChangePlaybackPositionCommandEvent { self?.seek(e.positionTime) }
        }
    }

    // MARK: resume

    private func resumeIfNeeded() {
        guard !didResume, duration > 0 else { return }
        didResume = true
        guard UserDefaults.standard.bool(forKey: "resumePlayback") else { return }
        let saved = (UserDefaults.standard.dictionary(forKey: "resumePositions") as? [String: Double])?[resumeKey] ?? 0
        if saved > 5, saved < duration - 10 { seek(saved) }
    }

    func saveResume() {
        var d = (UserDefaults.standard.dictionary(forKey: "resumePositions") as? [String: Double]) ?? [:]
        if duration > 0, current > 5, current < duration - 10 { d[resumeKey] = current } else { d[resumeKey] = nil }
        UserDefaults.standard.set(d, forKey: "resumePositions")
    }

    func teardown() {
        guard !tornDown else { return }
        saveResume()
        tornDown = true
        player.pause()
        generator.cancelAllCGImageGeneration()
        if let o = timeObserver { player.removeTimeObserver(o); timeObserver = nil }
        remoteTokens.forEach { $0.0.removeTarget($0.1) }
        remoteTokens = []
        notifTokens.forEach { NotificationCenter.default.removeObserver($0) }
        notifTokens = []
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        pip?.stopPictureInPicture()
    }

    // MARK: basic controls

    func togglePlay() {
        if isPlaying {
            player.pause()
        } else {
            if duration > 0, current >= duration - 0.5 { seek(0) }
            ended = false
            player.play()
        }
    }

    func setSpeed(_ r: Float) {
        rate = r
        player.defaultRate = r
        if isPlaying { player.rate = r }
    }

    func seek(_ t: Double) {
        let upper = duration > 0 ? duration : max(t, 0)
        let target = min(max(t, 0), upper)
        current = target
        pending = target
        drain()
    }

    private func drain() {
        guard !seeking, let t = pending else { return }
        pending = nil
        seeking = true
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async {
                self?.seeking = false
                self?.drain()
            }
        }
    }

    func startPiP() { pip?.startPictureInPicture() }

    private func flashNotice(_ t: String) {
        notice = t
        noticeToken += 1
        let tok = noticeToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            if self?.noticeToken == tok { self?.notice = nil }
        }
    }

    // MARK: gestures

    func skip(_ forward: Bool) {
        let s = Double(max(1, UserDefaults.standard.integer(forKey: "skipSeconds")))
        seek(current + (forward ? s : -s))
        let f = Feedback(text: (forward ? "+" : "-") + "\(Int(s)) s", right: forward)
        feedback = f
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            if self?.feedback == f { self?.feedback = nil }
        }
    }

    func hold(_ on: Bool) {
        if on {
            holdWasPlaying = isPlaying
            let s = UserDefaults.standard.double(forKey: "holdSpeed")
            holdText = String(format: "%g", s) + "x"
            holding = true
            player.rate = Float(s)
        } else {
            holding = false
            if holdWasPlaying { player.rate = rate } else { player.pause() }
        }
    }

    func panBegan() {
        jogWasPlaying = isPlaying
        player.pause()
        jogging = true
    }

    func panDelta(_ dx: Double) {
        let sens = UserDefaults.standard.double(forKey: "jogSens")
        seek(current + dx * (0.02 + sens * 0.28))
    }

    func panEnded() {
        jogging = false
        if jogWasPlaying { player.play() }
    }

    // Vertical swipe: left half = brightness, right half = volume.
    func vBegan(left: Bool) {
        vValue = left ? Double(UIScreen.main.brightness) : Double(AVAudioSession.sharedInstance().outputVolume)
    }

    func vDelta(_ d: Double, left: Bool) {
        vValue = min(max(vValue + d, 0), 1)
        if left {
            UIScreen.main.brightness = CGFloat(vValue)
            showHUD(vValue < 0.5 ? "sun.min.fill" : "sun.max.fill", vValue)
        } else {
            if let s = volumeView.subviews.compactMap({ $0 as? UISlider }).first { s.value = Float(vValue) }
            showHUD(vValue == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill", vValue)
        }
    }

    func vEnded() {
        hudToken += 1
        let tok = hudToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            if self?.hudToken == tok { self?.hud = nil }
        }
    }

    private func showHUD(_ icon: String, _ v: Double) {
        hudToken += 1
        hud = HUD(icon: icon, value: v)
    }

    // MARK: timeline scrubbing (shows frames, does not play)

    func scrubChanged(x: CGFloat, startX: CGFloat, dy: CGFloat, width: CGFloat) {
        guard duration > 0, width > 0 else { return }
        let factor: Double
        let label: String
        if dy < 40 { factor = 1; label = "Scrub" }
        else if dy < 100 { factor = 0.25; label = "Fine" }
        else if dy < 160 { factor = 0.05; label = "Finer" }
        else { factor = 0.01; label = "Finest" }
        if !scrubbing {
            scrubbing = true
            scrubWasPlaying = isPlaying
            player.pause()
            scrubLastX = startX
            scrubTime = Double(min(max(startX / width, 0), 1)) * duration
        }
        scrubTime += Double((x - scrubLastX) / width) * duration * factor
        scrubTime = min(max(scrubTime, 0), duration)
        scrubLastX = x
        scrubLabel = label
        if UserDefaults.standard.bool(forKey: "framePreview") { requestThumb(scrubTime) }
    }

    func scrubEnded() {
        guard scrubbing else { return }
        scrubbing = false
        thumb = nil
        generator.cancelAllCGImageGeneration()
        seek(scrubTime)
        if scrubWasPlaying { player.play() }
    }

    private func requestThumb(_ t: Double) {
        generator.cancelAllCGImageGeneration()
        let tv = NSValue(time: CMTime(seconds: t, preferredTimescale: 600))
        generator.generateCGImagesAsynchronously(forTimes: [tv]) { [weak self] _, cg, _, result, _ in
            guard result == .succeeded, let cg = cg else { return }
            DispatchQueue.main.async { self?.thumb = UIImage(cgImage: cg) }
        }
    }

    // MARK: audio tracks and subtitles

    private func loadSelectionGroups() {
        let a = asset!
        Task {
            let ag = try? await a.loadMediaSelectionGroup(for: .audible)
            let lg = try? await a.loadMediaSelectionGroup(for: .legible)
            await MainActor.run {
                guard a === self.asset else { return }
                self.audioGroup = ag
                self.legibleGroup = lg
                self.audioOptions = ag?.options ?? []
                self.subtitleOptions = (lg?.options ?? []).filter { !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles) }
                if let ag = ag, let sel = self.player.currentItem?.currentMediaSelection {
                    self.selectedAudio = sel.selectedMediaOption(in: ag)
                }
            }
        }
    }

    func selectAudio(_ o: AVMediaSelectionOption) {
        guard let g = audioGroup else { return }
        player.currentItem?.select(o, in: g)
        selectedAudio = o
    }

    func selectSubtitle(_ o: AVMediaSelectionOption?) {
        externalSubName = nil
        cues = []
        subtitleText = nil
        if let g = legibleGroup { player.currentItem?.select(o, in: g) }
        selectedSubtitle = o
    }

    func loadSubtitleFile(_ url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { flashNotice("Couldn't read the file"); return }
        applyExternal(SubtitleParser.parse(data: data), name: url.lastPathComponent)
    }

    private func loadSidecarSubtitles(_ videoURL: URL) {
        guard videoURL.isFileURL else { return }
        for ext in ["srt", "vtt"] {
            let sub = videoURL.deletingPathExtension().appendingPathExtension(ext)
            if let data = try? Data(contentsOf: sub) {
                applyExternal(SubtitleParser.parse(data: data), name: sub.lastPathComponent)
                return
            }
        }
    }

    private func applyExternal(_ c: [Cue], name: String) {
        guard !c.isEmpty else { flashNotice("Subtitle file not recognized"); return }
        cues = c
        externalSubName = name
        if let g = legibleGroup { player.currentItem?.select(nil, in: g) }
        selectedSubtitle = nil
    }
}
