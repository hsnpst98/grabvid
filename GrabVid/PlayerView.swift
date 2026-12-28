import AVFoundation
import AVKit
import SwiftUI
import UniformTypeIdentifiers

private let accent = Color(red: 0.30, green: 0.55, blue: 1.0)

func setOrientation(_ mask: UIInterfaceOrientationMask) {
    AppDelegate.orientationLock = mask
    guard let scene = UIApplication.shared.connectedScenes.first(where: { $0 is UIWindowScene }) as? UIWindowScene else { return }
    scene.windows.first?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
    scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
}

// MARK: - Video surface with gestures

struct GestureHandlers {
    var tap: () -> Void
    var doubleTap: (Bool) -> Void
    var hold: (Bool) -> Void
    var hBegan: () -> Void
    var hDelta: (Double) -> Void
    var hEnded: () -> Void
    var vBegan: (Bool) -> Void
    var vDelta: (Double, Bool) -> Void
    var vEnded: () -> Void
}

final class GestureView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

struct VideoSurface: UIViewRepresentable {
    let model: PlayerModel
    let handlers: GestureHandlers

    func makeUIView(context: Context) -> GestureView {
        let v = GestureView()
        v.backgroundColor = .black
        v.playerLayer.player = model.player
        v.playerLayer.videoGravity = .resizeAspect
        v.addSubview(model.volumeView)
        model.layer = v.playerLayer
        if AVPictureInPictureController.isPictureInPictureSupported() {
            let p = AVPictureInPictureController(playerLayer: v.playerLayer)
            p?.canStartPictureInPictureAutomaticallyFromInline = true
            model.pip = p
        }
        context.coordinator.attach(to: v)
        return v
    }

    func updateUIView(_ v: GestureView, context: Context) {
        context.coordinator.handlers = handlers
    }

    func makeCoordinator() -> Coordinator { Coordinator(handlers) }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var handlers: GestureHandlers
        private var vpanRef: UIPanGestureRecognizer?
        private var leftSide = true

        init(_ h: GestureHandlers) { handlers = h }

        func attach(to v: UIView) {
            let dbl = UITapGestureRecognizer(target: self, action: #selector(doubleTap(_:)))
            dbl.numberOfTapsRequired = 2
            let one = UITapGestureRecognizer(target: self, action: #selector(singleTap(_:)))
            one.require(toFail: dbl)
            let lp = UILongPressGestureRecognizer(target: self, action: #selector(longPress(_:)))
            lp.minimumPressDuration = 0.35
            let hpan = UIPanGestureRecognizer(target: self, action: #selector(hPan(_:)))
            hpan.delegate = self
            let vpan = UIPanGestureRecognizer(target: self, action: #selector(vPan(_:)))
            vpan.delegate = self
            vpanRef = vpan
            let all: [UIGestureRecognizer] = [dbl, one, lp, hpan, vpan]
            all.forEach { v.addGestureRecognizer($0) }
        }

        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            if let p = g as? UIPanGestureRecognizer {
                let v = p.velocity(in: p.view)
                return p === vpanRef ? abs(v.y) > abs(v.x) : abs(v.x) > abs(v.y)
            }
            return true
        }

        @objc func singleTap(_ g: UITapGestureRecognizer) { handlers.tap() }

        @objc func doubleTap(_ g: UITapGestureRecognizer) {
            let x = g.location(in: g.view).x
            handlers.doubleTap(x > (g.view?.bounds.midX ?? 0))
        }

        @objc func longPress(_ g: UILongPressGestureRecognizer) {
            switch g.state {
            case .began: handlers.hold(true)
            case .ended, .cancelled, .failed: handlers.hold(false)
            default: break
            }
        }

        @objc func hPan(_ g: UIPanGestureRecognizer) {
            switch g.state {
            case .began:
                handlers.hBegan()
            case .changed:
                let t = g.translation(in: g.view)
                g.setTranslation(.zero, in: g.view)
                handlers.hDelta(Double(t.x))
            case .ended, .cancelled, .failed:
                handlers.hEnded()
            default: break
            }
        }

        @objc func vPan(_ g: UIPanGestureRecognizer) {
            guard let view = g.view else { return }
            switch g.state {
            case .began:
                leftSide = g.location(in: view).x < view.bounds.midX
                handlers.vBegan(leftSide)
            case .changed:
                let t = g.translation(in: view)
                g.setTranslation(.zero, in: view)
                handlers.vDelta(Double(-t.y / max(view.bounds.height, 1)) * 1.3, leftSide)
            case .ended, .cancelled, .failed:
                handlers.vEnded()
            default: break
            }
        }
    }
}

struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.tintColor = .white
        v.activeTintColor = UIColor(red: 0.30, green: 0.55, blue: 1.0, alpha: 1)
        v.prioritizesVideoDevices = true
        return v
    }
    func updateUIView(_ v: AVRoutePickerView, context: Context) {}
}

// MARK: - Timeline

struct TimelineBar: View {
    @ObservedObject var m: PlayerModel

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let t = m.scrubbing ? m.scrubTime : m.current
            let frac = m.duration > 0 ? min(max(t / m.duration, 0), 1) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.2)).frame(height: 6)
                Capsule().fill(accent).frame(width: w * CGFloat(frac), height: 6)
                Circle().fill(Color.white)
                    .frame(width: m.scrubbing ? 26 : 20, height: m.scrubbing ? 26 : 20)
                    .offset(x: w * CGFloat(frac) - (m.scrubbing ? 13 : 10))
            }
            .frame(height: 44)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        m.scrubChanged(x: v.location.x, startX: v.startLocation.x,
                                       dy: v.translation.height, width: w)
                    }
                    .onEnded { _ in m.scrubEnded() }
            )
        }
        .frame(height: 44)
    }
}

// MARK: - Player

struct PlayerView: View {
    @StateObject private var m: PlayerModel
    @State private var showControls = true
    @State private var landscape = false
    @State private var showSubPicker = false
    @State private var hideToken = 0
    @Environment(\.verticalSizeClass) private var vsc
    private let onClose: () -> Void

    init(source: PlayerSource, onClose: @escaping () -> Void) {
        _m = StateObject(wrappedValue: PlayerModel(source: source))
        self.onClose = onClose
    }

    var body: some View {
        VStack(spacing: 0) {
            if showControls { topBar }
            videoArea
            if showControls { bottomBar }
        }
        .background(Color.black.ignoresSafeArea())
        .ignoresSafeArea(edges: showControls ? Edge.Set() : Edge.Set.all)
        .statusBarHidden(!showControls)
        .persistentSystemOverlays(showControls ? .automatic : .hidden)
        .animation(.easeInOut(duration: 0.2), value: showControls)
        .onChange(of: m.isLandscapeVideo) { v in
            if let v = v {
                landscape = v
                setOrientation(v ? .landscape : .portrait)
            }
        }
        .onChange(of: showControls) { on in if on { scheduleHide() } }
        .onChange(of: m.isPlaying) { on in if on { scheduleHide() } }
        .onChange(of: m.scrubbing) { on in if !on { scheduleHide() } }
        .onChange(of: m.ended) { e in if e { showControls = true } }
        .onAppear { scheduleHide() }
        .onDisappear { m.teardown() }
        .fileImporter(isPresented: $showSubPicker, allowedContentTypes: [.data]) { result in
            if case .success(let url) = result { m.loadSubtitleFile(url) }
        }
        .alert("Can't play this video", isPresented: $m.failed) {
            Button("OK", role: .cancel) { close() }
        } message: {
            Text("The link may not be a direct video, or the site blocked it.")
        }
    }

    private func close() {
        m.teardown()
        setOrientation(.portrait)
        onClose()
    }

    private func rotate() {
        landscape.toggle()
        setOrientation(landscape ? .landscape : .portrait)
    }

    private func scheduleHide() {
        guard UserDefaults.standard.bool(forKey: "autoHide") else { return }
        hideToken += 1
        let t = hideToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            if t == hideToken, m.isPlaying, !m.scrubbing, showControls { showControls = false }
        }
    }

    private var handlers: GestureHandlers {
        GestureHandlers(
            tap: { showControls.toggle() },
            doubleTap: { right in m.skip(right) },
            hold: { on in m.hold(on) },
            hBegan: { m.panBegan() },
            hDelta: { d in m.panDelta(d) },
            hEnded: { m.panEnded() },
            vBegan: { left in m.vBegan(left: left) },
            vDelta: { d, left in m.vDelta(d, left: left) },
            vEnded: { m.vEnded() })
    }

    // MARK: pieces

    private var topBar: some View {
        HStack(spacing: 8) {
            Button { close() } label: {
                Image(systemName: "chevron.left").font(.system(size: 18, weight: .semibold))
                    .frame(width: 44, height: 44)
            }
            Text(m.title).font(.headline).lineLimit(1).frame(maxWidth: .infinity)
            Color.clear.frame(width: 44, height: 44)
        }
        .foregroundColor(.white)
        .padding(.horizontal, 12)
        .padding(.top, 4)
    }

    private var videoArea: some View {
        GeometryReader { geo in
            ZStack {
                VideoSurface(model: m, handlers: handlers)
                overlays(geo.size)
            }
        }
    }

    private func badge(_ text: String, icon: String? = nil) -> some View {
        HStack(spacing: 6) {
            Text(text).font(.system(size: 15, weight: .bold))
            if let icon = icon { Image(systemName: icon).font(.system(size: 13, weight: .bold)) }
        }
        .foregroundColor(.white)
        .padding(.horizontal, 14).padding(.vertical, 7)
        .background(Color.black.opacity(0.65), in: Capsule())
    }

    private func overlays(_ size: CGSize) -> some View {
        ZStack {
            VStack(spacing: 8) {
                if m.holding {
                    badge(m.holdText, icon: "forward.fill")
                } else if m.jogging {
                    badge(fmtTime(m.current))
                }
                if let h = m.hud {
                    HStack(spacing: 8) {
                        Image(systemName: h.icon)
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.3))
                            Capsule().fill(Color.white).frame(width: 90 * CGFloat(h.value))
                        }
                        .frame(width: 90, height: 4)
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .background(Color.black.opacity(0.65), in: Capsule())
                }
                if let n = m.notice { badge(n) }
                Spacer()
            }
            .padding(.top, 16)

            if let f = m.feedback {
                HStack {
                    if f.right { Spacer() }
                    badge(f.text).padding(.horizontal, 40)
                    if !f.right { Spacer() }
                }
            }
            if let s = m.subtitleText, !m.scrubbing {
                VStack {
                    Spacer()
                    Text(s)
                        .font(.system(size: 17, weight: .semibold))
                        .multilineTextAlignment(.center)
                        .foregroundColor(.white)
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
                        .padding(.bottom, 14).padding(.horizontal, 20)
                }
            }
            if m.scrubbing { thumbView(size) }
        }
        .allowsHitTesting(false)
    }

    private func thumbView(_ size: CGSize) -> some View {
        let frac = m.duration > 0 ? m.scrubTime / m.duration : 0
        let barW = max(size.width - 140, 1)
        let x = min(max(70 + CGFloat(frac) * barW, 90), size.width - 90)
        let maxH = min(160, size.height * 0.5)
        return VStack(spacing: 4) {
            if let img = m.thumb {
                Image(uiImage: img).resizable().scaledToFit()
                    .frame(maxWidth: 160, maxHeight: maxH)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white, lineWidth: 2))
            }
            Text("\(fmtTime(m.scrubTime)) · \(m.scrubLabel)")
                .font(.footnote.weight(.bold)).foregroundColor(.white)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Color.black.opacity(0.65), in: Capsule())
        }
        .position(x: x, y: size.height - 20 - maxH / 2)
    }

    private func rateText(_ r: Double) -> String { String(format: "%g", r) + "x" }

    private var speedMenu: some View {
        Menu {
            ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { r in
                Button(rateText(r)) { m.setSpeed(Float(r)); scheduleHide() }
            }
        } label: {
            Text(rateText(Double(m.rate))).font(.system(size: 14, weight: .semibold))
                .foregroundColor(.white)
                .frame(minWidth: 48, minHeight: 36)
                .background(Color.white.opacity(0.12), in: Capsule())
        }
        .frame(minHeight: 44)
    }

    private var ccMenu: some View {
        Menu {
            Button((m.subtitlesOff ? "✓ " : "") + "Subtitles off") { m.selectSubtitle(nil) }
            ForEach(Array(m.subtitleOptions.enumerated()), id: \.offset) { _, o in
                Button((m.selectedSubtitle == o ? "✓ " : "") + o.displayName) { m.selectSubtitle(o) }
            }
            if let n = m.externalSubName { Button("✓ " + n) {} }
            Button("Add subtitle file…") { showSubPicker = true }
            if m.audioOptions.count > 1 {
                Divider()
                ForEach(Array(m.audioOptions.enumerated()), id: \.offset) { _, o in
                    Button((m.selectedAudio == o ? "✓ " : "") + o.displayName) { m.selectAudio(o) }
                }
            }
        } label: {
            Image(systemName: m.subtitlesOff ? "captions.bubble" : "captions.bubble.fill")
                .font(.system(size: 19)).foregroundColor(.white)
                .frame(width: 44, height: 44)
        }
    }

    private var moreMenu: some View {
        Menu {
            if m.pipSupported {
                Button { m.startPiP() } label: { Label("Picture in Picture", systemImage: "pip.enter") }
            }
            if m.hasPrev {
                Button { m.previous() } label: { Label("Previous video", systemImage: "backward.end.fill") }
            }
            if m.hasNext {
                Button { m.next() } label: { Label("Next video", systemImage: "forward.end.fill") }
            }
            Button { rotate() } label: { Label("Rotate screen", systemImage: "rotate.right") }
        } label: {
            Image(systemName: "ellipsis.circle").font(.system(size: 20)).foregroundColor(.white)
                .frame(width: 44, height: 44)
        }
    }

    private func skipButton(_ forward: Bool) -> some View {
        let s = max(1, UserDefaults.standard.integer(forKey: "skipSeconds"))
        return Button { m.skip(forward); scheduleHide() } label: {
            ZStack {
                Image(systemName: forward ? "arrow.clockwise" : "arrow.counterclockwise")
                    .font(.system(size: 30))
                Text("\(s)").font(.system(size: 11, weight: .bold))
            }
            .foregroundColor(.white)
            .frame(width: 44, height: 44)
        }
    }

    private var playButton: some View {
        Button { m.togglePlay(); scheduleHide() } label: {
            Image(systemName: m.isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: 22, weight: .bold))
                .foregroundColor(Color(red: 0.02, green: 0.07, blue: 0.17))
                .frame(width: 48, height: 48)
                .background(accent, in: Circle())
        }
    }

    private var timeLabel: some View {
        Text(fmtTime(m.scrubbing ? m.scrubTime : m.current))
            .font(.caption.monospacedDigit()).foregroundColor(Color.white.opacity(0.7))
            .frame(width: 44, alignment: .trailing)
    }

    private var durationLabel: some View {
        Text(fmtTime(m.duration))
            .font(.caption.monospacedDigit()).foregroundColor(Color.white.opacity(0.7))
            .frame(width: 44, alignment: .leading)
    }

    @ViewBuilder
    private var bottomBar: some View {
        Group {
            if vsc == .compact {
                HStack(spacing: 6) {
                    speedMenu
                    ccMenu
                    skipButton(false)
                    playButton
                    skipButton(true)
                    timeLabel
                    TimelineBar(m: m)
                    durationLabel
                    AirPlayButton().frame(width: 36, height: 36)
                    moreMenu
                }
            } else {
                VStack(spacing: 2) {
                    HStack(spacing: 10) {
                        timeLabel
                        TimelineBar(m: m)
                        durationLabel
                    }
                    HStack {
                        speedMenu
                        ccMenu
                        Spacer()
                        skipButton(false)
                        playButton
                        skipButton(true)
                        Spacer()
                        AirPlayButton().frame(width: 36, height: 36)
                        moreMenu
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 4)
        .background(Color(red: 0.07, green: 0.08, blue: 0.11))
    }
}
