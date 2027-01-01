//
//  VideoEncoder.swift
//  StrayScanner
//
//  Created by Kenneth Blomqvist on 12/30/20.
//  Copyright © 2020 Stray Robots. All rights reserved.
//

import Foundation
import AVFoundation
import CoreVideo

struct VideoEncoderInput {
    let buffer: CVPixelBuffer
    let time: TimeInterval // Relative to boot time.
}

/// Not thread safe: call `add`, `finish` and `cancel` from one queue.
class VideoEncoder {
    enum EncodingStatus {
        case allGood
        case error
    }

    // 90 kHz keeps the real frame times to about 0.01 ms.
    private static let timeScale: CMTimeScale = 90_000
    private static let readyTimeout: TimeInterval = 1.0
    /// If the app dies, the video loses about this much at its end. Without fragments, all of it is lost.
    private static let fragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)

    private var videoWriter: AVAssetWriter?
    private var videoWriterInput: AVAssetWriterInput?
    private var videoAdapter: AVAssetWriterInputPixelBufferAdaptor?
    private var firstTime: TimeInterval?
    private var lastTicks: Int64 = -1
    public let width: CGFloat
    public let height: CGFloat
    public let filePath: URL
    public private(set) var status: EncodingStatus = EncodingStatus.allGood

    init(file: URL, width: CGFloat, height: CGFloat, framesPerSecond: Int, codec: AVVideoCodecType = .hevc) {
        self.filePath = file
        self.width = width
        self.height = height
        initializeFile(framesPerSecond: framesPerSecond, codec: codec)
    }

    /// The iPhone camera app films 1080p30 HEVC at about 8 Mbit/s, which is 0.13 bit per pixel. The
    /// textures of the 3D model come from this video, so it gets 0.17 bit per pixel at 30 fps.
    /// Consecutive frames look more alike at a higher rate and less alike at a lower one, so the
    /// bitrate follows the square root of the rate: for 1920x1440, about 20 Mbit/s (150 MB a minute)
    /// at 60 fps, 14 at 30 fps, 6 at 5 fps and 3 at 1 fps.
    static func bitrate(width: CGFloat, height: CGFloat, framesPerSecond: Int) -> Int {
        let bitsPerSecondAt30 = Double(width * height) * 0.17 * 30.0
        return Int(bitsPerSecondAt30 * (Double(max(framesPerSecond, 1)) / 30.0).squareRoot())
    }

    /// Returns false when the frame is not in the video.
    func add(frame: VideoEncoderInput) -> Bool {
        guard status == .allGood, let writer = videoWriter, let input = videoWriterInput, let adapter = videoAdapter else {
            return false
        }
        guard waitUntilReady(input, writer) else {
            if writer.status != .writing {
                fail("The video writer stopped.", writer.error)
            } else {
                print("The video encoder is too slow. A frame is skipped.")
            }
            return false
        }
        let start = firstTime ?? frame.time
        let ticks = max(Int64(((frame.time - start) * Double(VideoEncoder.timeScale)).rounded()), lastTicks + 1)
        guard adapter.append(frame.buffer, withPresentationTime: CMTime(value: ticks, timescale: VideoEncoder.timeScale)) else {
            fail("Pixel buffer could not be appended.", writer.error)
            return false
        }
        firstTime = start
        lastTicks = ticks
        return true
    }

    /// Calls back, on any queue, when the file is complete or has failed.
    func finish(completion: @escaping () -> Void) {
        guard let writer = videoWriter, writer.status == .writing else {
            fail("The video cannot be finished.", videoWriter?.error)
            completion()
            return
        }
        guard firstTime != nil else {
            writer.cancelWriting()
            fail("The video has no frame.", nil)
            completion()
            return
        }
        videoWriterInput?.markAsFinished()
        writer.finishWriting {
            if writer.status != .completed {
                self.fail("The video could not be finished.", writer.error)
            }
            completion()
        }
    }

    func cancel() {
        if videoWriter?.status == .writing {
            videoWriter?.cancelWriting()
        }
        status = .error
    }

    private func initializeFile(framesPerSecond: Int, codec: AVVideoCodecType) {
        do {
            let writer = try AVAssetWriter(outputURL: self.filePath, fileType: .mp4)
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: outputSettings(for: writer, framesPerSecond: framesPerSecond, codec: codec))
            input.expectsMediaDataInRealTime = true
            input.mediaTimeScale = VideoEncoder.timeScale
            input.performsMultiPassEncodingIfSupported = false
            let adapter = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
            guard writer.canAdd(input) else {
                fail("Can't add the video input.", writer.error)
                return
            }
            writer.add(input)
            writer.movieFragmentInterval = VideoEncoder.fragmentInterval
            guard writer.startWriting() else {
                fail("Can't start the video writer.", writer.error)
                return
            }
            writer.startSession(atSourceTime: .zero)
            videoWriter = writer
            videoWriterInput = input
            videoAdapter = adapter
        } catch let error {
            fail("Creating AVAssetWriter failed.", error)
        }
    }

    private func outputSettings(for writer: AVAssetWriter, framesPerSecond: Int, codec: AVVideoCodecType) -> [String: Any] {
        let basic: [String: Any] = [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: Int(self.width),
            AVVideoHeightKey: Int(self.height)
        ]
        var full = basic
        full[AVVideoCompressionPropertiesKey] = [
            AVVideoAverageBitRateKey: VideoEncoder.bitrate(width: width, height: height, framesPerSecond: framesPerSecond),
            AVVideoExpectedSourceFrameRateKey: framesPerSecond,
            // Frames are stored in capture order, so that sample k is frame k for every reader.
            AVVideoAllowFrameReorderingKey: false
        ] as [String: Any]
        // AVAssetWriterInput raises an exception for a setting that the encoder does not have.
        return writer.canApply(outputSettings: full, forMediaType: .video) ? full : basic
    }

    private func waitUntilReady(_ input: AVAssetWriterInput, _ writer: AVAssetWriter) -> Bool {
        let deadline = Date().addingTimeInterval(VideoEncoder.readyTimeout)
        while writer.status == .writing && !input.isReadyForMoreMediaData {
            guard Date() < deadline else { return false }
            Thread.sleep(forTimeInterval: 0.005)
        }
        return writer.status == .writing
    }

    private func fail(_ message: String, _ error: Error?) {
        print("\(message) \(error?.localizedDescription ?? "")")
        status = .error
    }
}
