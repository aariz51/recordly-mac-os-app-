import Foundation
import AVFoundation
import Accelerate

/// Downsampled absolute-peak envelope of a clip's audio, for drawing a waveform.
///
/// A port of Recordly's `waveform.worker` reduction: the samples are divided into
/// `count` equal blocks and each block keeps its loudest absolute sample across all
/// channels. Peak (not RMS) is deliberate — it is what makes a transient visible, and a
/// waveform is read to find edit points, not to measure loudness.
struct AudioPeaks: Equatable {
    /// 0…1 per block, in clip order.
    var values: [Float] = []
    /// Seconds of audio the envelope covers.
    var duration: Double = 0

    static let defaultCount = 2048

    var isEmpty: Bool { values.isEmpty }

    /// Reduces interleaved-by-channel sample blocks to one peak per output slot.
    /// Pure, so the reduction is testable without decoding a file.
    static func reduce(channels: [[Float]], count: Int) -> [Float] {
        guard count > 0, let first = channels.first, !first.isEmpty else { return [] }
        let total = first.count
        let blockSize = Double(total) / Double(count)
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let start = Int(Double(i) * blockSize)
            // At least one sample per slot, even when there are fewer samples than slots.
            let end = min(total, max(start + 1, Int(Double(i + 1) * blockSize)))
            guard start < end else { continue }
            var peak: Float = 0
            for c in channels where c.count >= end {
                var blockPeak: Float = 0
                c.withUnsafeBufferPointer { buf in
                    vDSP_maxmgv(buf.baseAddress! + start, 1, &blockPeak, vDSP_Length(end - start))
                }
                if blockPeak > peak { peak = blockPeak }
            }
            out[i] = min(peak, 1)
        }
        return out
    }

    /// Decodes `url`'s first audio track and reduces it to `count` peaks.
    /// Returns an empty envelope when the asset has no audio.
    static func load(from url: URL, count: Int = defaultCount) async -> AudioPeaks {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
              let reader = try? AVAssetReader(asset: asset) else { return AudioPeaks() }
        let duration = (try? await asset.load(.duration).seconds) ?? 0

        // Read as mono float so the reduction has one channel to scan; mixing down is
        // right here because the waveform is a shape, not a per-channel measurement.
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVNumberOfChannelsKey: 1,
        ])
        guard reader.canAdd(output) else { return AudioPeaks() }
        reader.add(output)
        guard reader.startReading() else { return AudioPeaks() }

        var samples: [Float] = []
        while reader.status == .reading, let sb = output.copyNextSampleBuffer() {
            guard let bb = CMSampleBufferGetDataBuffer(sb) else { continue }
            var length = 0
            var pointer: UnsafeMutablePointer<Int8>?
            CMBlockBufferGetDataPointer(bb, atOffset: 0, lengthAtOffsetOut: nil,
                                        totalLengthOut: &length, dataPointerOut: &pointer)
            guard let pointer, length >= MemoryLayout<Float>.size else { continue }
            pointer.withMemoryRebound(to: Float.self, capacity: length / MemoryLayout<Float>.size) { p in
                samples.append(contentsOf: UnsafeBufferPointer(start: p,
                                                               count: length / MemoryLayout<Float>.size))
            }
        }
        guard !samples.isEmpty else { return AudioPeaks(values: [], duration: duration) }
        return AudioPeaks(values: reduce(channels: [samples], count: count), duration: duration)
    }

    /// The peak covering a normalized position (0…1) along the clip.
    func value(atFraction f: Double) -> Float {
        guard !values.isEmpty else { return 0 }
        let i = Int((f * Double(values.count)).rounded(.down))
        return values[min(max(i, 0), values.count - 1)]
    }
}

// MARK: - Timeline viewport
//
// Zooming a timeline is a viewport problem, and getting it wrong is the difference between
// "the timeline follows my pointer" and "the timeline lurches". Keeping the math pure — and
// separate from the view — is what makes it testable, and it is the same reason Recordly
// keeps `useTimelineRange` out of its canvas component.

/// The visible window over a clip: a zoom factor and a left edge, in seconds.
struct TimelineViewport: Equatable {
    /// 1 = the whole clip fits; 2 = half of it is visible; and so on.
    var zoom: Double = 1
    /// Seconds at the left edge of the view.
    var start: Double = 0

    static let maxZoom: Double = 60
    static let minZoom: Double = 1

    /// Seconds visible at the current zoom.
    func span(duration: Double) -> Double {
        duration / max(zoom, Self.minZoom)
    }

    /// Clamps the window so it can never show past either end of the clip.
    func clamped(duration: Double) -> TimelineViewport {
        var v = self
        v.zoom = min(max(v.zoom, Self.minZoom), Self.maxZoom)
        let span = duration / v.zoom
        v.start = min(max(v.start, 0), max(0, duration - span))
        return v
    }

    /// Normalized x (0…1 across the *view*) → clip time.
    func time(atFraction f: Double, duration: Double) -> Double {
        start + f * span(duration: duration)
    }

    /// Clip time → normalized x across the view. May fall outside 0…1 when off-screen.
    func fraction(ofTime t: Double, duration: Double) -> Double {
        let s = span(duration: duration)
        guard s > 0 else { return 0 }
        return (t - start) / s
    }

    /// Zooms about a fixed point in the view, so the time under the pointer stays put.
    /// This is the whole trick: without the anchor, zooming appears to also scroll.
    func zoomed(by factor: Double, anchorFraction: Double, duration: Double) -> TimelineViewport {
        guard duration > 0 else { return self }
        let anchorTime = time(atFraction: anchorFraction, duration: duration)
        var v = self
        v.zoom = min(max(v.zoom * factor, Self.minZoom), Self.maxZoom)
        v.start = anchorTime - anchorFraction * v.span(duration: duration)
        return v.clamped(duration: duration)
    }

    /// Scrolls by a fraction of the visible span (positive = later in the clip).
    func panned(byFractionOfSpan f: Double, duration: Double) -> TimelineViewport {
        var v = self
        v.start += f * span(duration: duration)
        return v.clamped(duration: duration)
    }

    /// Scrolls the minimum distance needed to bring `t` into view, with a little margin so
    /// the playhead doesn't sit welded to the edge.
    func scrolledToReveal(_ t: Double, duration: Double, margin: Double = 0.1) -> TimelineViewport {
        let span = span(duration: duration)
        guard span < duration else { return clamped(duration: duration) }
        var v = self
        let pad = span * min(max(margin, 0), 0.4)
        if t < start + pad { v.start = t - pad }
        else if t > start + span - pad { v.start = t - span + pad }
        return v.clamped(duration: duration)
    }
}
