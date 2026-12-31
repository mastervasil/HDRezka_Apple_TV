import AVKit
import QuartzCore
import UIKit

struct PlaybackRequest {
    let postId: String
    let title: String
    let posterURL: URL?
    let favs: String
    /// The dub that plays; the player changes it when another is picked there.
    var translator: Translator
    /// Every dub of the title, for the player's own menu.
    var translators: [Translator] = []
    /// All seasons for this translator; used for "next episode".
    var seasons: [Season]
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
    private static var root: UIViewController? {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        return (windows.first { $0.isKeyWindow } ?? windows.first)?.rootViewController
    }

    /// Whether the player, a sheet or an alert is open over the app.
    @MainActor
    static var isCovered: Bool { root?.presentedViewController != nil }

    @MainActor
    static var currentPlayer: RezkaPlayerViewController? {
        var cursor = root
        var found: RezkaPlayerViewController?
        while let current = cursor {
            if let playerVC = current as? RezkaPlayerViewController { found = playerVC }
            cursor = current.presentedViewController
        }
        return found
    }

    @MainActor
    static func present(_ request: PlaybackRequest) {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        guard var top = (windows.first { $0.isKeyWindow } ?? windows.first)?.rootViewController else { return }
        while let presented = top.presentedViewController {
            // Pressed twice before the player came up: a second one over it would play on its own.
            if presented is RezkaPlayerViewController { return }
            top = presented
        }
        top.present(RezkaPlayerViewController(request: request), animated: true)
    }
}

/// Full-screen player: system transport bar plus quality/subtitle menus and a WebVTT overlay
/// (HDrezka serves subtitles as separate files that AVPlayer cannot attach to an MP4 by itself).
final class RezkaPlayerViewController: AVPlayerViewController, AVPlayerViewControllerDelegate {
    private let playbackSession = UUID()
    private var request: PlaybackRequest
    private var stream: StreamInfo?
    private var quality: StreamQuality?
    private var subtitle: SubtitleTrack?
    private var cues: [SubtitleCue] = []
    private var secondSubtitle: SubtitleTrack?
    private var secondCues: [SubtitleCue] = []
    private var subtitleTracks: [SubtitleTrack] = []
    private var subtitlesByDub: [Translator: [SubtitleTrack]] = [:]
    private var cuesByFile: [URL: Task<[SubtitleCue]?, Never>] = [:]
    private var linesByFile: [URL: Int] = [:]
    private var unreadFiles: Set<URL> = []
    private var dubsBehind: Set<Translator> = []
    private var isLookingForSubtitles = false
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
    private let fastStartup = UserDefaults.standard.object(forKey: "fastStartup") as? Bool ?? true
    private let showStreamRates = UserDefaults.standard.object(forKey: "showStreamRates") as? Bool ?? true
    private let relay = HLSRelay()
    private var relayCheck: Task<Void, Never>?
    private var lastRelayCheck = -Double.infinity
    private var relayUnavailable = false
    private var fallbackRecovery = FallbackRecovery()
    private var requestedHLS = false
    private let relayEnabled = UserDefaults.standard.object(forKey: "hlsSegmentRepair") as? Bool ?? true
    private var relayActive = false
    private var relaySpeed: Double?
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
    private var underrun = UnderrunRecovery()
    private var delivery = DeliveryTrend()
    private var hasPlayed = false
    private var upstream: (bytes: Int, duration: Int, first: Int?, elapsed: Int, reused: Bool?, generation: Int)?
    private var forceDirect = false
    private var waitingForFrame: (since: Double, serial: UInt64)?
    private var offerLowerQuality = false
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

    private let subtitleView = SubtitleView()
    private let topSubtitleView = SubtitleView()
    private let spinner = UIActivityIndicatorView(style: .large)

    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var transportObservation: NSKeyValueObservation?
    private var statusObservation: NSKeyValueObservation?
    private var displayedBufferSeconds: Int?
    private var loadTask: Task<Void, Never>?
    private var subtitleTask: Task<Void, Never>?
    private var secondSubtitleTask: Task<Void, Never>?
    private var moreSubtitlesTask: Task<Void, Never>?
    private var translatorTask: Task<Void, Never>?
    private var remoteSaveTask: Task<Void, Never>?
    private var errorTask: Task<Void, Never>?
    /// The dub the player was opened with: the title's page hears of another one when it closes.
    private let openedWith: Translator
    /// Dubs found to lack the episode that plays, by id; greyed out in the menu.
    private var translatorsWithoutEpisode: Set<String> = []
    /// The place the current load was asked for; nil resumes from the saved position.
    private var loadStart: Double?

    private var pendingSeek: Double?
    /// False while the next episode loads: the video on screen is still the last one's then, and its
    /// time must not be saved as the new one's.
    private var playsRequested = false
    /// Where the subtitles sit: fixed at `-bottomMargin` in Auto Layout and translated via `CABasicAnimation`
    /// on `transform.translation.y`, which animates smoothly even when AVKit calls delegate methods with
    /// `UIView.areAnimationsEnabled == false`.
    private var transportBarVisible = false
    private var subtitlesLifted = false
    private var cachedControlsInset: Double?
    private var subtitleTargetY: CGFloat = 0
    private var subtitleLowerTask: Task<Void, Never>?
    private var subtitlePreLiftTask: Task<Void, Never>?
    private var bufferedSeek = BufferedSeekRecovery()
    private var userRestart = false
    private var sourceIndex = 0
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
        self.openedWith = request.translator
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        WatchProgressStore.shared.beginPlayback(playbackSession)
        delegate = self
        videoGravity = .resizeAspect
        appliesPreferredDisplayCriteriaAutomatically = true
        player = AVPlayer()
        player?.automaticallyWaitsToMinimizeStalling = true
        // The "Скорость" menu replaces the system speed control so all options sit side by side.
        speeds = []
        setUpOverlay()
        monitorPlayback()
        if relayEnabled { relay.start() }
        load(startAt: request.startPosition, initial: true)
        AchievementTracker.shared.noteStart()
    }

    // A Back press can follow AVKit's own transition instead of UIKit's modal path.
    func playerViewControllerWillBeginDismissalTransition(_ playerViewController: AVPlayerViewController) {
        captureProgress()
    }

    func playerViewControllerDidEndDismissalTransition(_ playerViewController: AVPlayerViewController) {
        finish()
    }

    override func viewWillDisappear(_ animated: Bool) {
        captureProgress()
        super.viewWillDisappear(animated)
        if isBeingDismissed || presentingViewController == nil { finish() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if presentingViewController == nil { finish() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if let inset = currentControlsBottomInset {
            cachedControlsInset = inset
        }
        guard subtitlesLifted else { return }
        // Run outside AVKit's layout pass (which may disable UIView animations).
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isTornDown, self.subtitlesLifted else { return }
            self.setSubtitlesLifted(true, duration: 0.22)
        }
    }

    private static func subtitleRemotePress(for type: UIPress.PressType) -> SubtitlePlacement.RemotePress {
        switch type {
        case .select: .select
        case .playPause: .playPause
        case .upArrow, .downArrow, .leftArrow, .rightArrow: .arrow
        default: .other
        }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let wasPaused = player?.timeControlStatus == .paused || (player?.rate ?? 0) == 0
        super.pressesBegan(presses, with: event)
        guard !isTornDown, !transportBarVisible, presentedViewController == nil else { return }
        let revealsBar = presses.contains {
            SubtitlePlacement.shouldPreLiftOnPress(Self.subtitleRemotePress(for: $0.type), isPaused: wasPaused)
        }
        guard revealsBar else { return }
        subtitleLowerTask?.cancel()
        subtitleLowerTask = nil
        setSubtitlesLifted(true)
        subtitlePreLiftTask?.cancel()
        subtitlePreLiftTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            guard let self, !self.isTornDown, !self.transportBarVisible else { return }
            self.setSubtitlesLifted(false)
        }
    }

    // MARK: Loading

    private func load(startAt: Double?, initial: Bool = false) {
        // Only called when opening a title or changing episodes, never for a stream repair.
        episodePlayback = EpisodePlayback()
        userRestart = false
        playsRequested = false
        cancelStartup()
        trimRelay()
        loadStart = startAt
        errorTask?.cancel()
        loadTask?.cancel()
        translatorTask?.cancel()
        translatorsWithoutEpisode = []
        resetSubtitlesForNewItem()
        resetFrozenVideoRecovery()
        stall.reset()
        lastTickTime = nil
        displayedBufferSeconds = nil
        spinner.startAnimating()
        rebuildMenus()

        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let format = StreamFormat.current
                let stream = try await RezkaClient.shared.stream(
                    postId: request.postId,
                    translator: request.translator,
                    seasonId: request.seasonId,
                    episodeId: request.episodeId,
                    favs: request.favs,
                    format: format
                )
                try Task.checkCancellation()
                guard let quality = QualityPreference.pick(from: stream.qualities, allowPremium: AuthSession.shared.isPremium) else {
                    throw RezkaError.noStreams
                }
                self.stream = stream
                requestedHLS = format == .hls
                fallbackRecovery = FallbackRecovery()
                let position = startAt ?? savedPosition()
                play(quality, at: position)
                if initial {
                    report(startAt == 0 ? .menuRestart : position > 0 ? .menuResume : .menuNoPosition,
                           target: position)
                }
                showSubtitles(of: stream)
                rebuildMenus()
            } catch is CancellationError {
            } catch {
                spinner.stopAnimating()
                report(.streamError, error: (error as NSError).code)
                AuthSession.shared.handle(error)
                showError(error, retryAt: startAt)
            }
        }
    }

    private func play(_ quality: StreamQuality, at position: Double, source: Int? = nil, recovering: Bool = false) {
        cancelStartup()
        if !recovering { forceDirect = false }
        waitingForFrame = nil
        offerLowerQuality = false
        clearPauseRepair()
        preparedDuringPause = false
        pausedPosition = nil
        cancelReserve()
        pausedResume.clear()
        correctingResume = false
        didEnd = false
        displayedRates = PlaybackRates()
        self.quality = quality
        playsRequested = true
        if !fastStartup {
            sourceIndex = source ?? 0
        } else if let source, !recovering {
            sourceIndex = source
        } else {
            let now = CACurrentMediaTime()
            var order = Self.startupHosts.order(quality.sources, at: now)
            if let source {
                order.removeAll { $0 == source }
                order.insert(source, at: 0)
            }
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
            subtitleView.text = nil
            spinner.startAnimating()
        }

        openSource(quality.sources[sourceIndex])
    }

    private func openSource(_ url: URL) {
        let item = AVPlayerItem(url: playbackURL(url))
        item.preferredForwardBufferDuration = forwardBuffer(for: item)
        item.externalMetadata = metadata()
        frozenVideoWatchdog?.attach(to: item, recovering: isRecovering)
        observe(item)
        player?.replaceCurrentItem(with: item)
        trimRelay()
        // A later remote pause must win. Never call play() from a delayed seek callback.
        player?.play()
        report(.open)
        loadArtwork(for: item)
    }

    // MARK: HLS segment repair

    private func itemURL(_ item: AVPlayerItem?) -> URL? {
        (item?.asset as? AVURLAsset)?.url
    }

    private func trimRelay() {
        relay.keep([itemURL(player?.currentItem), itemURL(alternatePlayer?.currentItem),
                    itemURL(reserve?.item), itemURL(pauseStandby?.item)].compactMap { $0 })
    }

    // Check the actual socket after suspension. The AVPlayerItem can still
    // report ready while its local playlist has become unreachable.
    func checkRelayAfterWake() {
        guard !isTornDown, relayEnabled, let item = player?.currentItem,
              let url = itemURL(item), url.host == "127.0.0.1",
              relayCheck == nil else { return }
        lastRelayCheck = CACurrentMediaTime()
        report(.relayWakeCheck)
        relayCheck = Task { [weak self, weak item, relay] in
            let result = await relay.restore(url)
            guard let self, !Task.isCancelled, !self.isTornDown else { return }
            self.relayCheck = nil
            guard let item, item === self.player?.currentItem else { return }
            switch result {
            case .obsolete: return
            case .healthy:
                self.report(.relayHealthy)
            case .restored:
                self.report(.relayRestored)
            case .unavailable:
                self.relayUnavailable = true
                self.report(.relayUnavailable)
            }
            // A paused replacement stays muted and at rate zero. With active
            // playback the normal watchdog owns the decision to reopen.
            if self.transport == .paused, self.pauseRepair == nil,
               self.relayUnavailable || item.status == .failed {
                self.failedWhilePaused(item)
            }
        }
    }

    private func playbackURL(_ source: URL) -> URL {
        guard relayEnabled, !forceDirect, !relayUnavailable, !underMemoryPressure, !isPreviewClip,
              source.pathExtension.lowercased() == "m3u8" else { return source }
        let mirror = quality?.sources.first { $0 != source && $0.pathExtension.lowercased() == "m3u8" }
        return relay.register(source: source, mirror: mirror) { [weak self] local, event in
            guard let self, !self.isTornDown, self.itemURL(self.player?.currentItem) == local else { return }
            self.relayEvent(event)
        } ?? source
    }

    private func relayEvent(_ event: RelayEvent) {
        switch event {
        case .active:
            relayActive = true
            report(.relayActive)
        case .bypass:
            relayActive = false
            report(.relayBypass)
        case .retry: report(.relayRetry)
        case .incompatible: report(.relayIncompatible)
        case .failed(let error):
            health.noteError(error, at: CACurrentMediaTime())
            report(.relayFailed, error: error)
        case .oversize: report(.relayOversize)
        case .probe(let stage): report(.relayProbe, target: Double(stage))
        case .switched(let generation): report(.relaySession, target: Double(generation))
        case .timing(let bytes, let duration, let first, let elapsed, let reused, let generation):
            upstream = (bytes, Int(min(duration, 86400) * 1000), first, Int(elapsed * 1000), reused, generation)
        case .loaded(let bytes, let seconds, let elapsed, let alternate, let repaired):
            // Measure upstream transfers, never the local loopback throughput.
            relayActive = true
            if transport == .playing {
                delivery.transfer(seconds: seconds, elapsed: elapsed, rate: Double(speed), end: CACurrentMediaTime())
            }
            streamRates.record(bytes: Int64(bytes), duration: seconds, milliseconds: elapsed * 1000)
            if elapsed > 0 { relaySpeed = Double(bytes) * 8 / elapsed }
            if repaired { report(alternate ? .relayAlternate : .relayRepaired) }
        }
    }

    private var currentControlsBottomInset: Double? {
        guard let overlay = contentOverlayView,
              let owner = unobscuredContentGuide.owningView else { return nil }
        let guideFrame = unobscuredContentGuide.layoutFrame
        guard !guideFrame.isEmpty, overlay.bounds.height > 0 else { return nil }
        let rect = overlay.convert(guideFrame, from: owner)
        let inset = Double(overlay.bounds.maxY - rect.maxY)
        return inset.isFinite && inset > SubtitlePlacement.minimumControlsInset ? inset : nil
    }

    private func setSubtitlesLifted(_ lifted: Bool, duration: TimeInterval = 0.35) {
        subtitlesLifted = lifted
        let targetY = CGFloat(SubtitlePlacement.translationY(
            controlsVisible: lifted,
            unobscuredBottomInset: currentControlsBottomInset,
            cachedControlsInset: cachedControlsInset))
        guard abs(subtitleTargetY - targetY) > 0.5 else { return }
        subtitleTargetY = targetY

        let layer = subtitleView.layer
        let fromY = layer.presentation()?.transform.m42 ?? subtitleView.transform.ty
        layer.removeAnimation(forKey: "subtitleLift")

        let anim = CABasicAnimation(keyPath: "transform.translation.y")
        anim.fromValue = fromY
        anim.toValue = targetY
        anim.duration = duration
        anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        subtitleView.transform = targetY == 0 ? .identity : CGAffineTransform(translationX: 0, y: targetY)
        CATransaction.commit()
        layer.add(anim, forKey: "subtitleLift")
    }

    func playerViewController(_ playerViewController: AVPlayerViewController,
                              willTransitionToVisibilityOfTransportBar visible: Bool,
                              with coordinator: AVPlayerViewControllerAnimationCoordinator) {
        if !isTornDown { report(visible ? .barShown : .barHidden) }
        transportBarVisible = visible
        if let inset = currentControlsBottomInset {
            cachedControlsInset = inset
        }
        subtitlePreLiftTask?.cancel()
        subtitlePreLiftTask = nil
        if visible {
            subtitleLowerTask?.cancel()
            subtitleLowerTask = nil
            setSubtitlesLifted(true)
        } else {
            // AVKit on tvOS can emit a transient barHidden -> barShown pair ~30 ms apart;
            // wait briefly before lowering so subtitles never bounce down and back up.
            subtitleLowerTask?.cancel()
            subtitleLowerTask = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                guard let self, !self.isTornDown, !self.transportBarVisible else { return }
                self.setSubtitlesLifted(false)
            }
        }
        coordinator.addCoordinatedAnimations(nil) { [weak self] _ in
            guard let self, !self.isTornDown else { return }
            if let inset = self.currentControlsBottomInset {
                self.cachedControlsInset = inset
            }
            if self.transportBarVisible {
                self.setSubtitlesLifted(true, duration: 0.22)
            }
        }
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
        // A dead loopback socket says nothing about the upstream HLS URL.
        // Retry it directly once before allowing the MP4 fallback. Keep the
        // original race deadline, seek target and recovery budget.
        if main == .failed, !forceDirect, itemURL(item)?.host == "127.0.0.1",
           sources[sourceIndex].pathExtension.lowercased() == "m3u8",
           other?.status != .readyToPlay, now - race.started < 32 {
            forceDirect = true
            report(.directHLS)
            openSource(sources[sourceIndex])
            scheduleStartupCheck()
            return
        }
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
            let candidate = AVPlayerItem(url: playbackURL(sources[index]))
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
            trimRelay()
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
            trimRelay()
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
            trimRelay()
            spinner.stopAnimating()
            showError(item.error ?? URLError(.timedOut), retryAt: retryPosition)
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
                trimRelay()
            }
            if isRecovering {
                resumeAfterRecovery(item)
                return
            }
            spinner.stopAnimating()
            if stream != nil { updateSubtitleTracks() }
            if let pendingSeek {
                let clamped = SubtitleCatalog.clampedSeekTarget(pendingSeek, duration: currentDuration)
                self.pendingSeek = clamped > 1 ? clamped : nil
                if let target = self.pendingSeek { seekOnOpen(item, to: target) }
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
                showError(item.error ?? RezkaError.noStreams, retryAt: retryPosition)
            }
        default:
            break
        }
    }

    // Sample at the existing wall-clock tick even on pause. The playhead can
    // advance without a range notification, and the buffer can grow at rate zero.
    // Keep progress writes blocked until the seek actually completes. A new user seek wins.
    private func seekOnOpen(_ item: AVPlayerItem, to target: Double, retry: Bool = false) {
        let time = CMTime(seconds: target, preferredTimescale: 600)
        player?.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak item] finished in
            DispatchQueue.main.async {
                guard let self, let item, !self.isTornDown, item === self.player?.currentItem,
                      item.status == .readyToPlay, self.pendingSeek == target else { return }
                if !finished || (target > 10 && self.currentPosition < 1) {
                    if !retry {
                        self.report(.startSeekRetry, target: target)
                        self.seekOnOpen(item, to: target, retry: true)
                        return
                    }
                    self.report(.startSeekFailed, target: target)
                }
                self.pendingSeek = nil
            }
        }
    }

    private func updateBufferLabel() {
        guard !isTornDown, let item = player?.currentItem else { return }
        let position = item.currentTime().seconds
        let valid = item.status == .readyToPlay && position.isFinite && pendingSeek == nil &&
            !isRecovering && pauseRepair == nil
        let seconds = valid ? PlaybackInfo.seconds(bufferAhead(at: position)) : nil
        let log = valid && showStreamRates ? item.accessLog()?.events.last : nil
        let rates = !showStreamRates || !valid ? PlaybackRates() : streamRates.display(video: log?.averageVideoBitrate ?? 0, audio: log?.averageAudioBitrate ?? 0,
                                        indicated: log?.indicatedBitrate ?? 0,
                                        observed: relayActive ? (relaySpeed ?? 0) : (log?.observedBitrate ?? 0),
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
                // Without Premium it would play only a teaser, and be the quality of every video after it.
                let isLocked = option.isPremium && !AuthSession.shared.isPremium && option != quality
                return UIAction(title: option.isPremium ? "\(option.label) ★ Premium" : option.label,
                                attributes: isLocked ? .disabled : [], state: option == quality ? .on : .off) { [weak self] _ in
                    self?.switchQuality(option)
                }
            }
            if offerLowerQuality, let current = quality,
               let lower = stream.qualities.filter({ option in
                   (AuthSession.shared.isPremium || !option.isPremium) &&
                   option.rank > 100 && option.rank < current.rank
               }).max(by: { $0.rank < $1.rank }) {
                let title = String(localized: "Медленная загрузка") + " · " + lower.label
                items.append(UIAction(title: title, image: UIImage(systemName: "arrow.down.circle")) { [weak self] _ in
                    self?.switchQuality(lower)
                })
            }
            items.append(UIMenu(title: String(localized: "Качество"), image: UIImage(systemName: "slider.horizontal.3"), options: .singleSelection, children: qualities))

            if request.translators.count > 1 {
                items.append(UIMenu(title: String(localized: "Озвучка"), image: UIImage(systemName: "person.wave.2"), options: .singleSelection, children: request.translators.map(dubAction)))
            }

            if !subtitleTracks.isEmpty || !stream.subtitles.isEmpty {
                items.append(subtitlesMenu())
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

    // MARK: Dubs

    /// A dub in the menu, greyed out when it can't play this episode here.
    private func dubAction(_ translator: Translator) -> UIAction {
        let isCurrent = translator == request.translator
        let lacksEpisode = translatorsWithoutEpisode.contains(translator.id)
        let isLocked = translator.isPremium && !AuthSession.shared.isPremium
        let title = lacksEpisode ? String(localized: "Нет этой серии · \(translator.name)")
            : translator.isPremium ? "★ Premium · \(translator.name)" : translator.name
        return UIAction(title: title, attributes: !isCurrent && (lacksEpisode || isLocked) ? .disabled : [], state: isCurrent ? .on : .off) { [weak self] _ in
            self?.switchTranslator(translator)
        }
    }

    private func switchTranslator(_ translator: Translator) {
        translatorTask?.cancel()
        guard translator != request.translator, stream != nil, !isTornDown else {
            spinner.stopAnimating()
            return
        }
        spinner.startAnimating()
        let currentRequest = request
        translatorTask = Task { [weak self] in
            do {
                var seasons = currentRequest.seasons
                if let seasonId = currentRequest.seasonId, let episodeId = currentRequest.episodeId {
                    seasons = try await RezkaClient.shared.seasons(postId: currentRequest.postId, translatorId: translator.id, favs: currentRequest.favs)
                    try Task.checkCancellation()
                    guard seasons.contains(where: { $0.id == seasonId && $0.episodes.contains { $0.id == episodeId } }) else {
                        self?.translatorsWithoutEpisode.insert(translator.id)
                        self?.keepDub(String(localized: "В озвучке «\(translator.name)» нет этой серии"))
                        return
                    }
                }
                let format = StreamFormat.current
                let stream = try await RezkaClient.shared.stream(
                    postId: currentRequest.postId,
                    translator: translator,
                    seasonId: currentRequest.seasonId,
                    episodeId: currentRequest.episodeId,
                    favs: currentRequest.favs,
                    format: format
                )
                try Task.checkCancellation()
                guard let self, !isTornDown else { return }
                guard let quality = stream.qualities.first(where: { $0.label == self.quality?.label && (!$0.isPremium || AuthSession.shared.isPremium) })
                    ?? QualityPreference.pick(from: stream.qualities, allowPremium: AuthSession.shared.isPremium)
                else { throw RezkaError.noStreams }

                let position = pendingSeek ?? pausedResume.target ?? currentPosition
                recordProgress(force: true)
                resetFrozenVideoRecovery()
                self.request.translator = translator
                self.request.seasons = seasons
                self.stream = stream
                requestedHLS = format == .hls
                fallbackRecovery = FallbackRecovery()
                play(quality, at: position)
                showSubtitles(of: stream)
                rebuildMenus()
            } catch where error.isCancellation {
            } catch {
                AuthSession.shared.handle(error)
                self?.keepDub(String(localized: "Не удалось включить озвучку «\(translator.name)»"), error.localizedDescription)
            }
        }
    }

    private func keepDub(_ title: String, _ message: String? = nil) {
        spinner.stopAnimating()
        rebuildMenus()
        showNote(title, message)
    }

    private func showNote(_ title: String, _ message: String?) {
        Task { [weak self] in
            for _ in 0..<10 where self?.presentedViewController != nil {
                try? await Task.sleep(for: .milliseconds(300))
            }
            guard let self, !isTornDown, presentedViewController == nil else { return }
            let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: String(localized: "Понятно"), style: .cancel))
            present(alert, animated: true)
        }
    }

    // MARK: Subtitles

    private var subtitleShiftKey: String {
        "\(request.postId)|\(request.translator.id)"
    }

    private var subtitleShift: Double {
        SubtitleLook.shared.shift(for: subtitleShiftKey)
    }

    private var subtitleSources: [Translator] {
        request.translators.filter {
            $0.isDirector == request.translator.isDirector && (!$0.isPremium || AuthSession.shared.isPremium)
        }
    }

    private var originalTranslator: Translator? {
        let subtitled = subtitleSources.filter(\.hasSubtitles)
        return subtitled.first { $0.name.localizedCaseInsensitiveContains("оригинал") } ?? subtitled.first
    }

    private var otherSubtitleSources: [Translator] {
        let original = originalTranslator
        return (subtitleSources.filter { $0 == original } + subtitleSources.filter { $0 != original })
            .filter { $0 != request.translator }
    }

    private func resetSubtitlesForNewItem() {
        subtitleTask?.cancel()
        secondSubtitleTask?.cancel()
        moreSubtitlesTask?.cancel()
        isLookingForSubtitles = false
        subtitle = nil
        secondSubtitle = nil
        subtitleTracks = []
        subtitlesByDub = [:]
        cuesByFile = [:]
        linesByFile = [:]
        unreadFiles = []
        dubsBehind = []
        cues = []
        secondCues = []
        subtitleView.text = nil
        topSubtitleView.text = nil
    }

    private func subtitlesMenu() -> UIMenu {
        let tracks = subtitleTracks.isEmpty ? (stream?.subtitles ?? []) : subtitleTracks
        var primaryActions: [UIMenuElement] = [
            UIAction(title: String(localized: "Выключены"), state: subtitle == nil ? .on : .off) { [weak self] _ in
                self?.selectSubtitle(nil)
            }
        ]
        primaryActions += tracks.map { track in
            UIAction(title: track.title, state: track == subtitle ? .on : .off) { [weak self] _ in
                self?.selectSubtitle(track)
            }
        }
        let primarySection = UIMenu(options: [.displayInline, .singleSelection], children: primaryActions)

        var children: [UIMenuElement] = [primarySection]

        let secondEligible = SubtitleCatalog.secondTracks(in: tracks, primary: subtitle)
        if !secondEligible.isEmpty {
            var secondActions = [
                UIAction(title: String(localized: "Выключены"), state: secondSubtitle == nil ? .on : .off) { [weak self] _ in
                    self?.selectSecondSubtitle(nil)
                }
            ]
            secondActions += secondEligible.map { track in
                UIAction(title: track.title, state: track == secondSubtitle ? .on : .off) { [weak self] _ in
                    self?.selectSecondSubtitle(track)
                }
            }
            children.append(UIMenu(
                title: String(localized: "Вторые субтитры, сверху"),
                image: UIImage(systemName: "captions.bubble"),
                options: .singleSelection,
                children: secondActions
            ))
        }

        let sizeMenu = UIMenu(
            title: String(localized: "Размер"),
            options: .singleSelection,
            children: SubtitleLook.Size.allCases.map { size in
                UIAction(title: size.title, state: SubtitleLook.shared.size == size ? .on : .off) { [weak self] _ in
                    SubtitleLook.shared.size = size
                    self?.refreshSubtitleStyle()
                }
            }
        )
        let backdropMenu = UIMenu(
            title: String(localized: "Фон"),
            options: .singleSelection,
            children: SubtitleLook.Backdrop.allCases.map { backdrop in
                UIAction(title: backdrop.title, state: SubtitleLook.shared.backdrop == backdrop ? .on : .off) { [weak self] _ in
                    SubtitleLook.shared.backdrop = backdrop
                    self?.refreshSubtitleStyle()
                }
            }
        )
        let shift = subtitleShift
        let step = SubtitleLook.number(SubtitleLook.shiftStep)
        let shiftMenu = UIMenu(
            title: SubtitleLook.shiftMenuTitle(shift),
            children: [
                UIAction(title: String(localized: "Без сдвига"), state: shift == 0 ? .on : .off) { [weak self] _ in
                    self?.setSubtitleShift(0)
                },
                UIAction(title: String(localized: "Раньше на \(step) с")) { [weak self] _ in
                    guard let self else { return }
                    self.setSubtitleShift(self.subtitleShift - SubtitleLook.shiftStep)
                },
                UIAction(title: String(localized: "Позже на \(step) с")) { [weak self] _ in
                    guard let self else { return }
                    self.setSubtitleShift(self.subtitleShift + SubtitleLook.shiftStep)
                },
            ]
        )
        children.append(UIMenu(
            title: String(localized: "Вид и сдвиг"),
            image: UIImage(systemName: "textformat.size"),
            children: [sizeMenu, backdropMenu, shiftMenu]
        ))

        return UIMenu(title: String(localized: "Субтитры"), image: UIImage(systemName: "captions.bubble"), children: children)
    }

    private func refreshSubtitleStyle() {
        subtitleView.refreshStyle()
        topSubtitleView.refreshStyle()
        rebuildMenus()
    }

    private func setSubtitleShift(_ seconds: Double) {
        SubtitleLook.shared.setShift(seconds, for: subtitleShiftKey)
        refreshSubtitleText(at: currentPosition)
        rebuildMenus()
    }

    private func showSubtitles(of stream: StreamInfo) {
        moreSubtitlesTask?.cancel()
        let dub = request.translator
        if subtitlesByDub[dub]?.map(\.label) != stream.subtitles.map(\.label) {
            subtitlesByDub[dub] = stream.subtitles
        }
        isLookingForSubtitles = otherSubtitleSources.contains(where: isWorthAsking)
        updateSubtitleTracks()
        moreSubtitlesTask = Task { [weak self] in await self?.gatherSubtitles() }
    }

    private func gatherSubtitles() async {
        await askOtherDubs()
        guard !Task.isCancelled else { return }
        isLookingForSubtitles = false
        restoreSubtitle()
        rebuildMenus()
    }

    private func askOtherDubs() async {
        let current = request.translator
        let original = originalTranslator
        var failures = 0
        if let original, original != current, await !loadSubtitles(of: original) { failures = 1 }
        guard !Task.isCancelled else { return }
        updateSubtitleTracks()
        async let own: Void = tellForced(of: current)

        while currentDuration <= 0 {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, !isTornDown else { return }
        }
        for dub in otherSubtitleSources where dub != original {
            if failures < 2, isWorthAsking(dub) {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, !isTornDown else { return }
                failures = await loadSubtitles(of: dub) ? 0 : failures + 1
            }
            await tellForced(of: dub)
            guard !Task.isCancelled, !isTornDown else { return }
        }
        await own
    }

    private func isWorthAsking(_ dub: Translator) -> Bool {
        guard subtitlesByDub[dub] == nil else { return false }
        return dub == originalTranslator || (!dubsBehind.contains(dub) && !translatorsWithoutEpisode.contains(dub.id))
    }

    private func loadSubtitles(of dub: Translator) async -> Bool {
        guard subtitlesByDub[dub] == nil else { return true }
        let currentRequest = request
        do {
            let tracks = try await RezkaClient.shared.stream(
                postId: currentRequest.postId,
                translator: dub,
                seasonId: currentRequest.seasonId,
                episodeId: currentRequest.episodeId,
                favs: currentRequest.favs,
                format: StreamFormat.current
            ).subtitles
            guard !Task.isCancelled else { return false }
            subtitlesByDub[dub] = tracks
            return true
        } catch {
            guard !Task.isCancelled else { return false }
            switch error as? RezkaError {
            case .noStreams, .site:
                subtitlesByDub[dub] = []
                dubsBehind.insert(dub)
                return true
            default:
                return false
            }
        }
    }

    private func tellForced(of dub: Translator) async {
        let original = originalTranslator.flatMap { subtitlesByDub[$0] } ?? []
        for track in subtitlesByDub[dub] ?? [] where dub != originalTranslator {
            if linesByFile[track.url] == nil {
                if dub != request.translator, subtitleTracks.filter({ $0.label == track.label }).count > 1 { continue }
                guard !unreadFiles.contains(track.url), await readCues(from: track.url) != nil else { continue }
                guard !Task.isCancelled else { return }
            }
            let whole = original.first { $0.label == track.label } ?? original.first
            if let whole, linesByFile[whole.url] == nil, !unreadFiles.contains(whole.url) {
                _ = await readCues(from: whole.url)
            }
            guard !Task.isCancelled else { return }
        }
        guard !Task.isCancelled else { return }
        updateSubtitleTracks()
    }

    private func updateSubtitleTracks() {
        let tracks = SubtitleCatalog.mergedTracks(
            current: request.translator,
            original: originalTranslator,
            translators: request.translators.isEmpty ? [request.translator] : request.translators,
            otherSources: otherSubtitleSources,
            subtitlesByDub: subtitlesByDub,
            linesByFile: linesByFile,
            unreadFiles: unreadFiles,
            duration: currentDuration
        )
        let changed = tracks != subtitleTracks
        if changed { subtitleTracks = tracks }
        restoreSubtitle()
        if changed { rebuildMenus() }
    }

    private func readCues(from file: URL) async -> [SubtitleCue]? {
        if let reading = cuesByFile[file] { return await reading.value }
        let reading = Task { [weak self] () -> [SubtitleCue]? in
            let cues = (try? await RezkaClient.shared.downloadText(file)).map(WebVTT.parse)
            if let self, cuesByFile[file] != nil {
                linesByFile[file] = cues?.count
                if cues == nil {
                    cuesByFile[file] = nil
                    unreadFiles.insert(file)
                } else {
                    unreadFiles.remove(file)
                }
            }
            return cues
        }
        cuesByFile[file] = reading
        return await reading.value
    }

    private func restoreSubtitle() {
        let tracks = subtitleTracks.isEmpty ? (stream?.subtitles ?? []) : subtitleTracks
        let track = SubtitlePreference.current.flatMap { choice in
            tracks.first { $0.id == choice }
                ?? tracks.first { $0.label == choice }
                ?? (request.translator == originalTranslator && isLookingForSubtitles ? nil : subtitlesByDub[request.translator]?.first { $0.forced.id == choice })
        }
        if let track, track.url == subtitle?.url, !cues.isEmpty || unreadFiles.contains(track.url) {
            if track != subtitle { subtitle = track }
        } else {
            selectSubtitle(track, remember: false)
        }

        let secondEligible = SubtitleCatalog.secondTracks(in: tracks, primary: subtitle)
        let second = SubtitlePreference.secondCurrent.flatMap { choice in
            secondEligible.first { $0.id == choice } ?? secondEligible.first { $0.label == choice }
        }
        if let second, second == secondSubtitle, !secondCues.isEmpty || unreadFiles.contains(second.url) {
            // Keep active second cues.
        } else {
            selectSecondSubtitle(second, remember: false)
        }
        refreshSubtitleText(at: currentPosition)
    }

    private func selectSubtitle(_ track: SubtitleTrack?, remember: Bool = true) {
        if remember, let track, let top = secondSubtitle, track.label == top.label {
            let previousPrimary = subtitle
            subtitle = track
            cues = secondCues
            SubtitlePreference.current = track.id
            if let previousPrimary, !previousPrimary.isForced {
                selectSecondSubtitle(previousPrimary, remember: true)
            } else {
                selectSecondSubtitle(nil, remember: true)
            }
            refreshSubtitleText(at: currentPosition)
            rebuildMenus()
            return
        }
        subtitle = track
        cues = []
        subtitleView.text = nil
        if remember { SubtitlePreference.current = track?.id }
        rebuildMenus()

        subtitleTask?.cancel()
        guard let track else { return }
        subtitleTask = Task { [weak self] in
            guard let self, let cues = await readCues(from: track.url) else { return }
            guard !Task.isCancelled, subtitle == track else { return }
            self.cues = cues
            self.refreshSubtitleText(at: self.currentPosition)
        }
    }

    private func selectSecondSubtitle(_ track: SubtitleTrack?, remember: Bool = true) {
        secondSubtitle = track
        secondCues = []
        topSubtitleView.text = nil
        if remember { SubtitlePreference.secondCurrent = track?.id }
        rebuildMenus()

        secondSubtitleTask?.cancel()
        guard let track else { return }
        secondSubtitleTask = Task { [weak self] in
            guard let self, let cues = await readCues(from: track.url) else { return }
            guard !Task.isCancelled, secondSubtitle == track else { return }
            self.secondCues = cues
            self.refreshSubtitleText(at: self.currentPosition)
        }
    }

    private func refreshSubtitleText(at time: Double) {
        let shifted = time - subtitleShift
        subtitleView.text = cues.isEmpty ? nil : WebVTT.text(at: shifted, in: cues)
        topSubtitleView.text = secondCues.isEmpty ? nil : WebVTT.text(at: shifted, in: secondCues)
    }

    private func setUpOverlay() {
        guard let overlay = contentOverlayView else { return }

        subtitleView.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(subtitleView)
        topSubtitleView.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(topSubtitleView)

        spinner.color = .white
        spinner.hidesWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(spinner)

        NSLayoutConstraint.activate([
            subtitleView.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            subtitleView.leadingAnchor.constraint(greaterThanOrEqualTo: overlay.leadingAnchor, constant: 160),
            subtitleView.bottomAnchor.constraint(equalTo: overlay.bottomAnchor, constant: -CGFloat(SubtitlePlacement.bottomMargin)),
            topSubtitleView.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            topSubtitleView.leadingAnchor.constraint(greaterThanOrEqualTo: overlay.leadingAnchor, constant: 160),
            topSubtitleView.topAnchor.constraint(equalTo: overlay.topAnchor, constant: 60),
            spinner.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: overlay.centerYAnchor),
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
        refreshSubtitleText(at: time)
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
                        self.resetIntent()
                        if player.timeControlStatus == .paused, player.currentItem?.status == .readyToPlay {
                            self.pausedPosition = self.currentPosition
                            self.captureProgress()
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
                    self.hasPlayed = true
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
                    if event == .stalled, self.hasPlayed, self.transport != .paused,
                       self.player?.rate ?? 0 > 0, self.pendingSeek == nil, !self.isRecovering {
                        if self.requestedHLS, self.itemURL(item)?.pathExtension.lowercased() == "mp4" {
                            self.fallbackRecovery.stalled(now: now, position: self.currentPosition)
                        } else {
                            self.underrun.stalled(now: now, position: self.currentPosition, ahead: self.contiguousBuffer)
                        }
                    }
                    if event == .errorLog {
                        code = item.errorLog()?.events.last?.errorStatusCode
                        self.health.noteError(code, at: now)
                        if code == NSURLErrorCannotConnectToHost, now - self.lastRelayCheck > 3,
                           self.viewIfLoaded?.window?.windowScene?.activationState == .foregroundActive {
                            self.checkRelayAfterWake()
                        }
                    } else if event == .stalled, self.transport != .paused,
                              self.frozenVideoWatchdog != nil, !self.isRecovering, self.pendingSeek == nil,
                              (item.asset as? AVURLAsset)?.url.pathExtension.lowercased() == "m3u8",
                              self.health.timedOut(at: now) || (self.health.age(at: now) ?? 0) >= 20 {
                        self.rewind.stalled(at: now, position: self.currentPosition, ahead: self.contiguousBuffer)
                    } else if event == .seek {
                        self.fallbackRecovery.cancel()
                        if self.pendingSeek == nil, !self.isRecovering {
                            self.bufferedSeek.jump(now: now, position: self.currentPosition)
                        }
                        self.underrun.cancel()
                        self.delivery = DeliveryTrend()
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
        if event == .recoveredFrame, let frame = waitingForFrame {
            sample.frameWaitMS = Int((now - frame.since) * 1000)
        }
        sample.viaRelay = relayActive
        if relayActive, let upstream {
            sample.networkGeneration = upstream.generation
            sample.mediaMS = upstream.duration
            sample.upstreamBytes = upstream.bytes
            sample.upstreamMS = upstream.elapsed
            sample.firstByteMS = upstream.first
            sample.reusedConnection = upstream.reused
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
        if event == .close || event == .progressPublished || event == .progressProtected {
            sample.mediaDuration = currentDuration
        }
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
            sample.observedKbps = kbps(relayActive ? (relaySpeed ?? 0) : entry.observedBitrate)
            sample.indicatedKbps = kbps(entry.indicatedBitrate)
            sample.dropped = entry.numberOfDroppedVideoFrames
            sample.stalls = entry.numberOfStalls
        }
        PlaybackDiagnostics.shared.write(sample)
    }

    private func resetIntent(navigation: Bool = false) {
        fallbackRecovery.cancel()
        bufferedSeek.cancel()
        underrun.cancel()
        waitingForFrame = nil
        delivery = DeliveryTrend()
        if navigation { hasPlayed = false }
        relay.update(itemURL(player?.currentItem), risk: false, low: false, reset: navigation)
    }

    /// Never schedule a future play() that could override a pause or a user seek.
    private func resumeIfBuffered(_ player: AVPlayer, item: AVPlayerItem, now: Double) -> Bool {
        guard frozenVideoWatchdog != nil, !recoveryGaveUp, startup == nil, !isRecovering,
              pauseRepair == nil, !correctingResume, pendingSeek == nil, !didEnd,
              item.status == .readyToPlay, !isPreviewClip, !player.isExternalPlaybackActive,
              itemURL(item)?.pathExtension.lowercased() == "m3u8" else {
            underrun.cancel()
            return false
        }
        let waiting = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        let intended = player.rate > 0 && player.timeControlStatus != .paused
        let position = currentPosition
        let ahead = contiguousBuffer
        if !waiting && intended && position > 0 { hasPlayed = true }
        if waiting && intended && hasPlayed && item.isPlaybackBufferEmpty {
            underrun.stalled(now: now, position: position, ahead: ahead)
        }
        switch underrun.tick(now: now, position: position, ahead: ahead, rate: Double(speed),
                             remaining: currentDuration - position, waiting: waiting, intended: intended) {
        case .resume:
            guard self.player === player, item === player.currentItem,
                  player.timeControlStatus == .waitingToPlayAtSpecifiedRate, player.rate > 0 else { return false }
            waitingForFrame = (now, frozenVideoWatchdog?.frameSerial ?? 0)
            report(.resumeNudge)
            stall.reset()
            player.playImmediately(atRate: speed)
            return true
        case .advanced: report(.resumeAdvanced)
        case .reload:
            report(.resumeFailed)
            recover(at: position)
            return true
        case .none: break
        }
        return false
    }

    private func repairBufferedSeek(_ player: AVPlayer, item: AVPlayerItem, now: Double) -> Bool {
        let waiting = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        let reason = player.reasonForWaitingToPlay
        let position = currentPosition
        guard frozenVideoWatchdog != nil, !recoveryGaveUp, startup == nil, !isRecovering,
              pauseRepair == nil, !correctingResume, pendingSeek == nil, !didEnd,
              item.status == .readyToPlay, !isPreviewClip, !player.isExternalPlaybackActive,
              currentDuration - position > 3, itemURL(item)?.pathExtension.lowercased() == "m3u8",
              !waiting || reason == .evaluatingBufferingRate || reason == .toMinimizeStalls else {
            bufferedSeek.cancel()
            return false
        }
        let action = bufferedSeek.tick(now: now, position: position, ahead: contiguousBuffer,
                                       rate: Double(speed), intended: player.rate > 0 && transport != .paused,
                                       waiting: waiting)
        switch action {
        case .none: return false
        case .advanced:
            report(.seekAdvanced)
            return false
        case .wait: break
        case .resume:
            report(.seekResume)
            player.playImmediately(atRate: speed)
        case .realign:
            report(.seekRealign, target: position)
            player.seek(to: CMTime(seconds: position, preferredTimescale: 600),
                        toleranceBefore: .zero, toleranceAfter: .zero)
        case .reload:
            report(.seekReload)
            recover(at: position)
        }
        stall.reset()
        return true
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
            resetIntent()
            stall.reset()
            return
        }
        if requestedHLS, itemURL(item)?.pathExtension.lowercased() == "mp4",
           !isRecovering, !recoveryGaveUp, !isPreviewClip, frozenVideoWatchdog != nil,
           pendingSeek == nil, !didEnd, startup == nil, !original.isExternalPlaybackActive,
           item.status == .readyToPlay, currentDuration - currentPosition > 3 {
            let hls = quality?.sources.firstIndex { $0.pathExtension.lowercased() == "m3u8" }
            let position = currentPosition
            let ahead = contiguousBuffer
            if hasPlayed, transport == .waiting, item.isPlaybackBufferEmpty, ahead < 0.5 {
                fallbackRecovery.stalled(now: now, position: position)
            }
            if fallbackRecovery.shouldReturn(now: now, position: position, ahead: ahead,
                                             rate: Double(speed), waiting: transport == .waiting,
                                             intended: original.rate > 0, hasHLS: hls != nil), let hls {
                report(.returnToHLS, target: position)
                recover(at: position, preferredHLS: hls)
                return
            }
        }
        if repairBufferedSeek(original, item: item, now: now) { return }
        if resumeIfBuffered(original, item: item, now: now) { return }
        if let url = itemURL(item), url.pathExtension.lowercased() == "m3u8",
           !isRecovering, pendingSeek == nil, item.status == .readyToPlay {
            let before = delivery.atRisk
            let ahead = contiguousBuffer
            if transport == .playing {
                delivery.update(now: now, position: currentPosition, ahead: ahead,
                                rate: Double(original.rate), duration: currentDuration,
                                capacity: item.preferredForwardBufferDuration)
            }
            if before != delivery.atRisk { report(delivery.atRisk ? .bufferDraining : .bufferRecovered) }
            if delivery.atRisk && ahead < 20 * Double(speed) && !offerLowerQuality {
                offerLowerQuality = true
                rebuildMenus()
            } else if offerLowerQuality && !delivery.atRisk && ahead > 20 * Double(speed) {
                offerLowerQuality = false
                rebuildMenus()
            }
            relay.update(url, risk: delivery.atRisk && !underMemoryPressure,
                         low: !underMemoryPressure && hasPlayed && ahead < 12 * Double(speed))
        }
        checkReserve(now: now, player: original, item: item)
        guard original === player else { return }
        let risk = delivery.atRisk || health.timedOut(at: now) || ((health.age(at: now) ?? 0) > 20 && contiguousBuffer < 45)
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
        if player?.currentItem?.status == .readyToPlay, !isRecovering { pendingSeek = nil }
        userRestart = targetTime.seconds >= 0 && targetTime.seconds <= 15
        resetIntent(navigation: true)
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
        resetIntent()
        bufferedSeek.jump(now: CACurrentMediaTime(), position: targetTime.seconds)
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
        trimRelay()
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
        let standby = StreamReserve(plan: plan, url: playbackURL(quality.sources[sourceIndex]),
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
        trimRelay()
    }

    // MARK: Preventing buffer depletion

    private func cancelReserve(_ reason: ReserveReason = .changed) {
        reserveReason = reason
        forecast.reset()
        guard let reserve else { return }
        if reason == .failed { forecast.noteFailure(at: CACurrentMediaTime()) }
        report(.reserveCancelled)
        reserve.detach()
        self.reserve = nil
        trimRelay()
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
            trimRelay()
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
        let ahead = bufferAhead(at: position)
        let moving = delivery.atRisk && (!relayActive || ahead < 15 * Double(player.rate))
        let plan = moving
            ? forecast.drainingPlan(now: now, position: position, ahead: ahead,
                                    speed: Double(player.rate), duration: currentDuration)
            : forecast.evaluate(now: now, position: position, ahead: ahead,
                                     speed: Double(player.rate), duration: currentDuration,
                                     health: health, full: item.isPlaybackBufferFull)
        reserveReason = forecast.reason
        guard let plan, let quality else { return }
        let candidate = StreamReserve(plan: plan, url: playbackURL(quality.sources[sourceIndex]),
                                      source: sourceIndex, started: now, moving: moving)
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
        let stillDraining = delivery.atRisk && position <= plan.target + 0.25 &&
            abs(Double(primary.rate) - plan.rate) < 0.01
        guard sourceIndex == candidate.source,
              (candidate.moving ? stillDraining : plan.stillNeeded(position: position, ahead: ahead, speed: Double(primary.rate)))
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
        // The reserve has to cover the newly delivered data too.
        let frontier = position + ahead
        let aligned = BufferForecast.Plan(edge: frontier, target: plan.target, rate: plan.rate)
        guard aligned.canSwitch(position: plan.target, candidate: candidate.position, buffered: candidate.ahead)
        else { reserveReason = .insufficient; return }
        reserveReason = .ready
        if !candidate.announced {
            candidate.announced = true
            report(.reserveReady)
        }
        guard aligned.canSwitch(position: currentPosition, candidate: candidate.position, buffered: candidate.ahead)
        else { return }

        let rate = primary.rate
        guard rate > 0, primary.timeControlStatus == .playing else { cancelReserve(); return }
        waitingForFrame = (CACurrentMediaTime(), frozenVideoWatchdog?.frameSerial ?? 0)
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
        item.externalMetadata = metadata()
        target.defaultRate = speed
        target.volume = volume
        target.allowsExternalPlayback = primary.allowsExternalPlayback
        item.preferredForwardBufferDuration = forwardBuffer(for: item)
        // The reserve is already prerolled at the boundary and muted. Do not
        // deliver a pause to AVKit while it still presents the outgoing player.
        if let rate { target.playImmediately(atRate: rate) }
        player = target
        primary.isMuted = true
        primary.pause()
        trimRelay()
        pausedPosition = rate == nil ? candidate.plan.target : nil
        if rate == nil { target.pause() }
        target.isMuted = wasMuted
        observe(item)
        monitorPlayback()
        if rate != nil { preparedDuringPause = false }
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
        relayCheck?.cancel()
        relayCheck = nil
        lastRelayCheck = -.infinity
        relayUnavailable = false
        fallbackRecovery.cancel()
        metricsTask?.cancel()
        lastSegment = nil
        streamRates = StreamRates()
        delivery = DeliveryTrend()
        bufferedSeek.cancel()
        underrun = UnderrunRecovery()
        hasPlayed = false
        upstream = nil
        relaySpeed = nil
        relayActive = itemURL(item)?.host == "127.0.0.1"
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
                    let timing = SegmentTiming(
                        cached: request.wasReadFromCache || transaction?.resourceFetchType == .localCache,
                        start: transaction?.requestStartDate, end: transaction?.responseEndDate,
                        task: metrics?.taskInterval.duration,
                        resource: request.responseEndTime.timeIntervalSince(request.requestStartTime))
                    #if compiler(>=6.2)
                    if !self.relayActive, error == nil, let status, (200...299).contains(status), let transaction,
                       event.mediaType == .muxed || event.mediaType == .video {
                        if self.transport == .playing, let elapsed = timing.milliseconds {
                            self.delivery.transfer(seconds: event.segmentDuration, elapsed: elapsed / 1000,
                                                   rate: Double(self.speed), end: CACurrentMediaTime())
                        }
                        self.streamRates.record(bytes: transaction.countOfResponseBodyBytesReceived,
                                                duration: event.segmentDuration, milliseconds: timing.milliseconds)
                    }
                    #endif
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
        let frozen = watchdog.frozenPosition(at: time)
        if let pending = waitingForFrame, watchdog.frameSerial != pending.serial {
            report(.recoveredFrame)
            waitingForFrame = nil
        }
        guard let position = frozen else { return }
        // Some encodes end the video slightly before the audio.
        guard currentDuration - time > 2, currentDuration - position > FrozenVideoWatchdog.threshold * Double(max(speed, 1)) + 2 else { return }

        report(.frozen)
        recover(at: position)
    }

    private func recover(at position: Double, preferredHLS: Int? = nil) {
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
        let next: Int
        if let preferredHLS {
            next = preferredHLS
        } else if relayUnavailable {
            next = sourceIndex
            report(.directHLS)
        } else {
            next = recoveryAttempts.count > 1 ? (sourceIndex + 1) % quality.sources.count : sourceIndex
        }
        report(.retry)
        forceDirect = relayUnavailable || (preferredHLS == nil && recoveryAttempts.count > 1)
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
        guard playsRequested, let player, let last = lastTickTime, player.timeControlStatus == .playing, pendingSeek == nil, !isPreviewClip else { return }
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
        WatchProgressStore.shared.resumePosition(postId: request.postId, seasonId: request.seasonId,
                                                 episodeId: request.episodeId) ?? 0
    }

    func captureProgress() {
        guard !isTornDown, player?.currentItem?.status == .readyToPlay else { return }
        recordProgress()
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
            if force, let completed = progress.finishPlayback(session: playbackSession) {
                report(.progressPublished, target: completed.position)
                if completed.isFinished { AchievementTracker.shared.noteFinished(request) }
            }
        }
        let duration = currentDuration
        guard playsRequested, duration > 0, !didEnd, !correctingResume, !isRecovering, pendingSeek == nil, !isPreviewClip else { return }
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
            updatedAt: Date(),
            isFinalEpisode: isFinalEpisode
        )
        guard progress.saveCheckpoint(entry, allowRestart: userRestart, session: playbackSession) else {
            if force { report(.progressProtected) }
            return
        }
        if position > 15 { userRestart = false }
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

    private var isFinalEpisode: Bool? {
        guard request.seasonId != nil, request.episodeId != nil, !request.seasons.isEmpty else { return nil }
        return nextEpisode() == nil
    }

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

    /// Where a video that failed should go on from.
    private var retryPosition: Double? {
        let position = pendingSeek ?? currentPosition
        return position > 1 ? position : loadStart
    }

    /// Asks the site for the same video again, which also renews links that ran out.
    private func retry(at position: Double?) {
        guard !isTornDown else { return }
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        stream = nil
        quality = nil
        // The same episode: keep what was chosen for what plays after it.
        let choice = episodePlayback
        load(startAt: position)
        episodePlayback = choice
        rebuildMenus()
    }

    private func showError(_ error: Error, retryAt position: Double?) {
        let alert = UIAlertController(title: String(localized: "Не удалось воспроизвести"), message: error.localizedDescription, preferredStyle: .alert)
        let retry = UIAlertAction(title: String(localized: "Повторить"), style: .default) { [weak self] _ in
            self?.retry(at: position)
        }
        alert.addAction(retry)
        alert.preferredAction = retry
        alert.addAction(UIAlertAction(title: String(localized: "Закрыть"), style: .cancel) { [weak self] _ in
            self?.dismiss(animated: true)
        })
        // A menu open over the video, or still closing, would swallow the alert, so it waits for that.
        errorTask?.cancel()
        errorTask = Task { [weak self] in
            while let self, !isTornDown, presentedViewController != nil {
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            }
            guard let self, !isTornDown, !Task.isCancelled else { return }
            present(alert, animated: true)
        }
    }

    private func finish() {
        guard !isTornDown else { return }
        report(.close)
        isTornDown = true
        subtitleView.layer.removeAnimation(forKey: "subtitleLift")
        subtitleLowerTask?.cancel()
        subtitleLowerTask = nil
        subtitlePreLiftTask?.cancel()
        subtitlePreLiftTask = nil
        relayCheck?.cancel()
        relayCheck = nil
        relay.stop()
        cancelStartup()
        recordProgress(force: true)
        if request.translator != openedWith {
            NotificationCenter.default.post(
                name: .dubChangedInPlayer,
                object: nil,
                userInfo: ["postId": request.postId, "translatorId": request.translator.id]
            )
        }
        // Hide finished movies immediately, even if the site's history is slow or offline.
        NotificationCenter.default.post(name: .localProgressChanged, object: nil)
        // Once the final position reaches the site, let "continue watching" refresh.
        let save = remoteSaveTask
        Task {
            await save?.value
            NotificationCenter.default.post(name: .watchHistoryChanged, object: nil)
        }
        loadTask?.cancel()
        errorTask?.cancel()
        subtitleTask?.cancel()
        secondSubtitleTask?.cancel()
        moreSubtitlesTask?.cancel()
        translatorTask?.cancel()
        clearPauseRepair()
        cancelReserve()
        if let player { stopObserving(player) }
        player?.pause()
    }
}
