import SwiftUI
import AVKit
import AVFoundation
import Combine
import UIKit

// MARK: - 视频播放（本地 mp4/mov + m3u8 链接）
//
// AVPlayer + 自绘玻璃控制条：播放/暂停、拖动进度、倍速、全屏（横屏）、
// AirPlay、续播（位置存 Persistence 自己的键 videoPositions，同时记
// recordProgress 进接着读）。加载失败如实报错，不假装能播。

enum VideoPositions {
    static func load() -> [String: Double] {
        Persistence.load([String: Double].self, name: "videoPositions", fallback: [:])
    }

    static func position(for bookId: String) -> Double {
        load()[bookId] ?? 0
    }

    static func save(_ seconds: Double, for bookId: String) {
        var all = load()
        if seconds > 3 {
            all[bookId] = seconds
        } else {
            all.removeValue(forKey: bookId)
        }
        Persistence.save(all, name: "videoPositions")
    }

    static func clear(for bookId: String) {
        var all = load()
        all.removeValue(forKey: bookId)
        Persistence.save(all, name: "videoPositions")
    }
}

struct PlayerLayerView: UIViewRepresentable {
    var player: AVPlayer

    final class HostView: UIView {
        var playerLayer: AVPlayerLayer?
        override func layoutSubviews() {
            super.layoutSubviews()
            playerLayer?.frame = bounds
        }
    }

    func makeUIView(context: Context) -> HostView {
        let view = HostView()
        view.backgroundColor = .black
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspect
        view.layer.addSublayer(layer)
        view.playerLayer = layer
        return view
    }

    func updateUIView(_ uiView: HostView, context: Context) {
        if uiView.playerLayer?.player !== player {
            uiView.playerLayer?.player = player
        }
        uiView.setNeedsLayout()
    }
}

struct RoutePickerView: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = .white
        picker.activeTintColor = .tintColor
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

final class VideoPlayerModel: ObservableObject {
    @Published var isPlaying = false
    @Published var isBuffering = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var rate: Float = 1
    @Published var errorMessage: String?
    @Published var didEnd = false
    @Published var isScrubbing = false
    @Published var scrubTime: Double = 0

    let player: AVPlayer
    var onSavePosition: ((Double) -> Void)?

    private var timeObserver: Any?
    private var cancellables: Set<AnyCancellable> = []
    private var lastSavedSecond: Double = 0

    init(url: URL) {
        let item = AVPlayerItem(url: url)
        player = AVPlayer(playerItem: item)
        player.automaticallyWaitsToMinimizeStalling = true

        item.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self else { return }
                if status == .failed {
                    self.errorMessage = item.error?.localizedDescription
                        ?? "视频加载失败，可能是链接失效或格式不受支持"
                    self.isPlaying = false
                    self.isBuffering = false
                } else if status == .readyToPlay {
                    self.errorMessage = nil
                }
            }
            .store(in: &cancellables)

        item.publisher(for: \.duration)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] duration in
                let seconds = CMTimeGetSeconds(duration)
                if seconds.isFinite, seconds > 0 {
                    self?.duration = seconds
                }
            }
            .store(in: &cancellables)

        player.publisher(for: \.timeControlStatus)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self else { return }
                self.isPlaying = status == .playing
                self.isBuffering = status == .waitingToPlayAtSpecifiedRate
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(
            for: .AVPlayerItemDidPlayToEndTime, object: item)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.didEnd = true
                self?.isPlaying = false
            }
            .store(in: &cancellables)

        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            guard let self else { return }
            let seconds = CMTimeGetSeconds(time)
            guard seconds.isFinite else { return }
            if !self.isScrubbing {
                self.currentTime = seconds
            }
            if self.duration <= 0,
               let itemDuration = self.player.currentItem?.duration {
                let durationSeconds = CMTimeGetSeconds(itemDuration)
                if durationSeconds.isFinite, durationSeconds > 0 {
                    self.duration = durationSeconds
                }
            }
            if abs(seconds - self.lastSavedSecond) >= 5, seconds > 0 {
                self.lastSavedSecond = seconds
                self.onSavePosition?(seconds)
            }
        }
    }

    func play() {
        didEnd = false
        // 用 rate 直接起播，保留所选倍速（play() 会把速率重置为 1）。
        player.rate = rate
    }

    func pause() {
        player.pause()
    }

    func togglePlay() {
        if isPlaying {
            pause()
        } else {
            if didEnd {
                seek(to: 0)
            }
            play()
        }
    }

    func seek(to seconds: Double) {
        let target = max(0, seconds)
        currentTime = target
        player.seek(
            to: CMTime(seconds: target, preferredTimescale: 600),
            toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func setRate(_ newRate: Float) {
        rate = newRate
        if isPlaying {
            player.rate = newRate
        }
    }

    func teardown() {
        pause()
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        cancellables.removeAll()
    }
}

struct VideoPlayerView: View {
    var book: Book
    var record: LocalBookRecord

    var body: some View { content.hidesTabBar() }
    private var content: some View {
        Group {
            if let url = record.playbackURL {
                VideoPlayerContent(book: book, record: record, url: url)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "play.slash")
                        .font(.system(size: 30)).foregroundStyle(Yueli.secondary)
                    Text("找不到视频文件或链接，本地文件可能已被删除。")
                        .font(.subheadline).foregroundStyle(Yueli.secondary)
                        .multilineTextAlignment(.center).padding(.horizontal, 32)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(DawnBackground())
                .navigationTitle(book.title)
                .navigationBarTitleDisplayMode(.inline)
            }
        }
    }
}

struct VideoPlayerContent: View {
    @EnvironmentObject var store: AppStore
    var book: Book
    var record: LocalBookRecord
    var url: URL
    @StateObject private var model: VideoPlayerModel
    @State private var showControls = true
    @State private var isFullscreen = false
    @State private var resumeNote: String?
    @State private var sessionStart = Date()
    @State private var didStart = false

    init(book: Book, record: LocalBookRecord, url: URL) {
        self.book = book
        self.record = record
        self.url = url
        _model = StateObject(wrappedValue: VideoPlayerModel(url: url))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // 全屏时底层只留黑框，避免同一 AVPlayer 同时挂两个播放层抢画面。
                Group {
                    if isFullscreen {
                        Color.black
                    } else {
                        playerArea(fullscreen: false)
                    }
                }
                .aspectRatio(16 / 9, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                infoCard
                rateCard
            }
            .padding(18).padding(.bottom, 110)
        }
        .background(DawnBackground())
        .navigationTitle(book.title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            sessionStart = Date()
            guard !didStart else { return }
            didStart = true
            startPlayback()
        }
        .onDisappear {
            persistPosition()
            ReadingActivityStore.record(
                seconds: min(Date().timeIntervalSince(sessionStart), 4 * 3600),
                pages: 0)
            model.teardown()
        }
        .onChange(of: model.didEnd) { ended in
            if ended {
                VideoPositions.clear(for: book.id)
            }
        }
        .fullScreenCover(isPresented: $isFullscreen) {
            ZStack {
                Color.black.ignoresSafeArea()
                playerArea(fullscreen: true)
                    .ignoresSafeArea()
            }
            .onAppear { requestOrientation(.landscape) }
            .onDisappear { requestOrientation(.portrait) }
        }
    }

    // MARK: 播放区 + 玻璃控制条

    private func playerArea(fullscreen: Bool) -> some View {
        ZStack {
            PlayerLayerView(player: model.player)
            if model.isBuffering, model.errorMessage == nil {
                ProgressView().tint(.white).scaleEffect(1.3)
            }
            if let errorMessage = model.errorMessage {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 26)).foregroundStyle(.white.opacity(0.85))
                    Text(errorMessage)
                        .font(.subheadline).foregroundStyle(.white.opacity(0.9))
                        .multilineTextAlignment(.center).padding(.horizontal, 28)
                    if record.isStream {
                        Text("m3u8 链接可能已失效，可删除后重新添加新链接。")
                            .font(.caption).foregroundStyle(.white.opacity(0.65))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(0.55))
            } else if model.didEnd {
                Button {
                    model.seek(to: 0)
                    model.play()
                } label: {
                    VStack(spacing: 8) {
                        Image(systemName: "arrow.counterclockwise.circle.fill")
                            .font(.system(size: 52)).foregroundStyle(.white.opacity(0.92))
                        Text("重新播放").font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                }
                .buttonStyle(.plain)
            }
            if showControls, model.errorMessage == nil {
                VStack {
                    if let resumeNote {
                        Text(resumeNote)
                            .font(.caption.weight(.semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(Color.black.opacity(0.45), in: Capsule())
                            .padding(.top, 12)
                    }
                    Spacer()
                    controlBar(fullscreen: fullscreen)
                        .padding(.horizontal, 12)
                        .padding(.bottom, fullscreen ? 22 : 12)
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.easeOut(duration: 0.2)) { showControls.toggle() }
        }
    }

    private func controlBar(fullscreen: Bool) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                Text(formatPlaybackTime(model.isScrubbing ? model.scrubTime : model.currentTime))
                    .font(.caption.weight(.semibold)).foregroundStyle(Yueli.ink)
                    .monospacedDigit()
                Slider(
                    value: Binding(
                        get: { model.isScrubbing ? model.scrubTime : model.currentTime },
                        set: { model.scrubTime = $0 }),
                    in: 0...max(model.duration, 1)
                ) { editing in
                    if editing {
                        model.isScrubbing = true
                        model.scrubTime = model.currentTime
                    } else {
                        model.isScrubbing = false
                        model.seek(to: model.scrubTime)
                    }
                }
                .tint(Yueli.accent)
                .disabled(model.duration <= 0)
                Text(formatPlaybackTime(model.duration))
                    .font(.caption).foregroundStyle(Yueli.secondary)
                    .monospacedDigit()
            }
            HStack(spacing: 18) {
                Button {
                    model.togglePlay()
                } label: {
                    Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 22, weight: .semibold))
                }
                Button {
                    model.seek(to: model.currentTime - 15)
                } label: {
                    Image(systemName: "gobackward.15").font(.system(size: 19))
                }
                Button {
                    model.seek(to: model.currentTime + 15)
                } label: {
                    Image(systemName: "goforward.15").font(.system(size: 19))
                }
                Spacer()
                rateMenu
                RoutePickerView().frame(width: 30, height: 30)
                Button {
                    isFullscreen.toggle()
                } label: {
                    Image(systemName: fullscreen
                        ? "arrow.down.right.and.arrow.up.left"
                        : "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 18, weight: .semibold))
                }
            }
            .foregroundStyle(Yueli.ink)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .yueliGlass(.rounded(20), interactive: true)
    }

    private var rateMenu: some View {
        Menu {
            ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 2], id: \.self) { value in
                Button {
                    model.setRate(value)
                } label: {
                    if model.rate == value {
                        Label(rateLabel(value), systemImage: "checkmark")
                    } else {
                        Text(rateLabel(value))
                    }
                }
            }
        } label: {
            Text(rateLabel(model.rate))
                .font(.subheadline.weight(.bold))
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Yueli.accent.opacity(0.16), in: Capsule())
                .foregroundStyle(Yueli.accent)
        }
    }

    private func rateLabel(_ value: Float) -> String {
        value == 1 ? "1x" : String(format: "%gx", Double(value))
    }

    private var infoCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 6) {
                Text(book.title).font(.headline).foregroundStyle(Yueli.ink)
                Text(infoLine).font(.subheadline).foregroundStyle(Yueli.secondary)
                if record.isStream {
                    Text("m3u8 在线流，播放需联网；时长以流实际返回为准。")
                        .font(.caption).foregroundStyle(Yueli.secondary)
                }
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var infoLine: String {
        var parts = [record.format]
        let duration = model.duration > 0 ? model.duration : (record.durationSeconds ?? 0)
        if duration > 0 {
            parts.append("时长 \(formatPlaybackTime(duration))")
        }
        let saved = VideoPositions.position(for: book.id)
        if saved > 3 {
            parts.append("上次看到 \(formatPlaybackTime(saved))")
        }
        return parts.joined(separator: " · ")
    }

    private var rateCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("倍速").font(.headline).foregroundStyle(Yueli.ink)
                HStack(spacing: 8) {
                    ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 2], id: \.self) { value in
                        Button {
                            model.setRate(value)
                        } label: {
                            Text(rateLabel(value))
                                .font(.system(size: 13, weight: .semibold))
                                .padding(.horizontal, 12).padding(.vertical, 7)
                                .background(model.rate == value
                                    ? Yueli.accent : Color.white.opacity(0.75),
                                            in: Capsule())
                                .foregroundStyle(model.rate == value ? .white : Yueli.ink)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: 续播 / 持久化 / 方向

    private func startPlayback() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        let storeRef = store
        let bookRef = book
        model.onSavePosition = { seconds in
            VideoPositions.save(seconds, for: bookRef.id)
            storeRef.recordProgress(book: bookRef, progress: ReadingProgress(
                chapterIndex: 0,
                chapterTitle: "看到 \(formatPlaybackTime(seconds))",
                pageIndex: Int(seconds),
                totalChapters: 1,
                lastReadAt: Date()))
        }
        let saved = VideoPositions.position(for: book.id)
        let knownDuration = record.durationSeconds ?? 0
        if saved > 5, knownDuration == 0 || saved < knownDuration - 10 {
            model.seek(to: saved)
            resumeNote = "已从 \(formatPlaybackTime(saved)) 续播"
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                withAnimation { resumeNote = nil }
            }
        }
        model.play()
        saveProgress()
    }

    private func persistPosition() {
        if model.didEnd {
            VideoPositions.clear(for: book.id)
        } else {
            VideoPositions.save(model.currentTime, for: book.id)
        }
        saveProgress()
    }

    private func saveProgress() {
        store.recordProgress(book: book, progress: ReadingProgress(
            chapterIndex: 0,
            chapterTitle: "看到 \(formatPlaybackTime(model.currentTime))",
            pageIndex: Int(model.currentTime),
            totalChapters: 1,
            lastReadAt: Date()))
    }

    private func requestOrientation(_ orientations: UIInterfaceOrientationMask) {
        guard let scene = UIApplication.shared.connectedScenes
            .first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene else {
            return
        }
        scene.requestGeometryUpdate(
            UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: orientations))
    }
}
