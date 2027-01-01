//
//  DatasetEncoder.swift
//  StrayScanner
//
//  Created by Kenneth Blomqvist on 1/2/21.
//  Copyright © 2021 Stray Robots. All rights reserved.
//

import Foundation
import ARKit
import AVFoundation
import CryptoKit
import CoreMotion

/// What one saved frame needs from an ARFrame. ARKit has few frames, so the ARFrame itself is not kept.
struct FrameSample {
    struct Tracking {
        let state: String
        let reason: String
        var isLimited: Bool { state != "normal" }
    }

    var image: CVPixelBuffer
    var depth: CVPixelBuffer
    var confidence: CVPixelBuffer
    var timestamp: TimeInterval
    var cameraTransform: simd_float4x4
    var intrinsics: simd_float3x3
    var tracking: Tracking
    var distortionCenter: CGPoint?
    var distortionTable: Data?
}

extension FrameSample {
    /// Nil when the frame has no depth or no confidence, because then it cannot have all its files.
    init?(frame: ARFrame) {
        guard let sceneDepth = frame.sceneDepth, let confidenceMap = sceneDepth.confidenceMap else { return nil }
        let calibration = frame.capturedDepthData?.cameraCalibrationData
        self.init(
            image: frame.capturedImage,
            depth: sceneDepth.depthMap,
            confidence: confidenceMap,
            timestamp: frame.timestamp,
            cameraTransform: frame.camera.transform,
            intrinsics: frame.camera.intrinsics,
            tracking: Tracking(frame.camera.trackingState),
            distortionCenter: calibration?.lensDistortionCenter,
            distortionTable: calibration?.lensDistortionLookupTable
        )
    }
}

extension FrameSample.Tracking {
    init(_ trackingState: ARCamera.TrackingState) {
        switch trackingState {
            case .normal:
                self.init(state: "normal", reason: "")
            case .notAvailable:
                self.init(state: "notAvailable", reason: "")
            case .limited(let reason):
                self.init(state: "limited", reason: FrameSample.Tracking.name(reason))
        }
    }

    private static func name(_ reason: ARCamera.TrackingState.Reason) -> String {
        switch reason {
            case .initializing: return "initializing"
            case .excessiveMotion: return "excessiveMotion"
            case .insufficientFeatures: return "insufficientFeatures"
            case .relocalizing: return "relocalizing"
            @unknown default: return "unknown"
        }
    }
}

/// Call `add`, `setMesh`, `finish` and `cancel` on the main thread. Call `finish` or `cancel`, and only once.
class DatasetEncoder {
    enum Status {
        case allGood
        case videoEncodingError
        case directoryCreationError
    }
    private let rgbEncoder: VideoEncoder
    private let depthEncoder: DepthEncoder
    private let confidenceEncoder: ConfidenceEncoder
    private let datasetDirectory: URL
    private let odometryEncoder: OdometryEncoder
    private let trackingEncoder: TrackingEncoder
    private let imuEncoder: IMUEncoder
    private let distortionEncoder: DistortionEncoder
    private let pointCloudBuilder = PointCloudBuilder()
    private let frameInterval: Int // Only save every frameInterval-th frame.
    /// More than the frames that can wait, so a few failures while the app goes to the background are no error.
    private static let maximumFailedImages = 5
    private let encodingSemaphore = DispatchSemaphore(value: 3) // Limit the camera buffers that wait.
    public let id: UUID
    public let rgbFilePath: URL // Relative to app document directory.
    public let depthFilePath: URL // Relative to app document directory.
    public let cameraMatrixPath: URL
    public let odometryPath: URL
    public let imuPath: URL
    private let queue = DispatchQueue(label: "encoderQueue", autoreleaseFrequency: .workItem)

    // Main thread only.
    private var currentFrame: Int = -1
    private var isOpen = true

    // `queue` only.
    private var savedFrames: Int = 0
    private var failedImages: Int = 0 // In a row.
    private var limitedFrames: Int = 0
    private var firstTimestamp: TimeInterval?
    private var lastTimestamp: TimeInterval = 0
    private var lastIntrinsics: simd_float3x3?
    private var depthSize: (width: Int, height: Int) = (0, 0)
    private var meshParts: [MeshPart] = []

    // Any thread, behind `lock`.
    private let lock = NSLock()
    private var firstError: Status?
    private var isIMUOpen = true
    private var latestAccelerometerData: (timestamp: Double, data: simd_double3)?
    private var latestGyroscopeData: (timestamp: Double, data: simd_double3)?

    /// The first error. A later success never hides it.
    public var status: Status {
        lock.lock()
        defer { lock.unlock() }
        return firstError ?? .allGood
    }

    convenience init(arConfiguration: ARWorldTrackingConfiguration, fpsDivider: Int = 1) {
        let resolution = arConfiguration.videoFormat.imageResolution
        self.init(width: resolution.width, height: resolution.height, fpsDivider: fpsDivider)
    }

    init(width: CGFloat, height: CGFloat, fpsDivider: Int = 1, codec: AVVideoCodecType = .hevc) {
        let divider = max(fpsDivider, 1)
        self.frameInterval = divider
        let directory = DatasetEncoder.createDirectory()
        self.id = directory.id
        self.datasetDirectory = directory.url
        self.rgbFilePath = datasetDirectory.appendingPathComponent("rgb.mp4")
        self.rgbEncoder = VideoEncoder(file: self.rgbFilePath, width: width, height: height, framesPerSecond: 60 / divider, codec: codec)
        self.depthFilePath = datasetDirectory.appendingPathComponent("depth", isDirectory: true)
        self.depthEncoder = DepthEncoder(outDirectory: self.depthFilePath)
        let confidenceFilePath = datasetDirectory.appendingPathComponent("confidence", isDirectory: true)
        self.confidenceEncoder = ConfidenceEncoder(outDirectory: confidenceFilePath)
        self.cameraMatrixPath = datasetDirectory.appendingPathComponent("camera_matrix.csv", isDirectory: false)
        self.odometryPath = datasetDirectory.appendingPathComponent("odometry.csv", isDirectory: false)
        self.odometryEncoder = OdometryEncoder(url: self.odometryPath)
        self.trackingEncoder = TrackingEncoder(url: datasetDirectory.appendingPathComponent("tracking.csv", isDirectory: false))
        self.imuPath = datasetDirectory.appendingPathComponent("imu.csv", isDirectory: false)
        self.imuEncoder = IMUEncoder(url: self.imuPath)
        self.distortionEncoder = DistortionEncoder(datasetDirectory: datasetDirectory)

        if !directory.isCreated || depthEncoder.status != .allGood || confidenceEncoder.status != .allGood {
            report(.directoryCreationError)
        } else if rgbEncoder.status != .allGood || odometryEncoder.hasFailed {
            report(.videoEncodingError)
        }
    }

    /// Returns true only if this frame will be saved. Only a full disk or a broken encoder can still
    /// lose it after that, and then it is missing from every file.
    @discardableResult
    func add(frame: ARFrame) -> Bool {
        return add { FrameSample(frame: frame) }
    }

    /// The closure runs only for a frame that is due.
    func add(_ makeSample: () -> FrameSample?) -> Bool {
        currentFrame += 1
        guard isOpen, currentFrame % frameInterval == 0, status == .allGood, let sample = makeSample() else { return false }
        // Drop the frame if the encoding is late, so that ARKit gets its buffers back.
        guard encodingSemaphore.wait(timeout: .now()) == .success else { return false }
        queue.async {
            self.save(sample)
            self.encodingSemaphore.signal()
        }
        return true
    }

    /// Frame k of every file must be the same moment, so a frame gets its number only when the files
    /// that can fail have it.
    private func save(_ sample: FrameSample) {
        guard status == .allGood else { return }
        let frameNumber = savedFrames
        let hasImages = depthEncoder.encodeFrame(frame: sample.depth, frameNumber: frameNumber)
            && confidenceEncoder.encodeFrame(frame: sample.confidence, frameNumber: frameNumber)
        failedImages = hasImages ? 0 : failedImages + 1
        guard hasImages, rgbEncoder.add(frame: VideoEncoderInput(buffer: sample.image, time: sample.timestamp)) else {
            depthEncoder.removeFrame(frameNumber)
            confidenceEncoder.removeFrame(frameNumber)
            // A video that is only too slow skips a frame without an error.
            if rgbEncoder.status != .allGood || failedImages >= DatasetEncoder.maximumFailedImages {
                report(.videoEncodingError)
            }
            return
        }
        savedFrames += 1
        if !odometryEncoder.add(timestamp: sample.timestamp, transform: sample.cameraTransform, intrinsics: sample.intrinsics,
                                distortionCenter: sample.distortionCenter, currentFrame: frameNumber) {
            report(.videoEncodingError)
        }
        trackingEncoder.add(sample.tracking, currentFrame: frameNumber)
        if let table = sample.distortionTable {
            distortionEncoder.add(lookupTable: table, currentFrame: frameNumber)
        }
        if sample.tracking.isLimited {
            limitedFrames += 1
        }
        firstTimestamp = firstTimestamp ?? sample.timestamp
        lastTimestamp = sample.timestamp
        lastIntrinsics = sample.intrinsics
        depthSize = (CVPixelBufferGetWidth(sample.depth), CVPixelBufferGetHeight(sample.depth))
        pointCloudBuilder.add(sample)
    }

    func addRawAccelerometer(data: CMAccelerometerData) {
        let acceleration = simd_double3(data.acceleration.x, data.acceleration.y, data.acceleration.z)
        lock.lock()
        defer { lock.unlock() }
        latestAccelerometerData = (timestamp: data.timestamp, data: acceleration)
        tryWritingIMUData()
    }

    func addRawGyroscope(data: CMGyroData) {
        let rotationRate = simd_double3(data.rotationRate.x, data.rotationRate.y, data.rotationRate.z)
        lock.lock()
        defer { lock.unlock() }
        latestGyroscopeData = (timestamp: data.timestamp, data: rotationRate)
        tryWritingIMUData()
    }

    private func tryWritingIMUData() {
        guard
            isIMUOpen,
            let accelerometer = latestAccelerometerData,
            let gyroscope = latestGyroscopeData
        else {
            return
        }

        // Write the row to the CSV with the most recent timestamp
        let timestamp = max(accelerometer.timestamp, gyroscope.timestamp)
        imuEncoder.add(
            timestamp: timestamp,
            linear: accelerometer.data,
            angular: gyroscope.data
        )

        // Clear the buffers after writing
        latestAccelerometerData = nil
        latestGyroscopeData = nil
    }

    /// Call it once, just before `finish`. The anchors are copied before it returns.
    func setMesh(_ anchors: [ARMeshAnchor]) {
        setMeshParts(anchors.compactMap { MeshPart(anchor: $0) })
    }

    func setMeshParts(_ parts: [MeshPart]) {
        queue.async { self.meshParts = parts }
    }

    /// Returns at once. Calls back on the main queue when every file is complete on the disk.
    func finish(completion: @escaping (DatasetEncoder.Status) -> Void) {
        guard close() else { return }
        queue.async {
            self.closeTextFiles()
            self.writeIntrinsics()
            self.rgbEncoder.finish {
                self.queue.async {
                    if self.rgbEncoder.status != .allGood {
                        self.report(.videoEncodingError)
                    }
                    self.writeExtraFiles()
                    let status = self.status
                    DispatchQueue.main.async { completion(status) }
                }
            }
        }
    }

    /// Stops and deletes the folder.
    func cancel() {
        guard close() else { return }
        queue.async {
            self.rgbEncoder.cancel()
            self.closeTextFiles()
            do {
                try FileManager.default.removeItem(at: self.datasetDirectory)
            } catch let error {
                print("Could not delete the recording. \(error.localizedDescription)")
            }
        }
    }

    private func close() -> Bool {
        guard isOpen else {
            print("The recording is already finished or cancelled.")
            return false
        }
        isOpen = false
        return true
    }

    private func closeTextFiles() {
        odometryEncoder.done()
        trackingEncoder.done()
        lock.lock()
        isIMUOpen = false
        imuEncoder.done()
        lock.unlock()
    }

    private func report(_ error: Status) {
        lock.lock()
        defer { lock.unlock() }
        if firstError == nil {
            firstError = error
        }
    }

    /// The recording is valid without these files, so a failure is only logged.
    private func writeExtraFiles() {
        var cloud: PointCloudBuilder.Summary?
        do {
            cloud = try pointCloudBuilder.finish(to: datasetDirectory.appendingPathComponent("pointcloud.ply"))
        } catch let error {
            print("Could not write pointcloud.ply. \(error.localizedDescription)")
        }

        var mesh: WorldMesh?
        let worldMesh = WorldMesh(parts: meshParts)
        meshParts = []
        if !worldMesh.faces.isEmpty {
            do {
                try PLYWriter.write(mesh: worldMesh, to: datasetDirectory.appendingPathComponent("mesh.ply"))
                mesh = worldMesh
            } catch let error {
                print("Could not write mesh.ply. \(error.localizedDescription)")
            }
        }

        let readme = ScanReadme(
            deviceModel: ScanReadme.currentDeviceModel(),
            systemVersion: ScanReadme.currentSystemVersion(),
            appVersion: ScanReadme.currentAppVersion(),
            fpsSetting: 60 / frameInterval,
            frameCount: savedFrames,
            limitedFrameCount: limitedFrames,
            duration: lastTimestamp - (firstTimestamp ?? lastTimestamp),
            imageWidth: Int(rgbEncoder.width),
            imageHeight: Int(rgbEncoder.height),
            depthWidth: depthSize.width,
            depthHeight: depthSize.height,
            pointCount: cloud?.pointCount ?? 0,
            isPointCloudFull: cloud?.isFull ?? false,
            meshFaceCount: mesh?.faces.count ?? 0,
            meshHasClasses: mesh?.classes != nil,
            hasDistortion: FileManager.default.fileExists(atPath: datasetDirectory.appendingPathComponent("distortion").path)
        )
        do {
            try readme.text.write(to: datasetDirectory.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        } catch let error {
            print("Could not write README.md. \(error.localizedDescription)")
        }
    }

    private func writeIntrinsics() {
        if let cameraMatrix = lastIntrinsics {
            let rows = cameraMatrix.transpose.columns
            var csv: [String] = []
            for row in [rows.0, rows.1, rows.2] {
                let csvLine = "\(row.x), \(row.y), \(row.z)"
                csv.append(csvLine)
            }
            let contents = csv.joined(separator: "\n")
            do {
                try contents.write(to: self.cameraMatrixPath, atomically: true, encoding: String.Encoding.utf8)
            } catch let error {
                print("Could not write camera matrix. \(error.localizedDescription)")
            }
        }
    }

    static private func createDirectory() -> (id: UUID, url: URL, isCreated: Bool) {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        var id: UUID
        var directory: URL
        repeat {
            // The folder name is only a part of the hash, so two recordings can clash.
            id = UUID()
            directory = URL(fileURLWithPath: hashUUID(id: id), relativeTo: documents)
        } while FileManager.default.fileExists(atPath: directory.path)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: nil)
            return (id, directory, true)
        } catch let error as NSError {
            print("Error creating directory. \(error), \(error.userInfo)")
            return (id, directory, false)
        }
    }

    static private func hashUUID(id: UUID) -> String {
        var hasher: SHA256 = SHA256()
        hasher.update(data: id.uuidString.data(using: .ascii)!)
        let digest = hasher.finalize()
        var string = ""
        digest.makeIterator().prefix(5).forEach { (byte: UInt8) in
            string += String(format: "%02x", byte)
        }
        return string
    }
}
