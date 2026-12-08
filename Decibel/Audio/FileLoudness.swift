import AVFoundation
import UniformTypeIdentifiers
import Foundation

/// Measures a whole audio or video file at once (as fast as it decodes), with the same meter as live.
enum FileLoudness {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Kinds Decibel takes: anything AVFoundation plays with sound in it.
    static func accepts(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return type.conforms(to: .audiovisualContent)
    }

    /// `progress` gets 0…1 now and then, off the main thread.
    static func measure(_ url: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> LoudnessReading {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw Failure(message: L("This file has no sound."))
        }
        let duration = try await asset.load(.duration).seconds
        let formats = try await track.load(.formatDescriptions)
        guard let asbd = formats.first.flatMap({ CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }),
              asbd.mSampleRate > 0 else {
            throw Failure(message: L("Decibel can't read this file's sound."))
        }
        let rate = asbd.mSampleRate
        let channels = Int(max(1, asbd.mChannelsPerFrame))

        return try await Task.detached(priority: .userInitiated) {
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
                AVSampleRateKey: rate,
                AVNumberOfChannelsKey: channels,
            ])
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw Failure(message: L("Decibel can't read this file's sound.")) }
            reader.add(output)
            guard reader.startReading() else {
                throw Failure(message: reader.error?.localizedDescription ?? L("Decibel can't read this file's sound."))
            }

            let meter = LoudnessMeter(sampleRate: rate)
            var last: LoudnessReading?
            meter.onUpdate = { last = $0 }
            var lastReport = -1.0
            while let buffer = output.copyNextSampleBuffer() {
                try Task.checkCancellation()
                guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
                var length = 0
                var pointer: UnsafeMutablePointer<CChar>?
                guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length,
                                                  dataPointerOut: &pointer) == noErr, let pointer else { continue }
                let frames = length / (MemoryLayout<Float>.size * channels)
                pointer.withMemoryRebound(to: Float.self, capacity: frames * channels) { samples in
                    meter.process(frameCount: frames, channelCount: channels) { c, i in samples[i * channels + c] }
                }
                if duration > 0 {
                    let done = min(1, CMSampleBufferGetPresentationTimeStamp(buffer).seconds / duration)
                    if done - lastReport >= 0.01 { lastReport = done; progress(done) }
                }
            }
            if reader.status == .failed {
                throw Failure(message: reader.error?.localizedDescription ?? L("Decibel can't read this file's sound."))
            }
            guard meter.secondsNow > 0 else { throw Failure(message: L("This file has no sound.")) }
            progress(1)
            // The whole file: the final integrated value, range and peaks, not the last 100 ms update's.
            return LoudnessReading(momentary: last?.momentary, shortTerm: last?.shortTerm,
                                   integrated: meter.integratedNow, maxMomentary: last?.maxMomentary,
                                   shortTermMax: meter.shortTermMaxNow, range: meter.rangeNow,
                                   truePeak: meter.truePeakNow, seconds: meter.secondsNow, curve: meter.curveNow)
        }.value
    }
}
