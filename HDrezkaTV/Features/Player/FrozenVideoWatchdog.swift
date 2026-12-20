import AVFoundation
import QuartzCore

enum FrozenVideoRecovery {
    static let key = "recoverFrozenVideo"
}

/// Samples the video output independently of the audio-driven playback clock.
@MainActor
final class FrozenVideoWatchdog {
    static let threshold: TimeInterval = 3

    private weak var item: AVPlayerItem?
    private var output: AVPlayerItemVideoOutput?
    private var hasSeenVideo = false
    private var lastProgress: TimeInterval?
    private var lastFrameTime: Double?
    private(set) var frameSerial: UInt64 = 0
    private var firstSampleTime: Double?

    func attach(to item: AVPlayerItem, recovering: Bool) {
        let hadVideo = hasSeenVideo
        detach()
        hasSeenVideo = recovering && hadVideo
        let output = AVPlayerItemVideoOutput(outputSettings: nil)
        item.add(output)
        self.item = item
        self.output = output
    }

    func detach() {
        if let output { item?.remove(output) }
        output = nil
        item = nil
        hasSeenVideo = false
        reset()
    }

    func reset() {
        lastProgress = nil
        lastFrameTime = nil
        firstSampleTime = nil
    }

    /// The position of the last available frame, or the start of sampling after a seek.
    func frozenPosition(at playbackTime: Double) -> Double? {
        guard let output, playbackTime.isFinite else { return nil }
        let now = CACurrentMediaTime()
        let mappedTime = output.itemTime(forHostTime: now)
        let itemTime = mappedTime.seconds.isFinite ? mappedTime : CMTime(seconds: playbackTime, preferredTimescale: 600)
        if output.hasNewPixelBuffer(forItemTime: itemTime),
           let shownAt = acquireFrame(from: output, at: itemTime) {
            frameSerial &+= 1
            hasSeenVideo = true
            lastFrameTime = shownAt.seconds.isFinite ? shownAt.seconds : playbackTime
            lastProgress = now
            return nil
        }
        // Some playback configurations never expose frames. Require evidence that this stream does.
        guard hasSeenVideo else { return nil }
        guard let since = lastProgress else {
            lastProgress = now
            firstSampleTime = playbackTime
            return nil
        }
        guard now - since >= Self.threshold else { return nil }
        lastProgress = now
        return lastFrameTime ?? firstSampleTime
    }

    private func acquireFrame(from output: AVPlayerItemVideoOutput, at time: CMTime) -> CMTime? {
        var displayTime = CMTime.invalid
        guard output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &displayTime) != nil else { return nil }
        return displayTime
    }
}
