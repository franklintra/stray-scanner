//
//  OdometryEncoder.swift
//  StrayScanner
//
//  Created by Kenneth Blomqvist on 1/31/21.
//  Copyright © 2021 Stray Robots. All rights reserved.
//

import Foundation
import CoreGraphics
import simd

/// A text file that grows line by line. A failure is remembered and never stops the app.
final class LineFile {
    private let url: URL
    private var fileHandle: FileHandle?
    private(set) var hasFailed = false

    init(url: URL, header: String) {
        self.url = url
        do {
            try Data((header + "\n").utf8).write(to: url)
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd()
            fileHandle = handle
        } catch let error {
            fail(error)
        }
    }

    @discardableResult
    func write(_ line: String) -> Bool {
        guard !hasFailed, let fileHandle = fileHandle else { return false }
        do {
            try fileHandle.write(contentsOf: Data((line + "\n").utf8))
            return true
        } catch let error {
            fail(error)
            return false
        }
    }

    func close() {
        do {
            try fileHandle?.close()
        } catch let error {
            fail(error)
        }
        fileHandle = nil
    }

    private func fail(_ error: Error) {
        hasFailed = true
        print("Can't write \(url.lastPathComponent). \(error.localizedDescription)")
    }
}

class OdometryEncoder {
    private let q_AC = simd_quatf(ix: 1.0, iy: 0.0, iz: 0.0, r: 0.0)
    private let file: LineFile
    var hasFailed: Bool { file.hasFailed }

    init(url: URL) {
        file = LineFile(url: url, header: "timestamp, frame, x, y, z, qx, qy, qz, qw, fx, fy, cx, cy, distortion_center_x, distortion_center_y")
    }

    func add(timestamp: TimeInterval, transform: simd_float4x4, intrinsics: simd_float3x3, distortionCenter: CGPoint?, currentFrame: Int) -> Bool {
        let xyz = transform.columns.3
        let q_WA = simd_quatf(transform)
        let q: simd_float4 = (q_WA * q_AC).vector
        let frameNumber = String(format: "%06d", currentFrame)

        let fx = intrinsics.columns.0.x
        let fy = intrinsics.columns.1.y
        let cx = intrinsics.columns.2.x
        let cy = intrinsics.columns.2.y

        let dcx = distortionCenter.map { "\($0.x)" } ?? ""
        let dcy = distortionCenter.map { "\($0.y)" } ?? ""

        return file.write("\(timestamp), \(frameNumber), \(xyz.x), \(xyz.y), \(xyz.z), \(q.x), \(q.y), \(q.z), \(q.w), \(fx), \(fy), \(cx), \(cy), \(dcx), \(dcy)")
    }

    func done() {
        file.close()
    }
}

/// Writes tracking.csv: how far ARKit trusts the pose of each saved frame.
final class TrackingEncoder {
    private let file: LineFile

    init(url: URL) {
        file = LineFile(url: url, header: "frame, tracking_state, reason")
    }

    func add(_ tracking: FrameSample.Tracking, currentFrame: Int) {
        file.write("\(String(format: "%06d", currentFrame)), \(tracking.state), \(tracking.reason)")
    }

    func done() {
        file.close()
    }
}
