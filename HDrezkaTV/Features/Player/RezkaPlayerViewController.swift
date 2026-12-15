import AVKit
import QuartzCore
import UIKit

struct PlaybackRequest {
    let postId: String
    let title: String
    let posterURL: URL?
    let favs: String
    let translator: Translator
    /// All seasons for this translator; used for "next episode".
    let seasons: [Season]
    var seasonId: String?
    var episodeId: String?
    /// nil resumes from the saved position, 0 starts over.
    var startPosition: Double?
    /// For «Итоги»: what the title is, where it is from and when it came out.
    var genres: [String]?
    var kind: MediaKind?
    var path: String?
    var countries: [String]?
    var year: Int?
}

enum PlayerPresenter {
    @MainActor
    static func present(_ request: PlaybackRequest) {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        guard var top = (windows.first { $0.isKeyWindow } ?? windows.first)?.rootViewController else { return }
        while let presented = top.presentedViewController { top = presented }
        top.present(RezkaPlayerViewController(request: request), animated: true)
    }
}

/// Full-screen player: system transport bar plus quality/subtitle menus and a WebVTT overlay
/// (HDrezka serves subtitles as separate files that AVPlayer cannot attach to an MP4 by itself).
final class RezkaPlayerViewController: AVPlayerViewController {
    private var request: PlaybackRequest
    private var stream: StreamInfo?
    private var quality: StreamQuality?
    private var subtitle: SubtitleTrack?
    private var cues: [SubtitleCue] = []
    /// Kept for the whole player session, across quality switches and episodes.
    private var speed: Float = 1

    private var forecast = BufferForecast()
    private var reserve: StreamReserve?
    private var metricsTask: Task<Void, Never>?
    private var lastSegment: SegmentSample?
    private var underMemoryPressure = false
    private var stall = PlaybackStall()
    private var monitorTimer: Timer?
    private var lastHeartbeat: TimeInterval = 0
    private var eventTimes: [PlaybackSample.Event: TimeInterval] = [:]
    private var diagnosticsObservers: [NSObjectProtocol] = []
    private static let recoveryWindow: TimeInterval = 120
    private static let maximumRecoveries = 3
    private let frozenVideoWatchdog = (UserDefaults.standard.object(forKey: FrozenVideoRecovery.key) as? Bool ?? true) ? FrozenVideoWatchdog() : nil
    private var recoveryAttempts: [TimeInterval] = []
    private var recoveryGaveUp = false
    private var isRecovering = false

    private static let speedOptions: [Float] = [1, 1.25, 1.5, 1.75, 2]

    private let subtitleLabel = UILabel()
    private let spinner = UIActivityIndicatorView(style: .large)

    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var transportObservation: NSKeyValueObservation?
    private var statusObservation: NSKeyValueObservation?
    private var loadedObservation: NSKeyValueObservation?
    /// How much of the video has loaded, for the line under the title; nil until known.
    private var loadedPercent: Int?
    private var loadTask: Task<Void, Never>?
    private var subtitleTask: Task<Void, Never>?
    private var remoteSaveTask: Task<Void, Never>?

    private var pendingSeek: Double?
    private var sourceIndex = 0
    private var lastLocalSave = Date.distantPast
    private var lastRemoteSave = Date()
    private var isTornDown = false
    /// For «Итоги»: where the last tick was, and whether this episode has counted as watched to the end.
    private var lastTickTime: Double?
    private var finishNoted = false

    init(request: PlaybackRequest) {
        self.request = request
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        videoGravity = .resizeAspect
        appliesPreferredDisplayCriteriaAutomatically = true
        player = AVPlayer()
        player?.automaticallyWaitsToMinimizeStalling = true
        // The "Скорость" menu replaces the system speed control so all options sit side by side.
        speeds = []
        setUpOverlay()
        monitorPlayback()
        load(startAt: request.startPosition)
        AchievementTracker.shared.noteStart()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isBeingDismissed || presentingViewController == nil { finish() }
    }

    // MARK: Loading

    private func load(startAt: Double?) {
        loadTask?.cancel()
        resetFrozenVideoRecovery()
        stall.reset()
        finishNoted = false
        lastTickTime = nil
        loadedPercent = nil
        spinner.startAnimating()
        cues = []
        subtitleLabel.attributedText = nil
        rebuildMenus()

        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let stream = try await RezkaClient.shared.stream(
                    postId: request.postId,
                    translator: request.translator,
                    seasonId: request.seasonId,
                    episodeId: request.episodeId,
                    favs: request.favs,
                    format: StreamFormat.current
                )
                try Task.checkCancellation()
                guard let quality = QualityPreference.pick(from: stream.qualities, allowPremium: AuthSession.shared.isPremium) else {
                    throw RezkaError.noStreams
                }
                self.stream = stream
                play(quality, at: startAt ?? savedPosition())
                restoreSubtitle()
                rebuildMenus()
            } catch is CancellationError {
            } catch {
                spinner.stopAnimating()
                report(.streamError, error: (error as NSError).code)
                AuthSession.shared.handle(error)
                showError(error)
            }
        }
    }

    private func play(_ quality: StreamQuality, at position: Double, source: Int = 0, recovering: Bool = false) {
        cancelReserve()
        self.quality = quality
        sourceIndex = source
        isRecovering = recovering
        pendingSeek = position > (recovering ? 0 : 1) ? position : nil
        stall.reset()
        loadedPercent = nil
        lastTickTime = nil
        if recovering {
            showSubtitle(nil)
            spinner.startAnimating()
        }

        let item = AVPlayerItem(url: quality.sources[source])
        item.preferredForwardBufferDuration = forwardBuffer(for: item)
        item.externalMetadata = metadata()
        frozenVideoWatchdog?.attach(to: item, recovering: recovering)
        observe(item)
        player?.replaceCurrentItem(with: item)
        // A later remote pause must win. Never call play() from a delayed seek callback.
        player?.play()
        report(.open)
        loadArtwork(for: item)
    }

    private func observe(_ item: AVPlayerItem) {
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            DispatchQueue.main.async { self?.statusChanged(item) }
        }
        loadedObservation = item.observe(\.loadedTimeRanges, options: [.new]) { [weak self] item, _ in
            DispatchQueue.main.async { self?.updateLoaded(item) }
        }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self, weak item] _ in
            MainActor.assumeIsolated {
                guard let self, let item, item === self.player?.currentItem, !self.isTornDown else { return }
                self.itemDidFinish()
            }
        }
        observeDiagnostics(item)
        monitorSegments(item)
    }

    private func statusChanged(_ item: AVPlayerItem) {
        guard !isTornDown, item === player?.currentItem else { return }
        switch item.status {
        case .readyToPlay:
            report(.ready)
            if isRecovering {
                resumeAfterRecovery(item)
                return
            }
            spinner.stopAnimating()
            if let pendingSeek {
                self.pendingSeek = nil
                player?.seek(to: CMTime(seconds: pendingSeek, preferredTimescale: 600))
            }
        case .failed:
            report(.failed, error: (item.error as NSError?)?.code)
            if let quality, sourceIndex + 1 < quality.sources.count {
                play(quality, at: pendingSeek ?? currentPosition, source: sourceIndex + 1, recovering: isRecovering)
            } else {
                isRecovering = false
                spinner.stopAnimating()
                showError(item.error ?? RezkaError.noStreams)
            }
        default:
            break
        }
    }

    /// How much of the video has loaded, shown under the title until all of it has, so it is clear how
    /// far a quick rewind can go.
    private func updateLoaded(_ item: AVPlayerItem) {
        let duration = currentDuration
        guard item === player?.currentItem, duration > 0 else { return }
        let seconds = item.loadedTimeRanges.map(\.timeRangeValue.duration.seconds)
            .filter { $0.isFinite && $0 > 0 }
            .reduce(0, +)
        // The last fraction of a second is often never reported as loaded.
        let percent = seconds >= duration - 1 ? 100 : min(Int(seconds / duration * 100), 99)
        guard percent != loadedPercent else { return }
        loadedPercent = percent
        item.externalMetadata = item.externalMetadata.filter { $0.identifier != .iTunesMetadataTrackSubTitle }
            + [metadataItem(.iTunesMetadataTrackSubTitle, subtitleLine as NSString)]
    }

    private func itemDidFinish() {
        report(.end)
        guard !isPreviewClip else {
            // A premium-quality teaser ended: keep the episode unwatched and stay on it.
            dismiss(animated: true)
            return
        }
        recordProgress(force: true, finished: true)
        if nextEpisode() != nil {
            playNext()
        } else {
            dismiss(animated: true)
        }
    }

    // MARK: Menus

    private func rebuildMenus() {
        var items: [UIMenuElement] = []

        if let stream {
            let qualities = stream.qualities.sorted { $0.rank > $1.rank }.map { option in
                UIAction(title: option.isPremium ? "\(option.label) ★ Premium" : option.label, state: option == quality ? .on : .off) { [weak self] _ in
                    self?.switchQuality(option)
                }
            }
            items.append(UIMenu(title: String(localized: "Качество"), image: UIImage(systemName: "slider.horizontal.3"), options: .singleSelection, children: qualities))

            if !stream.subtitles.isEmpty {
                var tracks = [UIAction(title: String(localized: "Выключены"), state: subtitle == nil ? .on : .off) { [weak self] _ in
                    self?.selectSubtitle(nil)
                }]
                tracks += stream.subtitles.map { track in
                    UIAction(title: track.label, state: track == subtitle ? .on : .off) { [weak self] _ in
                        self?.selectSubtitle(track)
                    }
                }
                items.append(UIMenu(title: String(localized: "Субтитры"), image: UIImage(systemName: "captions.bubble"), options: .singleSelection, children: tracks))
            }
        }

        let speeds = Self.speedOptions.map { rate in
            UIAction(title: Self.speedLabel(rate), state: rate == speed ? .on : .off) { [weak self] _ in
                self?.setSpeed(rate)
            }
        }
        items.append(UIMenu(title: String(localized: "Скорость"), image: UIImage(systemName: "gauge.with.dots.needle.67percent"), options: .singleSelection, children: speeds))

        if nextEpisode() != nil {
            items.append(UIAction(title: String(localized: "Следующая серия"), image: UIImage(systemName: "forward.end")) { [weak self] _ in
                self?.playNext()
            })
        }

        transportBarCustomMenuItems = items
    }

    private func switchQuality(_ option: StreamQuality) {
        guard option != quality else { return }
        QualityPreference.current = option.label
        let position = pendingSeek ?? currentPosition
        resetFrozenVideoRecovery()
        play(option, at: position)
        rebuildMenus()
    }

    /// `defaultRate` is what `play()` resumes at, so the speed survives pausing and the next episode.
    private func setSpeed(_ rate: Float) {
        cancelReserve()
        speed = rate
        player?.defaultRate = rate
        if let player, player.rate != 0 { player.rate = rate }
        rebuildMenus()
    }

    private static func speedLabel(_ rate: Float) -> String {
        rate == 1 ? String(localized: "Обычная") : rate.formatted() + "×"
    }

    // MARK: Subtitles

    private func restoreSubtitle() {
        let track = SubtitlePreference.current.flatMap { label in stream?.subtitles.first { $0.label == label } }
        selectSubtitle(track, remember: false)
    }

    private func selectSubtitle(_ track: SubtitleTrack?, remember: Bool = true) {
        subtitle = track
        cues = []
        subtitleLabel.attributedText = nil
        if remember { SubtitlePreference.current = track?.label }
        rebuildMenus()

        subtitleTask?.cancel()
        guard let track else { return }
        subtitleTask = Task { [weak self] in
            guard let text = try? await RezkaClient.shared.downloadText(track.url) else { return }
            let cues = WebVTT.parse(text)
            guard let self, !Task.isCancelled, subtitle == track else { return }
            self.cues = cues
        }
    }

    private func setUpOverlay() {
        guard let overlay = contentOverlayView else { return }

        subtitleLabel.numberOfLines = 0
        subtitleLabel.textAlignment = .center
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(subtitleLabel)

        spinner.color = .white
        spinner.hidesWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(spinner)

        NSLayoutConstraint.activate([
            subtitleLabel.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            subtitleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: overlay.leadingAnchor, constant: 160),
            subtitleLabel.bottomAnchor.constraint(equalTo: overlay.bottomAnchor, constant: -90),
            spinner.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: overlay.centerYAnchor),
        ])
    }

    private func showSubtitle(_ text: String?) {
        guard let text else {
            subtitleLabel.attributedText = nil
            return
        }
        guard subtitleLabel.attributedText?.string != text else { return }
        let shadow = NSShadow()
        shadow.shadowColor = UIColor.black
        shadow.shadowBlurRadius = 6
        shadow.shadowOffset = CGSize(width: 0, height: 2)
        subtitleLabel.attributedText = NSAttributedString(string: text, attributes: [
            .font: UIFont.systemFont(ofSize: 48, weight: .semibold),
            .foregroundColor: UIColor.white,
            .strokeColor: UIColor.black,
            .strokeWidth: -2.5,
            .shadow: shadow,
        ])
    }

    // MARK: Progress

    private var currentPosition: Double {
        let seconds = player?.currentTime().seconds ?? 0
        return seconds.isFinite ? seconds : 0
    }

    private var currentDuration: Double {
        let seconds = player?.currentItem?.duration.seconds ?? 0
        return seconds.isFinite ? seconds : 0
    }

    private func tick(_ time: Double) {
        // Back up the boundary observer if its callback is delayed. Never detach inside a tick.
        if let candidate = reserve, abs(time - candidate.plan.target) < 0.26 {
            DispatchQueue.main.async { [weak self, weak candidate] in
                guard let self, let candidate, !self.isTornDown, self.reserve === candidate else { return }
                self.examineReserve()
            }
        }
        if !cues.isEmpty { showSubtitle(WebVTT.text(at: time, in: cues)) }
        if Date().timeIntervalSince(lastLocalSave) > 5 { recordProgress() }
        countWatched(upTo: time)
        recoverFrozenVideoIfNeeded(at: time)
    }

    // The periodic player observer stops ticking during some stalls.
    private func monitorPlayback() {
        guard let player else { return }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self, weak player] time in
            MainActor.assumeIsolated {
                guard let self, let player, self.player === player, !self.isTornDown else { return }
                self.tick(time.seconds)
            }
        }
        transportObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self, weak player] _, change in
            let state = change.newValue
            DispatchQueue.main.async {
                guard let self, let player, self.player === player, !self.isTornDown else { return }
                if state != .playing {
                    self.frozenVideoWatchdog?.reset()
                    self.cancelReserve()
                }
                self.stall.reset()
                self.report(.transport)
            }
        }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, !self.isTornDown else { timer.invalidate(); return }
                self.checkClock()
            }
        }
        timer.tolerance = 0.15
        RunLoop.main.add(timer, forMode: .common)
        monitorTimer = timer
    }

    private func observeDiagnostics(_ item: AVPlayerItem) {
        let center = NotificationCenter.default
        for token in diagnosticsObservers { center.removeObserver(token) }
        let events: [(Notification.Name, PlaybackSample.Event)] = [
            (AVPlayerItem.playbackStalledNotification, .stalled),
            (AVPlayerItem.newErrorLogEntryNotification, .errorLog),
            (AVPlayerItem.failedToPlayToEndTimeNotification, .failedToEnd),
            (AVPlayerItem.timeJumpedNotification, .seek)
        ]
        diagnosticsObservers = events.map { name, event in
            center.addObserver(forName: name, object: item, queue: .main) { [weak self, weak item] note in
                MainActor.assumeIsolated {
                    guard let self, !self.isTornDown, let item, item === self.player?.currentItem else { return }
                    if event == .seek {
                        self.cancelReserve()
                        self.stall.reset()
                        self.frozenVideoWatchdog?.reset()
                    }
                    let code = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError)?.code
                    self.report(event, error: code)
                }
            }
        }
    }

    private var transport: PlaybackSample.Transport {
        guard let player else { return .unknown }
        switch player.timeControlStatus {
        case .paused: return .paused
        case .waitingToPlayAtSpecifiedRate: return .waiting
        case .playing: return .playing
        @unknown default: return .unknown
        }
    }

    private var contiguousBuffer: Double {
        let ranges = player?.currentItem?.loadedTimeRanges.map {
            ($0.timeRangeValue.start.seconds, $0.timeRangeValue.end.seconds)
        } ?? []
        return PlaybackSample.bufferAhead(currentPosition, ranges: ranges)
    }

    private func report(_ event: PlaybackSample.Event, error: Int? = nil) {
        guard PlaybackDiagnostics.enabled, let player else { return }
        let now = CACurrentMediaTime()
        // Coalesce bursts from repeated errors, scrubbing and transport changes.
        if let last = eventTimes[event], now - last < 0.25 { return }
        eventTimes[event] = now
        var sample = PlaybackSample(event: event)
        sample.transport = transport
        if let reason = player.reasonForWaitingToPlay {
            if reason == .toMinimizeStalls { sample.wait = .buffering }
            else if reason == .evaluatingBufferingRate { sample.wait = .evaluating }
            else if reason == .noItemToPlay { sample.wait = .noItem }
            else { sample.wait = .other }
        }
        let item = player.currentItem
        sample.hls = (item?.asset as? AVURLAsset)?.url.pathExtension.lowercased() == "m3u8"
        sample.source = sourceIndex
        sample.qualityRank = quality?.rank ?? 0
        sample.seconds = currentPosition
        sample.ahead = contiguousBuffer
        sample.requestedBuffer = item?.preferredForwardBufferDuration ?? 0
        sample.rate = Double(player.rate)
        sample.empty = item?.isPlaybackBufferEmpty ?? false
        sample.likelyToKeepUp = item?.isPlaybackLikelyToKeepUp ?? false
        sample.attempt = recoveryAttempts.count
        sample.errorCode = error
        sample.build = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String).flatMap(Int.init)
        if let reserve {
            sample.backupAhead = reserve.ahead
            sample.target = reserve.plan.target
        }
        if let lastSegment {
            sample.segmentMS = lastSegment.timing.milliseconds
            sample.segmentTiming = lastSegment.timing.source
            sample.segmentStatus = lastSegment.status
            sample.segmentCode = lastSegment.code
            sample.segmentAge = max(0, now - lastSegment.completedAt)
        }
        if event == .errorLog || event == .failed || event == .failedToEnd {
            sample.errorCode = error ?? item?.errorLog()?.events.last?.errorStatusCode
        }
        if let entry = item?.accessLog()?.events.last {
            func kbps(_ bits: Double) -> Int? {
                bits.isFinite && bits > 0 && bits < 1e15 ? Int(bits / 1000) : nil
            }
            sample.observedKbps = kbps(entry.observedBitrate)
            sample.indicatedKbps = kbps(entry.indicatedBitrate)
            sample.dropped = entry.numberOfDroppedVideoFrames
            sample.stalls = entry.numberOfStalls
        }
        PlaybackDiagnostics.shared.write(sample)
    }

    private func checkClock() {
        let now = CACurrentMediaTime()
        guard viewIfLoaded?.window?.windowScene?.activationState == .foregroundActive,
              presentedViewController == nil, let item = player?.currentItem,
              transport == .playing || transport == .waiting else {
            cancelReserve()
            stall.reset()
            return
        }
        if now - lastHeartbeat >= (transport == .waiting || reserve != nil ? 2 : 15) {
            lastHeartbeat = now
            report(.heartbeat)
        }
        guard item.status == .readyToPlay, !isRecovering, pendingSeek == nil,
              !isPreviewClip, currentDuration - currentPosition > 3 else {
            cancelReserve()
            stall.reset()
            return
        }
        let original = player
        checkReserve(now: now, item: item)
        guard original === player else { return }
        if stall.blocked(at: now, position: currentPosition, ahead: contiguousBuffer, state: transport) {
            report(.blocked)
            guard frozenVideoWatchdog != nil, !recoveryGaveUp else { return }
            recover(at: currentPosition)
        }
    }

    // MARK: Preventing buffer depletion

    private func cancelReserve() {
        forecast.reset()
        guard let reserve else { return }
        report(.reserveCancelled)
        reserve.detach()
        self.reserve = nil
    }

    private func forwardBuffer(for item: AVPlayerItem) -> Double {
        guard !underMemoryPressure, (item.asset as? AVURLAsset)?.url.pathExtension.lowercased() == "m3u8" else { return 0 }
        if UserDefaults.standard.bool(forKey: "fixedPlayerBuffer") { return 25 }
        return recoveryAttempts.isEmpty ? 75 : 100
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        underMemoryPressure = true
        cancelReserve()
        player?.currentItem?.preferredForwardBufferDuration = 0
    }

    private func checkReserve(now: Double, item: AVPlayerItem) {
        guard let player, player.timeControlStatus == .playing, player.rate > 0,
              !player.isExternalPlaybackActive, !underMemoryPressure,
              !recoveryGaveUp, frozenVideoWatchdog != nil, let quality,
              quality.sources.indices.contains(sourceIndex),
              quality.sources[sourceIndex].pathExtension.lowercased() == "m3u8",
              UserDefaults.standard.object(forKey: "proactiveHLS") as? Bool ?? true else {
            cancelReserve()
            return
        }
        if reserve != nil {
            examineReserve()
            return
        }
        guard !item.isPlaybackBufferFull else { forecast.reset(); return }
        guard let plan = forecast.evaluate(now: now, position: currentPosition, ahead: contiguousBuffer,
                                          speed: Double(player.rate), duration: currentDuration) else { return }
        // A fresh connection to the same rendition keeps timestamps and track selection aligned.
        let candidate = StreamReserve(plan: plan, url: quality.sources[sourceIndex],
                                      source: sourceIndex, started: now)
        reserve = candidate
        report(.reserveStart)
        candidate.start(alongside: player) { [weak self, weak candidate] in
            DispatchQueue.main.async {
                guard let self, let candidate, self.reserve === candidate else { return }
                self.examineReserve()
            }
        }
    }

    private func examineReserve() {
        guard let candidate = reserve else { return }
        let position = currentPosition
        let plan = candidate.plan
        guard !isTornDown, !isRecovering, pendingSeek == nil,
              presentedViewController == nil,
              viewIfLoaded?.window?.windowScene?.activationState == .foregroundActive,
              let primary = player, primary.timeControlStatus == .playing, !primary.isExternalPlaybackActive,
              primary.currentItem?.status == .readyToPlay, sourceIndex == candidate.source,
              !candidate.failed, candidate.item.status != .failed, candidate.player.status != .failed,
              CACurrentMediaTime() - candidate.started < 35,
              plan.stillNeeded(position: position, ahead: contiguousBuffer, speed: Double(primary.rate))
        else { cancelReserve(); return }
        guard candidate.prepared, candidate.player.rate == 0, candidate.item.status == .readyToPlay,
              abs(candidate.item.duration.seconds - currentDuration) < 0.5,
              plan.canSwitch(position: plan.target, candidate: candidate.position, buffered: candidate.ahead)
        else { return }
        if !candidate.announced {
            candidate.announced = true
            report(.reserveReady)
        }
        guard plan.canSwitch(position: currentPosition, candidate: candidate.position, buffered: candidate.ahead)
        else { return }

        // Preserve the prefilled player. Moving its item to a different AVPlayer discards the preroll.
        let target = candidate.player
        let item = candidate.item
        let wasMuted = primary.isMuted
        let volume = primary.volume
        let rate = primary.rate
        guard rate > 0, primary.timeControlStatus == .playing else { cancelReserve(); return }
        report(.handoff)
        candidate.detach(promoting: true)
        reserve = nil
        forecast.reset()
        stall.reset()
        lastTickTime = nil
        loadedPercent = nil
        stopObserving(primary)
        primary.pause()
        item.externalMetadata = metadata()
        target.defaultRate = speed
        target.volume = volume
        target.allowsExternalPlayback = primary.allowsExternalPlayback
        item.preferredForwardBufferDuration = forwardBuffer(for: item)
        player = target
        target.isMuted = wasMuted
        observe(item)
        monitorPlayback()
        target.playImmediately(atRate: rate)
        frozenVideoWatchdog?.attach(to: item, recovering: false)
        primary.replaceCurrentItem(with: nil)
        loadArtwork(for: item)
        report(.handoffResult)
    }

    private func stopObserving(_ old: AVPlayer) {
        monitorTimer?.invalidate()
        monitorTimer = nil
        if let timeObserver { old.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        for token in diagnosticsObservers { NotificationCenter.default.removeObserver(token) }
        diagnosticsObservers.removeAll()
        metricsTask?.cancel()
        metricsTask = nil
        loadedObservation = nil
        transportObservation = nil
        statusObservation = nil
        frozenVideoWatchdog?.detach()
    }

    private func monitorSegments(_ item: AVPlayerItem) {
        metricsTask?.cancel()
        lastSegment = nil
        guard PlaybackDiagnostics.enabled, (item.asset as? AVURLAsset)?.url.pathExtension.lowercased() == "m3u8" else { return }
        let events = item.metrics(forType: AVMetricHLSMediaSegmentRequestEvent.self)
        metricsTask = Task { [weak self, weak item] in
            do {
                for try await event in events {
                    guard !Task.isCancelled, let self, let item, item === self.player?.currentItem else { return }
                    guard !event.isMapSegment, let request = event.mediaResourceRequestEvent else { continue }
                    let metrics = request.networkTransactionMetrics
                    let transaction = metrics?.transactionMetrics.last
                    let status = (transaction?.response as? HTTPURLResponse)?.statusCode
                    let error = (request.errorEvent?.error as NSError?)?.code
                    let timing = SegmentTiming(
                        cached: request.wasReadFromCache || transaction?.resourceFetchType == .localCache,
                        start: transaction?.requestStartDate, end: transaction?.responseEndDate,
                        task: metrics?.taskInterval.duration,
                        resource: request.responseEndTime.timeIntervalSince(request.requestStartTime))
                    self.lastSegment = SegmentSample(timing: timing, status: status, code: error,
                                                     completedAt: CACurrentMediaTime())
                    if error != nil || (status ?? 0) >= 400 || (timing.milliseconds ?? 0) >= 5000 {
                        self.report(.segmentWarning, error: error)
                    }
                }
            } catch {
                if !Task.isCancelled { self?.report(.metricsEnded, error: (error as NSError).code) }
            }
        }
    }

    // MARK: Frozen video

    private func recoverFrozenVideoIfNeeded(at time: Double) {
        guard let watchdog = frozenVideoWatchdog else { return }
        guard !isTornDown, !recoveryGaveUp, !isRecovering, !isPreviewClip, pendingSeek == nil,
              viewIfLoaded?.window?.windowScene?.activationState == .foregroundActive,
              let player, player.timeControlStatus == .playing, player.currentItem?.status == .readyToPlay else {
            watchdog.reset()
            return
        }
        guard let position = watchdog.frozenPosition(at: time) else { return }
        // Some encodes end the video slightly before the audio.
        guard currentDuration - time > 2, currentDuration - position > FrozenVideoWatchdog.threshold * Double(max(speed, 1)) + 2 else { return }

        report(.frozen)
        recover(at: position)
    }

    private func recover(at position: Double) {
        guard !isTornDown, !isRecovering, !recoveryGaveUp, let quality,
              transport == .playing || transport == .waiting,
              presentedViewController == nil, viewIfLoaded?.window?.windowScene?.activationState == .foregroundActive else { return }
        let now = CACurrentMediaTime()
        recoveryAttempts.removeAll { now - $0 >= Self.recoveryWindow }
        guard recoveryAttempts.count < Self.maximumRecoveries else {
            recoveryGaveUp = true
            report(.limit)
            showRecoveryLimit()
            return
        }

        recoveryAttempts.append(now)
        let next = recoveryAttempts.count > 1 ? (sourceIndex + 1) % quality.sources.count : sourceIndex
        report(.retry)
        play(quality, at: max(position, 0), source: next, recovering: true)
    }

    private func resumeAfterRecovery(_ item: AVPlayerItem) {
        guard let pendingSeek else {
            finishRecovery(item)
            return
        }
        player?.seek(to: CMTime(seconds: pendingSeek, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak item] _ in
            DispatchQueue.main.async {
                guard let item else { return }
                self?.finishRecovery(item)
            }
        }
    }

    private func finishRecovery(_ item: AVPlayerItem) {
        guard !isTornDown, isRecovering, item === player?.currentItem else { return }
        pendingSeek = nil
        isRecovering = false
        frozenVideoWatchdog?.reset()
        spinner.stopAnimating()
    }

    private func resetFrozenVideoRecovery() {
        isRecovering = false
        recoveryGaveUp = false
        recoveryAttempts.removeAll()
        cancelReserve()
        frozenVideoWatchdog?.detach()
    }

    private func showRecoveryLimit() {
        guard presentedViewController == nil else { return }
        let alert = UIAlertController(
            title: String(localized: "Не удалось восстановить видео"),
            message: String(localized: "Попробуйте выбрать другое качество в меню плеера."),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "OK", style: .cancel))
        present(alert, animated: true)
    }

    /// Adds the video that played since the last tick to «Итоги»; a jump or a pause adds nothing.
    private func countWatched(upTo time: Double) {
        defer { lastTickTime = time }
        guard let player, let last = lastTickTime, player.timeControlStatus == .playing, pendingSeek == nil, !isPreviewClip else { return }
        let played = time - last
        guard played > 0, played < 1.5 * Double(max(player.rate, 1)) else { return }
        let known = WatchStats.shared.titles[request.postId]
        WatchStats.shared.add(played, postId: request.postId, title: WatchStats.Title(
            name: request.title,
            kind: request.kind ?? .unknown,
            genres: request.genres ?? known?.genres ?? [],
            posterURL: request.posterURL,
            path: request.path ?? known?.path,
            countries: request.countries ?? known?.countries,
            year: request.year ?? known?.year
        ), dub: request.translator.name)
    }

    private func savedPosition() -> Double {
        guard let entry = WatchProgressStore.shared.entry(postId: request.postId, seasonId: request.seasonId, episodeId: request.episodeId),
              !entry.isFinished, entry.position > 15 else { return 0 }
        return max(entry.position - 3, 0)
    }

    /// A short video is only a premium preview when the selected stream or dub requires
    /// a subscription the account does not have. Real short episodes still keep progress.
    private var isPreviewClip: Bool {
        !AuthSession.shared.isPremium
            && (quality?.isPremium == true || request.translator.isPremium)
            && currentDuration > 0 && currentDuration < 180
    }

    private func recordProgress(force: Bool = false, finished: Bool = false) {
        let duration = currentDuration
        guard duration > 0, !isRecovering, pendingSeek == nil, !isPreviewClip else { return }
        let position = finished ? duration : currentPosition
        guard position > 0 else { return }
        lastLocalSave = Date()

        WatchProgressStore.shared.update(.init(
            postId: request.postId,
            translatorId: request.translator.id,
            seasonId: request.seasonId,
            episodeId: request.episodeId,
            position: position,
            duration: duration,
            updatedAt: Date()
        ), persistNow: force)
        // As far as «finished» goes for saved positions: the credits need not run out.
        if position >= duration * 0.92, !finishNoted {
            finishNoted = true
            AchievementTracker.shared.noteFinished(request)
        }
        AchievementTracker.shared.noteWatching()

        if force || Date().timeIntervalSince(lastRemoteSave) > 60 {
            lastRemoteSave = Date()
            let request = request
            remoteSaveTask = Task {
                await RezkaClient.shared.saveProgress(
                    postId: request.postId,
                    translatorId: request.translator.id,
                    seasonId: request.seasonId,
                    episodeId: request.episodeId,
                    position: position,
                    duration: duration
                )
            }
        }
    }

    // MARK: Episodes

    private func nextEpisode() -> Episode? {
        guard let seasonId = request.seasonId, let episodeId = request.episodeId else { return nil }
        let all = request.seasons.flatMap(\.episodes)
        guard let index = all.firstIndex(where: { $0.seasonId == seasonId && $0.id == episodeId }), index + 1 < all.count else { return nil }
        return all[index + 1]
    }

    private func playNext() {
        guard let next = nextEpisode() else { return }
        recordProgress(force: true)
        request.seasonId = next.seasonId
        request.episodeId = next.id
        player?.pause()
        load(startAt: nil)
    }

    // MARK: Metadata & errors

    private var episodeLabel: String? {
        guard let seasonId = request.seasonId, let episodeId = request.episodeId else { return nil }
        let season = request.seasons.first { $0.id == seasonId }
        let episode = season?.episodes.first { $0.id == episodeId }
        return [season?.title ?? String(localized: "Сезон \(seasonId)"), episode?.title ?? String(localized: "Серия \(episodeId)"), request.translator.name].joined(separator: " · ")
    }

    private func metadata() -> [AVMetadataItem] {
        var items = [metadataItem(.commonIdentifierTitle, request.title as NSString)]
        items.append(metadataItem(.iTunesMetadataTrackSubTitle, subtitleLine as NSString))
        return items
    }

    /// The episode and dub, then how much has loaded until all of it has.
    private var subtitleLine: String {
        [episodeLabel ?? request.translator.name, loadedLine].compactMap { $0 }.joined(separator: " · ")
    }

    private var loadedLine: String? {
        guard let loadedPercent, loadedPercent < 100 else { return nil }
        let share = (Double(loadedPercent) / 100).formatted(.percent)
        if request.episodeId != nil { return String(localized: "Серия загружена на \(share)") }
        return switch request.kind {
        case .cartoon: String(localized: "Мультфильм загружен на \(share)")
        case .anime: String(localized: "Аниме загружено на \(share)")
        default: String(localized: "Фильм загружен на \(share)")
        }
    }

    private func metadataItem(_ identifier: AVMetadataIdentifier, _ value: NSCopying & NSObjectProtocol) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = identifier
        item.value = value
        item.extendedLanguageTag = "und"
        return item.copy() as! AVMetadataItem
    }

    private func loadArtwork(for item: AVPlayerItem) {
        guard let url = request.posterURL else { return }
        Task { [weak self] in
            guard let (data, _) = try? await URLSession.shared.data(from: url), let self, item === player?.currentItem else { return }
            let artwork = metadataItem(.commonIdentifierArtwork, data as NSData)
            item.externalMetadata.append(artwork)
        }
    }

    private func showError(_ error: Error) {
        let alert = UIAlertController(title: String(localized: "Не удалось воспроизвести"), message: error.localizedDescription, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Закрыть"), style: .cancel) { [weak self] _ in
            self?.dismiss(animated: true)
        })
        present(alert, animated: true)
    }

    private func finish() {
        guard !isTornDown else { return }
        report(.close)
        isTornDown = true
        recordProgress(force: true)
        // Once the final position reaches the site, let "continue watching" refresh.
        let save = remoteSaveTask
        Task {
            await save?.value
            NotificationCenter.default.post(name: .watchHistoryChanged, object: nil)
        }
        loadTask?.cancel()
        subtitleTask?.cancel()
        cancelReserve()
        if let player { stopObserving(player) }
        player?.pause()
    }
}
