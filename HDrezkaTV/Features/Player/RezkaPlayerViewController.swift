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
final class RezkaPlayerViewController: AVPlayerViewController, AVPlayerViewControllerDelegate {
    private var request: PlaybackRequest
    private var stream: StreamInfo?
    private var quality: StreamQuality?
    private var subtitle: SubtitleTrack?
    private var cues: [SubtitleCue] = []
    /// Kept for the whole player session, across quality switches and episodes.
    private var speed: Float = 1

    private var forecast = BufferForecast()
    private var reserveReason: ReserveReason = .tracking
    private var health = StreamHealth()
    private var rewind = StallRewind()
    private var reserve: StreamReserve?
    private var pauseRepair: PausedRecovery?
    private var pausedResume = PausedResume()
    private var correctingResume = false
    private var streamRates = StreamRates()
    private var displayedRates = PlaybackRates()
    private var didEnd = false
    private var episodePlayback = EpisodePlayback()
    private var pauseStandby: StreamReserve?
    private var preparedDuringPause = false
    private var pausedPosition: Double?
    private var pauseStarts: [Double] = []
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
    private var displayedBufferSeconds: Int?
    private var loadTask: Task<Void, Never>?
    private var subtitleTask: Task<Void, Never>?
    private var remoteSaveTask: Task<Void, Never>?

    private var pendingSeek: Double?
    private var sourceIndex = 0
    private let fastStartup = UserDefaults.standard.object(forKey: "fastStartup") as? Bool ?? true
    private let showStreamRates = UserDefaults.standard.object(forKey: "showStreamRates") as? Bool ?? true
    private static var startupHosts = StartupHosts()
    private var startup: StartupRace?
    private var startupTimer: Task<Void, Never>?
    private var alternatePlayer: AVPlayer?
    private var alternateStatus: NSKeyValueObservation?
    private var lastLocalSave = Date.distantPast
    private var lastRemoteSave = Date()
    private var isTornDown = false
    /// Last tick counted towards viewing time.
    private var lastTickTime: Double?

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
        delegate = self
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
        // Only called when opening a title or changing episodes, never for a stream repair.
        episodePlayback = EpisodePlayback()
        cancelStartup()
        loadTask?.cancel()
        resetFrozenVideoRecovery()
        stall.reset()
        lastTickTime = nil
        displayedBufferSeconds = nil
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

    private func play(_ quality: StreamQuality, at position: Double, source: Int? = nil, recovering: Bool = false) {
        cancelStartup()
        clearPauseRepair()
        preparedDuringPause = false
        pausedPosition = nil
        cancelReserve()
        pausedResume.clear()
        correctingResume = false
        didEnd = false
        displayedRates = PlaybackRates()
        self.quality = quality
        if let source {
            sourceIndex = source
        } else if !fastStartup {
            sourceIndex = 0
        } else {
            let now = CACurrentMediaTime()
            let order = Self.startupHosts.order(quality.sources, at: now)
            startup = StartupRace(order: order, now: now)
            sourceIndex = order[0]
            scheduleStartupCheck()
        }
        isRecovering = recovering
        pendingSeek = position > (recovering ? 0 : 1) ? position : nil
        stall.reset()
        displayedBufferSeconds = nil
        lastTickTime = nil
        if recovering {
            showSubtitle(nil)
            spinner.startAnimating()
        }

        openSource(quality.sources[sourceIndex])
    }

    private func openSource(_ url: URL) {
        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = forwardBuffer(for: item)
        item.externalMetadata = metadata()
        frozenVideoWatchdog?.attach(to: item, recovering: isRecovering)
        observe(item)
        player?.replaceCurrentItem(with: item)
        // A later remote pause must win. Never call play() from a delayed seek callback.
        player?.play()
        report(.open)
        loadArtwork(for: item)
    }

    // MARK: Slow initial open

    private func scheduleStartupCheck() {
        startupTimer?.cancel()
        startupTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            self?.checkStartup()
        }
    }

    private func discardAlternate() {
        alternateStatus = nil
        alternatePlayer?.replaceCurrentItem(with: nil)
        alternatePlayer = nil
    }

    private func cancelStartup() {
        startupTimer?.cancel()
        startupTimer = nil
        startup = nil
        discardAlternate()
    }

    private func checkStartup() {
        guard !isTornDown, var race = startup, let quality, let primary = player,
              let item = primary.currentItem, sourceIndex == race.primary else { return }
        let now = CACurrentMediaTime()
        let sources = quality.sources
        let other = alternatePlayer?.currentItem
        func state(_ item: AVPlayerItem) -> StartupRace.State {
            switch item.status {
            case .readyToPlay: return .ready
            case .failed: return .failed
            default: return .pending
            }
        }
        let main = state(item)
        // The primary status observer owns its normal ready callback and any resume seek.
        if main == .ready { return }
        guard viewIfLoaded?.window?.windowScene?.activationState == .foregroundActive,
              presentedViewController == nil else { return }
        let running = primary.timeControlStatus != .paused && primary.rate > 0
        guard running || main == .failed else { return }
        let alternate = race.alternate
        let action = race.advance(at: now, main: main, other: other.map(state),
                                  canRace: !underMemoryPressure && !primary.isExternalPlaybackActive)
        if action == .discardAlternate {
            report(.startupAlternateFailed, error: (other?.error as NSError?)?.code)
        }
        startup = race
        switch action {
        case .wait, .accept: break
        case .parallel(let index):
            let backup = AVPlayer()
            backup.isMuted = true
            backup.allowsExternalPlayback = false
            let candidate = AVPlayerItem(url: sources[index])
            candidate.preferredForwardBufferDuration = 6
            alternatePlayer = backup
            alternateStatus = candidate.observe(\.status, options: [.new]) { [weak self, weak candidate] _, _ in
                DispatchQueue.main.async {
                    guard let self, let candidate, candidate === self.alternatePlayer?.currentItem else { return }
                    self.checkStartup()
                }
            }
            report(.startupParallel)
            backup.replaceCurrentItem(with: candidate)
            scheduleStartupCheck()
        case .discardAlternate:
            if let alternate { Self.startupHosts.note(sources[alternate], slow: true, at: now) }
            discardAlternate()
            checkStartup()
        case .replace(let index):
            Self.startupHosts.note(sources[sourceIndex], slow: true, at: now)
            report(.startupFallback)
            sourceIndex = index
            openSource(sources[index])
            scheduleStartupCheck()
        case .promote:
            guard let target = alternatePlayer, let other, let alternate else { return }
            Self.startupHosts.note(sources[sourceIndex], slow: true, at: now)
            Self.startupHosts.note(sources[alternate], slow: false, at: now)
            report(.startupAlternateReady)
            // Adopt the actual prepared player. Reopening its URL would throw away the work.
            alternatePlayer = nil
            cancelStartup()
            stopObserving(primary)
            primary.pause()
            primary.replaceCurrentItem(with: nil)
            sourceIndex = alternate
            target.defaultRate = speed
            target.volume = primary.volume
            target.isMuted = primary.isMuted
            target.allowsExternalPlayback = primary.allowsExternalPlayback
            other.preferredForwardBufferDuration = forwardBuffer(for: other)
            other.externalMetadata = metadata()
            player = target
            frozenVideoWatchdog?.attach(to: other, recovering: false)
            observe(other)
            monitorPlayback()
            loadArtwork(for: other)
            statusChanged(other)
            target.play()
        case .exhausted:
            report(.startupExhausted, error: (item.error as NSError?)?.code)
            Self.startupHosts.note(sources[sourceIndex], slow: true, at: now)
            cancelStartup()
            primary.pause()
            primary.replaceCurrentItem(with: nil)
            spinner.stopAnimating()
            showError(item.error ?? URLError(.timedOut))
        }
    }

    private func observe(_ item: AVPlayerItem) {
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            DispatchQueue.main.async { self?.statusChanged(item) }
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
            if startup != nil, let quality {
                Self.startupHosts.note(quality.sources[sourceIndex], slow: false, at: CACurrentMediaTime())
                cancelStartup()
            }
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
            if startup != nil {
                checkStartup()
                return
            }
            // AVPlayer also pauses automatically on initial load failure. Preserve the
            // normal source fallback unless a pause was observed on a ready item.
            if pauseRepair != nil { return }
            if transport == .paused, pausedPosition != nil {
                failedWhilePaused(item)
                return
            }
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

    // Sample at the existing wall-clock tick even on pause. The playhead can
    // advance without a range notification, and the buffer can grow at rate zero.
    private func updateBufferLabel() {
        guard !isTornDown, let item = player?.currentItem else { return }
        let position = item.currentTime().seconds
        let valid = item.status == .readyToPlay && position.isFinite && pendingSeek == nil &&
            !isRecovering && pauseRepair == nil
        let seconds = valid ? PlaybackInfo.seconds(bufferAhead(at: position)) : nil
        let log = valid && showStreamRates ? item.accessLog()?.events.last : nil
        let rates = !showStreamRates || !valid ? PlaybackRates() : streamRates.display(video: log?.averageVideoBitrate ?? 0, audio: log?.averageAudioBitrate ?? 0,
                                        indicated: log?.indicatedBitrate ?? 0, observed: log?.observedBitrate ?? 0,
                                        bytes: log?.numberOfBytesTransferred ?? 0,
                                        mediaDuration: log?.segmentsDownloadedDuration ?? 0)
        guard seconds != displayedBufferSeconds || rates != displayedRates else { return }
        displayedBufferSeconds = seconds
        displayedRates = rates
        var items = item.externalMetadata.filter { $0.identifier != .iTunesMetadataTrackSubTitle }
        if let subtitle = playbackSubtitle { items.append(subtitle) }
        item.externalMetadata = items
    }

    private func itemDidFinish() {
        report(.end)
        guard !isPreviewClip else {
            // A premium-quality teaser ended: keep the episode unwatched and stay on it.
            dismiss(animated: true)
            return
        }
        recordProgress(force: true, finished: true)
        didEnd = true
        switch episodePlayback.endAction(hasNext: nextEpisode() != nil) {
        case .advance:
            playNext()
        case .returnToPage:
            // Dismiss only the modal player (and any controls), keeping the caller's navigation stack.
            presentingViewController?.dismiss(animated: true)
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
            let enabled = episodePlayback.autoplayNext
            let choices = [true, false].map { value in
                UIAction(title: value ? String(localized: "Включён") : String(localized: "Выключен"),
                         state: value == enabled ? .on : .off) { [weak self] _ in
                    self?.episodePlayback.autoplayNext = value
                    self?.rebuildMenus()
                }
            }
            items.append(UIMenu(title: String(localized: "Автопереход к следующей серии"),
                                image: UIImage(systemName: enabled ? "play.square.stack.fill" : "play.square.stack"),
                                options: .singleSelection, children: choices))
            items.append(UIAction(title: String(localized: "Следующая серия"), image: UIImage(systemName: "forward.end")) { [weak self] _ in
                self?.playNext()
            })
        }

        transportBarCustomMenuItems = items
    }

    private func switchQuality(_ option: StreamQuality) {
        guard option != quality else { return }
        QualityPreference.current = option.label
        let position = pendingSeek ?? pausedResume.target ?? currentPosition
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
        correctPausedResumeIfNeeded()
        correctRewindIfNeeded()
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
                self.correctPausedResumeIfNeeded()
                if state != .playing {
                    if state == .paused {
                        if player.timeControlStatus == .paused, player.currentItem?.status == .readyToPlay {
                            self.pausedPosition = self.currentPosition
                        }
                        self.rewind.clear()
                        self.health = StreamHealth()
                    }
                    self.frozenVideoWatchdog?.reset()
                    self.cancelReserve(.notPlaying)
                }
                self.stall.reset()
                self.report(.transport)
                if player.timeControlStatus == .playing {
                    self.preparedDuringPause = false
                    self.pausedPosition = nil
                }
                if self.pauseRepair != nil { self.checkPauseRepair() }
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
                    let now = CACurrentMediaTime()
                    var code = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError)?.code
                    if event == .errorLog {
                        code = item.errorLog()?.events.last?.errorStatusCode
                        self.health.noteError(code, at: now)
                    } else if event == .stalled, self.transport != .paused,
                              self.frozenVideoWatchdog != nil, !self.isRecovering, self.pendingSeek == nil,
                              (item.asset as? AVURLAsset)?.url.pathExtension.lowercased() == "m3u8",
                              self.health.timedOut(at: now) || (self.health.age(at: now) ?? 0) >= 20 {
                        self.rewind.stalled(at: now, position: self.currentPosition, ahead: self.contiguousBuffer)
                    } else if event == .seek {
                        self.rewind.jump(at: now, to: self.currentPosition)
                        self.health = StreamHealth()
                        self.cancelReserve(.seeking)
                        self.stall.reset()
                        self.frozenVideoWatchdog?.reset()
                    }
                    if event == .seek {
                        self.correctPausedResumeIfNeeded()
                        self.updateBufferLabel()
                    }
                    self.report(event, error: code)
                    if event == .failedToEnd {
                        self.failedWhilePaused(item)
                    } else if event == .seek, let repair = self.pauseRepair,
                              !repair.matches(self.currentPosition) {
                        self.clearPauseRepair()
                    }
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

    private var contiguousBuffer: Double { bufferAhead(at: currentPosition) }

    private func bufferAhead(at position: Double) -> Double {
        let ranges = player?.currentItem?.loadedTimeRanges.map {
            ($0.timeRangeValue.start.seconds, $0.timeRangeValue.end.seconds)
        } ?? []
        return PlaybackSample.bufferAhead(position, ranges: ranges)
    }

    private func report(_ event: PlaybackSample.Event, error: Int? = nil, target: Double? = nil) {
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
        if let startup {
            sample.startupSeconds = now - startup.started
            sample.alternateSource = startup.alternate
        }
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
        sample.full = item?.isPlaybackBufferFull
        sample.successAge = health.age(at: now)
        sample.timeoutAge = health.timeout.map { max(0, now - $0) }
        sample.reserveReason = reserveReason
        sample.target = target
        if let reserve = pauseStandby ?? reserve {
            sample.backupAhead = reserve.ahead
            if reserve.position.isFinite { sample.backupPosition = reserve.position }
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
        if startup != nil { checkStartup() }
        updateBufferLabel()
        let now = CACurrentMediaTime()
        if pauseRepair != nil {
            checkPauseRepair()
            if pauseRepair != nil { return }
        }
        guard viewIfLoaded?.window?.windowScene?.activationState == .foregroundActive,
              presentedViewController == nil, let original = player, let item = original.currentItem,
              transport == .playing || transport == .waiting else {
            rewind.clear()
            cancelReserve(.inactive)
            stall.reset()
            return
        }
        checkReserve(now: now, player: original, item: item)
        guard original === player else { return }
        let risk = health.timedOut(at: now) || ((health.age(at: now) ?? 0) > 20 && contiguousBuffer < 45)
        if now - lastHeartbeat >= (transport == .waiting || reserve != nil || risk ? 2 : 15) {
            lastHeartbeat = now
            report(.heartbeat)
        }
        guard item.status == .readyToPlay, !isRecovering, pendingSeek == nil,
              !isPreviewClip, currentDuration - currentPosition > 3 else {
            stall.reset()
            return
        }
        if stall.blocked(at: now, position: currentPosition, ahead: contiguousBuffer, state: transport) {
            report(.blocked)
            guard frozenVideoWatchdog != nil, !recoveryGaveUp else { return }
            recover(at: currentPosition)
        }
    }

    // Called before the user's seek. In particular, allow an intentional return to zero.
    func playerViewController(_ playerViewController: AVPlayerViewController,
                              timeToSeekAfterUserNavigatedFrom oldTime: CMTime, to targetTime: CMTime) -> CMTime {
        pausedResume.clear()
        return targetTime
    }

    private func correctPausedResumeIfNeeded() {
        guard pausedResume.target != nil, let player, player.rate > 0,
              player.timeControlStatus != .paused, let item = player.currentItem,
              item.status == .readyToPlay, !player.isExternalPlaybackActive,
              let target = pausedResume.correction(position: item.currentTime().seconds,
                                                   playing: player.timeControlStatus == .playing) else { return }
        correctingResume = true
        report(.pauseCorrection, target: target)
        // A second Pause while seeking must never be undone by the completion handler.
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak item] _ in
            DispatchQueue.main.async {
                guard let self, let item, self.player?.currentItem === item else { return }
                self.correctingResume = false
            }
        }
    }

    // AVKit sends this only for user navigation. Never undo a skip or scrub.
    func playerViewController(_ playerViewController: AVPlayerViewController,
                              willResumePlaybackAfterUserNavigatedFrom oldTime: CMTime, to targetTime: CMTime) {
        pausedResume.clear()
        clearPauseRepair()
        pausedPosition = nil
        rewind.userNavigated(at: CACurrentMediaTime())
        health = StreamHealth()
        cancelReserve(.userNavigation)
    }

    private func correctRewindIfNeeded() {
        guard rewind.needsCheck, !isTornDown, !isRecovering, pendingSeek == nil,
              !isPreviewClip, !recoveryGaveUp, frozenVideoWatchdog != nil,
              let player, player.timeControlStatus == .playing, !player.isExternalPlaybackActive,
              player.currentItem?.status == .readyToPlay, presentedViewController == nil,
              viewIfLoaded?.window?.windowScene?.activationState == .foregroundActive else { return }
        let position = currentPosition
        guard let target = rewind.correction(at: CACurrentMediaTime(), position: position,
                                             ahead: bufferAhead(at: position)) else { return }
        report(.rewindCorrection, target: target)
        // The target is already buffered. No reload or play() in a completion callback.
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
    }

    // MARK: Terminal failure while paused

    private func clearPauseRepair() {
        if pauseRepair != nil { report(.pauseCancelled) }
        pauseStandby?.detach()
        pauseStandby = nil
        pauseRepair = nil
    }

    private func failedWhilePaused(_ item: AVPlayerItem) {
        guard !isTornDown, pauseRepair == nil, transport == .paused,
              frozenVideoWatchdog != nil, !recoveryGaveUp, !isRecovering,
              pendingSeek == nil, item === player?.currentItem, !isPreviewClip,
              let quality, quality.sources.indices.contains(sourceIndex),
              quality.sources[sourceIndex].pathExtension.lowercased() == "m3u8",
              let position = item.status == .failed ? pausedPosition : player?.currentTime().seconds,
              position.isFinite, position >= 0,
              currentDuration == 0 || currentDuration - position > 3 else { return }
        let now = CACurrentMediaTime()
        cancelReserve(.notPlaying)
        pauseRepair = PausedRecovery(position: position, duration: currentDuration, started: now)
        pauseStarts.removeAll { now - $0 >= Self.recoveryWindow }
        guard !preparedDuringPause, pauseStarts.count < Self.maximumRecoveries,
              !underMemoryPressure, player?.isExternalPlaybackActive == false,
              viewIfLoaded?.window?.windowScene?.activationState == .foregroundActive,
              UserDefaults.standard.object(forKey: "proactiveHLS") as? Bool ?? true else {
            report(.pauseDeferred, target: position)
            return
        }
        preparedDuringPause = true
        pauseStarts.append(now)
        let plan = BufferForecast.Plan(edge: position, target: position, rate: Double(speed))
        let standby = StreamReserve(plan: plan, url: quality.sources[sourceIndex],
                                    source: sourceIndex, started: now)
        pauseStandby = standby
        report(.pausePrepare)
        standby.prime()
    }

    /// Re-read transport on the main thread. A delayed completion never owns play intent.
    private func checkPauseRepair() {
        guard var repair = pauseRepair, !isTornDown, let primary = player,
              let item = primary.currentItem else { clearPauseRepair(); return }
        let position = item.status == .failed ? repair.position : primary.currentTime().seconds
        guard position.isFinite, !primary.isExternalPlaybackActive else { clearPauseRepair(); return }
        guard viewIfLoaded?.window?.windowScene?.activationState == .foregroundActive else {
            deferPauseRepair()
            return
        }
        if underMemoryPressure { deferPauseRepair() }
        guard presentedViewController == nil else {
            if CACurrentMediaTime() - repair.started > 20 { deferPauseRepair() }
            return
        }
        let status: PausedRecovery.Candidate
        if let standby = pauseStandby, !standby.failed, standby.item.status != .failed,
           standby.player.status != .failed, standby.source == sourceIndex {
            let ready = standby.prepared && standby.player.rate == 0 &&
                standby.item.status == .readyToPlay && standby.player.status == .readyToPlay &&
                repair.usable(position: standby.position, duration: standby.item.duration.seconds,
                              ahead: standby.ahead)
            status = ready ? .ready : .preparing
        } else {
            status = .failed
        }
        let action = repair.action(at: CACurrentMediaTime(), current: position, state: transport,
                                   rate: Double(primary.rate), candidate: status)
        pauseRepair = repair
        switch action {
        case .wait: break
        case .discard: clearPauseRepair()
        case .deferUntilPlay: deferPauseRepair()
        case .reload:
            guard primary.timeControlStatus != .paused, primary.rate > 0 else { return }
            report(.pauseReload, target: repair.position)
            pauseRepair = nil
            pauseStandby?.detach()
            pauseStandby = nil
            recover(at: repair.position)
        case .replacePaused, .replacePlaying:
            guard let standby = pauseStandby else { return }
            let paused = action == .replacePaused
            guard paused ? (primary.timeControlStatus == .paused && primary.rate == 0)
                         : (primary.timeControlStatus != .paused && primary.rate > 0) else { return }
            let rate = primary.rate
            pauseRepair = nil
            pauseStandby = nil
            promote(standby, replacing: primary, rate: paused ? nil : rate)
            report(paused ? .pausePrepared : .pauseResume, target: repair.position)
        }
    }

    private func deferPauseRepair() {
        guard let standby = pauseStandby else { return }
        report(.pauseDeferred)
        standby.detach()
        pauseStandby = nil
    }

    // MARK: Preventing buffer depletion

    private func cancelReserve(_ reason: ReserveReason = .changed) {
        reserveReason = reason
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
        if alternatePlayer != nil {
            startup?.alternate = nil
            discardAlternate()
        }
        deferPauseRepair()
        cancelReserve(.memory)
        player?.currentItem?.preferredForwardBufferDuration = 0
    }

    private func reserveBlock(_ player: AVPlayer, item: AVPlayerItem) -> ReserveReason? {
        if item.status != .readyToPlay { return .notReady }
        if isRecovering { return .recovering }
        if pendingSeek != nil { return .seeking }
        if isPreviewClip { return .preview }
        if currentDuration - currentPosition <= 3 { return .nearEnd }
        if player.timeControlStatus != .playing || player.rate <= 0 { return .notPlaying }
        if player.isExternalPlaybackActive { return .external }
        if underMemoryPressure { return .memory }
        if recoveryGaveUp { return .limit }
        guard frozenVideoWatchdog != nil,
              UserDefaults.standard.object(forKey: "proactiveHLS") as? Bool ?? true else { return .disabled }
        guard let quality, quality.sources.indices.contains(sourceIndex) else { return .unavailable }
        if quality.sources[sourceIndex].pathExtension.lowercased() != "m3u8" { return .notHLS }
        return nil
    }

    private func checkReserve(now: Double, player: AVPlayer, item: AVPlayerItem) {
        if let reason = reserveBlock(player, item: item) {
            cancelReserve(reason)
            return
        }
        if reserve != nil {
            examineReserve()
            return
        }
        let position = currentPosition
        let plan = forecast.evaluate(now: now, position: position, ahead: bufferAhead(at: position),
                                     speed: Double(player.rate), duration: currentDuration,
                                     health: health, full: item.isPlaybackBufferFull)
        reserveReason = forecast.reason
        guard let plan, let quality else { return }
        let candidate = StreamReserve(plan: plan, url: quality.sources[sourceIndex],
                                      source: sourceIndex, started: now)
        reserve = candidate
        report(.reserveStart)
        reserveReason = .preparing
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
        guard !isTornDown, presentedViewController == nil,
              viewIfLoaded?.window?.windowScene?.activationState == .foregroundActive,
              let primary = player, let current = primary.currentItem else { cancelReserve(.inactive); return }
        if let reason = reserveBlock(primary, item: current) { cancelReserve(reason); return }
        guard !candidate.failed, candidate.item.status != .failed, candidate.player.status != .failed
        else { cancelReserve(.failed); return }
        guard CACurrentMediaTime() - candidate.started < 45 else { cancelReserve(.expired); return }
        let ahead = bufferAhead(at: position)
        guard sourceIndex == candidate.source,
              plan.stillNeeded(position: position, ahead: ahead, speed: Double(primary.rate))
        else {
            if position + ahead > plan.edge + 0.35 { cancelReserve(.refilled) }
            else if position > plan.target + 0.25 { cancelReserve(.missed) }
            else { cancelReserve(.changed) }
            return
        }
        guard candidate.prepared, candidate.player.rate == 0, candidate.item.status == .readyToPlay
        else { reserveReason = .preparing; return }
        guard abs(candidate.item.duration.seconds - currentDuration) < 0.5,
              abs(candidate.position - plan.target) <= 0.09
        else { reserveReason = .misaligned; return }
        guard plan.canSwitch(position: plan.target, candidate: candidate.position, buffered: candidate.ahead)
        else { reserveReason = .insufficient; return }
        reserveReason = .ready
        if !candidate.announced {
            candidate.announced = true
            report(.reserveReady)
        }
        guard plan.canSwitch(position: currentPosition, candidate: candidate.position, buffered: candidate.ahead)
        else { return }

        let rate = primary.rate
        guard rate > 0, primary.timeControlStatus == .playing else { cancelReserve(); return }
        report(.handoff)
        reserve = nil
        promote(candidate, replacing: primary, rate: rate)
        report(.handoffResult)
    }

    // Preserve the prefilled player. A nil rate keeps the replacement on pause.
    private func promote(_ candidate: StreamReserve, replacing primary: AVPlayer, rate: Float?) {
        let target = candidate.player
        let item = candidate.item
        let wasMuted = primary.isMuted
        let volume = primary.volume
        candidate.detach(promoting: true)
        forecast.reset()
        stall.reset()
        lastTickTime = nil
        pausedResume.clear()
        if rate == nil { pausedResume.arm(at: candidate.plan.target) }
        displayedRates = PlaybackRates()
        displayedBufferSeconds = PlaybackInfo.seconds(candidate.ahead)
        stopObserving(primary)
        primary.pause()
        item.externalMetadata = metadata()
        target.defaultRate = speed
        target.volume = volume
        target.allowsExternalPlayback = primary.allowsExternalPlayback
        item.preferredForwardBufferDuration = forwardBuffer(for: item)
        player = target
        pausedPosition = rate == nil ? candidate.plan.target : nil
        if rate == nil { target.pause() }
        target.isMuted = wasMuted
        observe(item)
        monitorPlayback()
        if let rate {
            preparedDuringPause = false
            target.playImmediately(atRate: rate)
        }
        frozenVideoWatchdog?.attach(to: item, recovering: false)
        primary.replaceCurrentItem(with: nil)
        loadArtwork(for: item)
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
        transportObservation = nil
        statusObservation = nil
        frozenVideoWatchdog?.detach()
    }

    private func monitorSegments(_ item: AVPlayerItem) {
        metricsTask?.cancel()
        lastSegment = nil
        streamRates = StreamRates()
        health = StreamHealth()
        rewind = StallRewind()
        reserveReason = .tracking
        // The player needs request health even when writing the local journal is disabled.
        guard (item.asset as? AVURLAsset)?.url.pathExtension.lowercased() == "m3u8" else { return }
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
                    self.health.noteSegment(status: status, error: error, at: CACurrentMediaTime())
                    guard self.showStreamRates || PlaybackDiagnostics.enabled else { continue }
                    let timing = SegmentTiming(
                        cached: request.wasReadFromCache || transaction?.resourceFetchType == .localCache,
                        start: transaction?.requestStartDate, end: transaction?.responseEndDate,
                        task: metrics?.taskInterval.duration,
                        resource: request.responseEndTime.timeIntervalSince(request.requestStartTime))
                    if self.showStreamRates, error == nil, let status, (200...299).contains(status), let transaction,
                       event.mediaType == .muxed || event.mediaType == .video {
                        self.streamRates.record(bytes: transaction.countOfResponseBodyBytesReceived,
                                                duration: event.segmentDuration, milliseconds: timing.milliseconds)
                    }
                    guard PlaybackDiagnostics.enabled else { continue }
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
        clearPauseRepair()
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
              entry.canResume else { return 0 }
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
        let progress = WatchProgressStore.shared
        defer {
            if force, let completed = progress.finishPlayback(), completed.isFinished {
                AchievementTracker.shared.noteFinished(request)
            }
        }
        let duration = currentDuration
        guard duration > 0, !didEnd, !correctingResume, !isRecovering, pendingSeek == nil, !isPreviewClip else { return }
        let position = finished ? duration : currentPosition
        if pausedResume.target != nil && position <= 1 { return }
        guard position > 0 else { return }
        lastLocalSave = Date()

        let entry = WatchProgressStore.Entry(
            postId: request.postId,
            translatorId: request.translator.id,
            seasonId: request.seasonId,
            episodeId: request.episodeId,
            position: position,
            duration: duration,
            updatedAt: Date()
        )
        progress.saveCheckpoint(entry)
        AchievementTracker.shared.noteWatching()

        if force || Date().timeIntervalSince(lastRemoteSave) > 60 {
            lastRemoteSave = Date()
            let request = request
            let previous = remoteSaveTask
            remoteSaveTask = Task {
                await previous?.value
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
        // The previous item's final tick must not become the next episode's resume point.
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        stream = nil
        quality = nil
        request.seasonId = next.seasonId
        request.episodeId = next.id
        load(startAt: nil)
    }

    // MARK: Metadata & errors

    private var playbackSubtitle: AVMetadataItem? {
        guard let line = PlaybackInfo.line(season: request.seasonId, episode: request.episodeId,
                                           seconds: displayedBufferSeconds, rates: displayedRates) else { return nil }
        return metadataItem(.iTunesMetadataTrackSubTitle, line as NSString)
    }

    private func metadata() -> [AVMetadataItem] {
        var items = [metadataItem(.commonIdentifierTitle, request.title as NSString)]
        if let subtitle = playbackSubtitle { items.append(subtitle) }
        return items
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
        cancelStartup()
        recordProgress(force: true)
        // Hide finished movies immediately, even if the site's history is slow or offline.
        NotificationCenter.default.post(name: .localProgressChanged, object: nil)
        // Once the final position reaches the site, let "continue watching" refresh.
        let save = remoteSaveTask
        Task {
            await save?.value
            NotificationCenter.default.post(name: .watchHistoryChanged, object: nil)
        }
        loadTask?.cancel()
        subtitleTask?.cancel()
        clearPauseRepair()
        cancelReserve()
        if let player { stopObserving(player) }
        player?.pause()
    }
}
