//
//  DepthEncoder.swift
//  StrayScanner
//
//  Created by Kenneth Blomqvist on 1/24/21.
//  Copyright © 2021 Stray Robots. All rights reserved.
//

import Foundation
import CoreImage
import UIKit

class DepthEncoder {
    enum Status {
        case allGood
        case frameEncodingError
    }
    private let baseDirectory: URL
    public var status: Status = Status.allGood

    init(outDirectory: URL) {
        self.baseDirectory = outDirectory
        do {
            try FileManager.default.createDirectory(at: outDirectory.absoluteURL, withIntermediateDirectories: true, attributes: nil)
        } catch let error {
            print("Could not create folder. \(error.localizedDescription)")
            status = Status.frameEncodingError
        }
    }

    /// Returns false when the image is not on the disk.
    func encodeFrame(frame: CVPixelBuffer, frameNumber: Int) -> Bool {
        guard let data = self.convert(frame: frame), !data.isEmpty else {
            print("Could not encode depth image \(frameNumber).")
            return false
        }
        do {
            try data.write(to: path(frameNumber))
            return true
        } catch let error {
            print("Could not save depth image \(frameNumber). \(error.localizedDescription)")
            return false
        }
    }

    func removeFrame(_ frameNumber: Int) {
        try? FileManager.default.removeItem(at: path(frameNumber))
    }

    private func path(_ frameNumber: Int) -> URL {
        let filename = String(format: "%06d", frameNumber)
        return self.baseDirectory.absoluteURL.appendingPathComponent(filename, isDirectory: false).appendingPathExtension("png")
    }

    private func convert(frame: CVPixelBuffer) -> Data? {
        guard CVPixelBufferGetPixelFormatType(frame) == kCVPixelFormatType_DepthFloat32 else { return nil }
        let height = CVPixelBufferGetHeight(frame)
        let width = CVPixelBufferGetWidth(frame)
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(frame) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(frame)

        // PngEncoder reads the values without row padding.
        var values = [Float32](repeating: 0, count: width * height)
        values.withUnsafeMutableBytes { target in
            for row in 0..<height {
                let source = UnsafeRawBufferPointer(start: base + row * bytesPerRow, count: width * 4)
                UnsafeMutableRawBufferPointer(rebasing: target[(row * width * 4)...]).copyMemory(from: source)
            }
        }
        return values.withUnsafeMutableBufferPointer { pointer -> Data? in
            let encoder: PngEncoder? = PngEncoder(depth: pointer.baseAddress, width: Int32(width), height: Int32(height))
            return encoder?.fileContents()
        }
    }
}
