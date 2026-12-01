import AVFoundation
import AVKit
import CoreMedia
import MediaCore
import os
import Synchronization
import UIKit

/// Picture in Picture experiment (plan Phase 6, from the field notes): with it on, leaving the app
/// moves the Mac's picture into a small floating window and the session keeps running, instead of
/// pausing. Decoded frames are copied into a sample buffer display layer, which is what iPadOS's
/// Picture in Picture shows. Off by default; input stays in Farside itself.
@MainActor
final class PictureInPicture: NSObject, AVPictureInPictureSampleBufferPlaybackDelegate, AVPictureInPictureControllerDelegate {
    let view = UIView()
    private let layer = AVSampleBufferDisplayLayer()
    private var controller: AVPictureInPictureController?
    private let log = Logger(subsystem: "app.farside.client", category: "pip")
    /// Set from the main actor, read on the frame thread.
    let feed = FrameFeed()
    private(set) var isActive = false

    static var isSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }

    override init() {
        super.init()
        layer.videoGravity = .resizeAspect
        view.layer.addSublayer(layer)
        view.isUserInteractionEnabled = false
        // Present but invisible: the source must be in the window for iPadOS to start from it.
        view.alpha = 0.01
        feed.layer = layer
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: layer, playbackDelegate: self)
        let controller = AVPictureInPictureController(contentSource: source)
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.delegate = self
        self.controller = controller
    }

    func layout(in bounds: CGRect) {
        view.frame = bounds
        layer.frame = view.bounds
    }

    func stop() {
        controller?.stopPictureInPicture()
        feed.layer = nil
    }

    // MARK: AVPictureInPictureControllerDelegate

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        Task { @MainActor in
            self.isActive = true
            self.log.info("picture in picture started")
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        Task { @MainActor in
            self.isActive = false
            self.log.info("picture in picture stopped")
        }
    }

    // MARK: AVPictureInPictureSampleBufferPlaybackDelegate: a live stream, always playing.

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {}
    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }
    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool { false }
    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}
    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController, skipByInterval skipInterval: CMTime) async {}
}

/// Hands decoded frames to the Picture in Picture layer from the frame thread.
final class FrameFeed: Sendable {
    /// The layer is thread-safe for enqueueing; the box only carries it across.
    private final class LayerBox: @unchecked Sendable {
        let layer: AVSampleBufferDisplayLayer
        init(_ layer: AVSampleBufferDisplayLayer) { self.layer = layer }
    }
    private let target = Mutex<LayerBox?>(nil)
    private let format = Mutex<CMVideoFormatDescription?>(nil)

    var layer: AVSampleBufferDisplayLayer? {
        get { target.withLock { $0?.layer } }
        set {
            let box = newValue.map(LayerBox.init)
            target.withLock { $0 = box }
        }
    }

    func enqueue(_ pixels: PixelBufferBox) {
        guard let layer = target.withLock({ $0?.layer }) else { return }
        let buffer = pixels.buffer
        var description = format.withLock { $0 }
        if description == nil || !CMVideoFormatDescriptionMatchesImageBuffer(description!, imageBuffer: buffer) {
            var made: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &made)
            description = made
            format.withLock { $0 = made }
        }
        guard let description else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer, formatDescription: description,
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary],
           let first = attachments.first {
            first[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed { renderer.flush() }
        renderer.enqueue(sample)
    }
}
