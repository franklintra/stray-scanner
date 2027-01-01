//
//  ConfidenceEncoder.swift
//  StrayScanner
//
//  Created by Kenneth Blomqvist on 3/13/21.
//  Copyright © 2021 Stray Robots. All rights reserved.
//

import Foundation
import CoreImage

class ConfidenceEncoder {
    enum Status {
        case allGood
        case encodingError
    }
    private let baseDirectory: URL
    private let ciContext: CIContext
    public var status: Status = Status.allGood

    init(outDirectory: URL) {
        self.baseDirectory = outDirectory
        self.ciContext = CIContext()
        do {
            try FileManager.default.createDirectory(at: outDirectory.absoluteURL, withIntermediateDirectories: true, attributes: nil)
        } catch let error {
            print("Could not create confidence folder. \(error.localizedDescription)")
            status = Status.encodingError
        }
    }

    /// Returns false when the image is not on the disk.
    func encodeFrame(frame: CVPixelBuffer, frameNumber: Int) -> Bool {
        guard CVPixelBufferGetPixelFormatType(frame) == kCVPixelFormatType_OneComponent8,
              let colorSpace = CGColorSpace(name: CGColorSpace.extendedGray) else {
            print("Could not encode confidence image \(frameNumber).")
            return false
        }
        let image = CIImage(cvPixelBuffer: frame)
        do {
            try self.ciContext.writePNGRepresentation(of: image, to: path(frameNumber), format: CIFormat.L8, colorSpace: colorSpace)
            return true
        } catch let error {
            print("Could not save confidence value. \(error.localizedDescription)")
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
}
