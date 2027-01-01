//
//  RecordSessionViewController.swift
//  Stray Scanner
//
//  Created by Kenneth Blomqvist on 11/28/20.
//  Copyright © 2020 Stray Robots. All rights reserved.
//

import Foundation
import UIKit
import Metal
import ARKit
import CoreData
import CoreMotion

let FpsDividers: [Int] = [1, 2, 4, 12, 60]
let AvailableFpsSettings: [Int] = FpsDividers.map { Int(60 / $0) }
let FpsUserDefaultsKey: String = "FPS"

class MetalView : UIView {
    override class var layerClass: AnyClass {
        get {
            return CAMetalLayer.self
        }
    }
    override var layer: CAMetalLayer {
        return super.layer as! CAMetalLayer
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // A scale of 3 costs more than twice the pixels of a scale of 2, and the phone gets hot.
        let scale = min(max(traitCollection.displayScale, 1), 2)
        let size = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        guard size.width > 0, size.height > 0 else { return }
        layer.contentsScale = scale
        layer.drawableSize = size
    }
}

class RecordSessionViewController : UIViewController, ARSessionDelegate {
    private enum State {
        case ready
        case recording
        case saving
        case finished
    }

    private enum StopReason {
        case button
        case leftScreen
        case interrupted
        case lowSpace
        case encoderError
    }

    private struct NewRecording {
        let id: UUID
        let createdAt: Date
        let duration: TimeInterval
        let rgbFilePath: String
        let depthFilePath: String
    }

    private static let storageCheckInterval = 5
    private static let doubleTapDelay: TimeInterval = 0.6

    private var state = State.ready
    private var unsupported: Bool = false
    private var arConfiguration: ARWorldTrackingConfiguration?
    private let session = ARSession()
    private var isSessionRunning = false
    private var isClosed = false
    private let motionManager = CMMotionManager()
    private var renderer: CameraRenderer?
    private var coverage: CoverageTracker?
    private var showsOverlay = true
    private var updateLabelTimer: Timer?
    private var ticks = 0
    private var startedRecording: Date?
    private var lastRecordTap: TimeInterval = 0
    private var dataContext: NSManagedObjectContext?
    private var datasetEncoder: DatasetEncoder?
    private var hasSavedFrame = false
    private let imuOperationQueue = OperationQueue()
    private var chosenFpsSetting: Int = 0
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    private var trackingHint: String?
    private var storageHint: String?
    private let hintBanner = HintBanner(frame: .zero)
    private let coveragePanel = CoveragePanel(frame: .zero)
    private let overlayButton = UIButton(type: .system)
    @IBOutlet private var rgbView: MetalView!
    @IBOutlet private var depthView: MetalView!
    @IBOutlet private var recordButton: RecordButton!
    @IBOutlet private var timeLabel: UILabel!
    @IBOutlet weak var fpsButton: UIButton!
    var dismissFunction: Optional<() -> Void> = Optional.none
    
    func setDismissFunction(_ fn: Optional<() -> Void>) {
        self.dismissFunction = fn
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        self.chosenFpsSetting = UserDefaults.standard.integer(forKey: FpsUserDefaultsKey)
        updateFpsSetting()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        if let appDelegate = UIApplication.shared.delegate as? AppDelegate {
            self.dataContext = appDelegate.persistentContainer.newBackgroundContext()
        }
        self.renderer = CameraRenderer(rgbLayer: rgbView.layer, depthLayer: depthView.layer)

        depthView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(viewTapped)))
        rgbView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(viewTapped)))
        
        setViewProperties()
        addOverlayControls()
        updateControls()
        session.delegate = self

        recordButton.setCallback { [weak self] in
            self?.recordButtonTapped()
        }
        fpsButton.layer.masksToBounds = true
        fpsButton.layer.cornerRadius = 12.0
        
        imuOperationQueue.qualityOfService = .userInitiated
        imuOperationQueue.maxConcurrentOperationCount = 1

        NotificationCenter.default.addObserver(self, selector: #selector(appDidEnterBackground),
                                               name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    // Not viewWillDisappear: a swipe back that the user cancels calls that one too.
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        screenDidClose()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isClosed = false
        startSession()
        checkStorage()
    }

    /// Saves a recording that still runs.
    func screenDidClose() {
        isClosed = true
        finishRecording(.leftScreen)
        session.pause()
        isSessionRunning = false
    }

    private func startSession() {
        guard !isSessionRunning else { return }
        let config = ARWorldTrackingConfiguration()
        arConfiguration = config
        if !ARWorldTrackingConfiguration.isSupported || !ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            print("AR is not supported.")
            unsupported = true
        } else {
            config.frameSemantics.insert(.sceneDepth)
            if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
                config.sceneReconstruction = .mesh
            }
            runFromScratch(config)
            isSessionRunning = true
        }
    }

    /// The phone can be in another room since the last run, and then the old mesh is at a wrong place.
    private func runFromScratch(_ configuration: ARWorldTrackingConfiguration) {
        session.run(configuration, options: [.resetTracking, .removeExistingAnchors, .resetSceneReconstruction])
    }
    
    private func startRawIMU(_ encoder: DatasetEncoder) {
        if self.motionManager.isAccelerometerAvailable {
            self.motionManager.accelerometerUpdateInterval = 1.0 / 1200.0 // Set update rate
            self.motionManager.startAccelerometerUpdates(to: imuOperationQueue) { (data, error) in
                guard let data = data else {
                    if let error = error {
                        print("Error retrieving accelerometer data: \(error.localizedDescription)")
                    }
                    return
                }
                encoder.addRawAccelerometer(data: data)
            }
        } else {
            print("Accelerometer not available on this device.")
        }

        if self.motionManager.isGyroAvailable {
            self.motionManager.gyroUpdateInterval = 1.0 / 1200.0 // Set update rate
            self.motionManager.startGyroUpdates(to: imuOperationQueue) { (data, error) in
                guard let data = data else {
                    if let error = error {
                        print("Error retrieving gyroscope data: \(error.localizedDescription)")
                    }
                    return
                }
                encoder.addRawGyroscope(data: data)
            }
        } else {
            print("Gyroscope not available on this device.")
        }
    }

    private func stopRawIMU() {
        if self.motionManager.isAccelerometerActive {
            self.motionManager.stopAccelerometerUpdates()
        }
        if self.motionManager.isGyroActive {
            self.motionManager.stopGyroUpdates()
        }
    }

    // MARK: Recording
    
    private func recordButtonTapped() {
        let now = CACurrentMediaTime()
        guard now - lastRecordTap >= RecordSessionViewController.doubleTapDelay else { return }
        lastRecordTap = now
        switch state {
            case .ready:
                startRecording()
            case .recording:
                finishRecording(.button)
            case .saving, .finished:
                break
        }
    }

    private func startRecording() {
        guard !unsupported, let configuration = arConfiguration else {
            showUnsupportedAlert()
            return
        }
        if let free = StorageMonitor.freeBytes(), free < StorageMonitor.stopBytes {
            showMessage(title: "Not enough space", message: "Only \(format(bytes: free)) is free. Delete some recordings or other files first.")
            return
        }
        let encoder = DatasetEncoder(arConfiguration: configuration, fpsDivider: FpsDividers[chosenFpsSetting])
        guard case .allGood = encoder.status else {
            encoder.cancel()
            showMessage(title: "Error", message: "The app could not create the files of the recording.")
            return
        }
        datasetEncoder = encoder
        hasSavedFrame = false
        startedRecording = Date()
        state = .recording
        if let renderer = renderer, configuration.sceneReconstruction == .mesh {
            let tracker = CoverageTracker(device: renderer.device, anchors: currentMeshAnchors())
            tracker.onUpdate = { [weak self] snapshot in
                self?.coveragePanel.progress = snapshot.progressText
            }
            coveragePanel.progress = tracker.snapshot.progressText
            coverage = tracker
        }
        UIApplication.shared.isIdleTimerDisabled = true

        updateTime()
        ticks = 0
        updateLabelTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.timerTicked() }
        }
        startRawIMU(encoder)
        updateControls()
    }

    private func timerTicked() {
        updateTime()
        ticks += 1
        if ticks % RecordSessionViewController.storageCheckInterval == 0 {
            checkStorage()
        }
        if let encoder = datasetEncoder {
            // The encoder takes no more frames after an error.
            guard case .allGood = encoder.status else {
                finishRecording(.encoderError)
                return
            }
        }
    }

    /// iOS can take a while to answer, and the main thread draws the camera image.
    private func checkStorage() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let free = StorageMonitor.freeBytes() else { return }
            DispatchQueue.main.async { [weak self] in
                self?.updateStorage(free: free)
            }
        }
    }

    private func updateStorage(free: Int64) {
        storageHint = free < StorageMonitor.warningBytes ? "Low space: \(format(bytes: free)) left" : nil
        updateHints()
        if free < StorageMonitor.stopBytes {
            finishRecording(.lowSpace)
        }
    }

    /// Does nothing when no recording runs. The closures keep the controller alive until the save ends,
    /// also when the user has left the screen.
    private func finishRecording(_ reason: StopReason) {
        guard state == .recording, let encoder = datasetEncoder, let started = startedRecording else { return }
        state = .saving
        let duration = Date().timeIntervalSince(started)
        let anchors = currentMeshAnchors()
        datasetEncoder = nil
        startedRecording = nil
        coverage = nil
        updateLabelTimer?.invalidate()
        updateLabelTimer = nil
        stopRawIMU()
        // Not after the save: another recording can already run then.
        UIApplication.shared.isIdleTimerDisabled = false
        timeLabel.text = "Saving…"
        updateControls()

        guard hasSavedFrame else {
            encoder.cancel()
            recordingDidEnd(message: reason == .leftScreen ? nil : "No image was recorded, so nothing was saved.")
            return
        }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Save recording") { [weak self] in
            self?.endBackgroundTask()
        }
        let recording = NewRecording(id: encoder.id, createdAt: started, duration: duration,
                                     rgbFilePath: encoder.rgbFilePath.relativeString,
                                     depthFilePath: encoder.depthFilePath.relativeString)
        encoder.setMesh(anchors)
        encoder.finish { status in
            var isComplete = false
            if case .allGood = status { isComplete = true }
            self.save(recording) { isSaved in
                self.recordingDidEnd(message: self.endMessage(reason, isComplete: isComplete, isSaved: isSaved))
            }
        }
    }

    private func save(_ recording: NewRecording, completion: @escaping (Bool) -> Void) {
        guard let context = dataContext else {
            completion(false)
            return
        }
        context.perform {
            let isSaved = RecordSessionViewController.insert(recording, in: context)
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: NSNotification.Name("sessionsChanged"), object: nil)
                completion(isSaved)
            }
        }
    }

    private nonisolated static func insert(_ recording: NewRecording, in context: NSManagedObjectContext) -> Bool {
        do {
            let count = try context.count(for: NSFetchRequest<NSManagedObject>(entityName: "Recording"))
            let object = NSEntityDescription.insertNewObject(forEntityName: "Recording", into: context)
            object.setValue(recording.id, forKey: "id")
            object.setValue(recording.duration, forKey: "duration")
            object.setValue(recording.createdAt, forKey: "createdAt")
            object.setValue("Recording \(count)", forKey: "name")
            object.setValue(recording.rgbFilePath, forKey: "rgbFilePath")
            object.setValue(recording.depthFilePath, forKey: "depthFilePath")
            try context.save()
            return true
        } catch let error as NSError {
            print("Could not save recording. \(error), \(error.userInfo)")
            context.rollback()
            return false
        }
    }

    private func endMessage(_ reason: StopReason, isComplete: Bool, isSaved: Bool) -> String? {
        if !isSaved {
            return "The files are on the phone, but the app could not add the recording to the list. Restart the app to find it."
        }
        if !isComplete {
            return "Something went wrong while the files were written. The recording is in the list, but a part of it can be missing."
        }
        switch reason {
            case .button, .leftScreen:
                return nil
            case .interrupted:
                return "The camera was interrupted. What you scanned before that is saved."
            case .lowSpace:
                return "The phone is almost full. What you scanned is saved."
            case .encoderError:
                return "The app could not write more images. What you scanned before that is saved."
        }
    }

    private func recordingDidEnd(message: String?) {
        endBackgroundTask()
        guard !isClosed else {
            state = .ready
            timeLabel.text = "00:00:00"
            updateControls()
            return
        }
        state = .finished
        if let message = message {
            showMessage(title: "Recording stopped", message: message) { [weak self] in
                self?.dismissFunction?()
            }
        } else {
            dismissFunction?()
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    @objc private func appDidEnterBackground() {
        finishRecording(.interrupted)
    }

    private func currentMeshAnchors() -> [ARMeshAnchor] {
        return session.currentFrame?.anchors.compactMap { $0 as? ARMeshAnchor } ?? []
    }

    // MARK: Session

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        if state == .recording {
            if let encoder = datasetEncoder, encoder.add(frame: frame) {
                hasSavedFrame = true
                coverage?.add(frame: frame)
            }
            coverage?.refresh(at: frame.timestamp)
        }
        renderer?.render(frame: frame, coverage: showsOverlay ? coverage?.snapshot.chunks : nil)
    }

    func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
        coverage?.meshChanged(anchors)
    }

    func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
        coverage?.meshChanged(anchors)
    }

    func session(_ session: ARSession, didRemove anchors: [ARAnchor]) {
        coverage?.meshRemoved(anchors)
    }

    func session(_ session: ARSession, cameraDidChangeTrackingState camera: ARCamera) {
        trackingHint = RecordSessionViewController.hint(for: camera.trackingState)
        updateHints()
    }

    func sessionWasInterrupted(_ session: ARSession) {
        finishRecording(.interrupted)
    }

    /// An interruption ends the recording, so there is no earlier world to come back to.
    func sessionShouldAttemptRelocalization(_ session: ARSession) -> Bool {
        return false
    }

    func sessionInterruptionEnded(_ session: ARSession) {
        guard isSessionRunning, let configuration = arConfiguration else { return }
        runFromScratch(configuration)
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        if let arError = error as? ARError, arError.code == .cameraUnauthorized {
            trackingHint = "The app can't use the camera. Allow it in Settings."
        } else {
            trackingHint = error.localizedDescription
        }
        updateHints()
        finishRecording(.interrupted)
    }

    static func hint(for trackingState: ARCamera.TrackingState) -> String? {
        switch trackingState {
            case .normal:
                return nil
            case .notAvailable:
                return "Tracking is not available"
            case .limited(let reason):
                switch reason {
                    case .initializing:
                        return "Starting. Move the phone slowly."
                    case .excessiveMotion:
                        return "Too fast. Slow down."
                    case .insufficientFeatures:
                        return "Not enough light or detail here"
                    case .relocalizing:
                        return "Position lost. Point at a place you already scanned."
                    @unknown default:
                        return "Tracking is limited"
                }
        }
    }

    // MARK: Controls

    private func updateTime() {
        guard let started = self.startedRecording else { return }
        let seconds = Int(Date().timeIntervalSince(started))
        self.timeLabel.text = String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }

    @objc func viewTapped() {
        guard let renderer = renderer else { return }
        renderer.renderMode = renderer.renderMode == .rgb ? .depth : .rgb
        rgbView.isHidden = renderer.renderMode != .rgb
        depthView.isHidden = renderer.renderMode != .depth
        updateControls()
    }

    @objc private func overlayButtonTapped() {
        showsOverlay.toggle()
        updateControls()
    }
    
    @IBAction func fpsButtonTapped() {
        chosenFpsSetting = (chosenFpsSetting + 1) % AvailableFpsSettings.count
        updateFpsSetting()
        UserDefaults.standard.set(chosenFpsSetting, forKey: FpsUserDefaultsKey)
    }

    private func addOverlayControls() {
        overlayButton.tintColor = UIColor(named: "LightColor")
        overlayButton.backgroundColor = UIColor(named: "DarkColor")?.withAlphaComponent(0.75)
        overlayButton.layer.cornerRadius = 22
        overlayButton.addTarget(self, action: #selector(overlayButtonTapped), for: .touchUpInside)

        for control in [hintBanner, coveragePanel, overlayButton] as [UIView] {
            control.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(control)
        }
        let safeArea = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            overlayButton.widthAnchor.constraint(equalToConstant: 44),
            overlayButton.heightAnchor.constraint(equalToConstant: 44),
            overlayButton.topAnchor.constraint(equalTo: rgbView.topAnchor, constant: 12),
            overlayButton.trailingAnchor.constraint(equalTo: safeArea.trailingAnchor, constant: -16),
            hintBanner.topAnchor.constraint(equalTo: rgbView.topAnchor, constant: 12),
            hintBanner.leadingAnchor.constraint(equalTo: safeArea.leadingAnchor, constant: 16),
            hintBanner.trailingAnchor.constraint(lessThanOrEqualTo: overlayButton.leadingAnchor, constant: -12),
            coveragePanel.bottomAnchor.constraint(equalTo: rgbView.bottomAnchor, constant: -12),
            coveragePanel.centerXAnchor.constraint(equalTo: safeArea.centerXAnchor),
            coveragePanel.leadingAnchor.constraint(greaterThanOrEqualTo: safeArea.leadingAnchor, constant: 12)
        ])
    }

    private func updateControls() {
        let isRecording = state == .recording
        let isCamera = renderer?.renderMode != .depth
        let hasCoverage = isRecording && coverage != nil
        recordButton.isRecording = isRecording
        recordButton.isEnabled = state == .ready || isRecording
        coveragePanel.isHidden = !hasCoverage
        coveragePanel.showsLegend = showsOverlay && isCamera
        overlayButton.isHidden = !hasCoverage || !isCamera
        overlayButton.setImage(UIImage(systemName: showsOverlay ? "eye" : "eye.slash"), for: .normal)
        overlayButton.accessibilityLabel = showsOverlay ? "Hide the overlay" : "Show the overlay"
    }

    private func updateHints() {
        hintBanner.text = [trackingHint, storageHint].compactMap { $0 }.joined(separator: "\n")
    }

    private func setViewProperties() {
        self.view.backgroundColor = UIColor(named: "BackgroundColor")
    }
    
    private func updateFpsSetting() {
        let fps = AvailableFpsSettings[chosenFpsSetting]
        let buttonLabel: String = "\(fps) fps"
        fpsButton.setTitle(buttonLabel, for: UIControl.State.normal)
    }

    private func format(bytes: Int64) -> String {
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func showMessage(title: String, message: String, completion: (() -> Void)? = nil) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default, handler: { _ in
            completion?()
        }))
        self.present(alert, animated: true)
    }
    
    private func showUnsupportedAlert() {
        showMessage(title: "Unsupported device", message: "This device doesn't seem to have the required level of ARKit support.") { [weak self] in
            self?.dismissFunction?()
        }
    }
}

/// Short messages over the camera image. Hidden without text.
final class HintBanner: UIStackView {
    private let label = UILabel()

    var text = "" {
        didSet {
            guard text != oldValue else { return }
            label.text = text
            isHidden = text.isEmpty
            if !text.isEmpty {
                UIAccessibility.post(notification: .announcement, argument: text)
            }
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    required init(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        styleAsOverlay()
        label.font = .systemFont(ofSize: 15, weight: .semibold)
        label.textColor = UIColor(named: "LightColor")
        label.numberOfLines = 0
        addArrangedSubview(label)
        isHidden = true
    }
}

/// The progress and the legend of the coverage overlay.
final class CoveragePanel: UIStackView {
    private let progressLabel = UILabel()
    private let legend = UIStackView()

    var progress = "" {
        didSet {
            guard progress != oldValue else { return }
            progressLabel.text = progress
        }
    }

    var showsLegend = true {
        didSet { legend.isHidden = !showsLegend }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    required init(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        styleAsOverlay()
        axis = .vertical
        alignment = .center
        spacing = 8
        // The taps go through to the camera image.
        isUserInteractionEnabled = false

        progressLabel.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
        progressLabel.textColor = UIColor(named: "LightColor")
        addArrangedSubview(progressLabel)

        legend.spacing = 14
        let items: [(CoverageState, String)] = [(.none, "Not scanned"), (.partial, "Partly"), (.complete, "Complete")]
        for (state, title) in items {
            let label = UILabel()
            label.text = title
            label.font = .systemFont(ofSize: 13)
            label.textColor = UIColor(named: "LightColor")
            let item = UIStackView(arrangedSubviews: [UIImageView(image: CoveragePanel.swatch(state)), label])
            item.spacing = 6
            item.alignment = .center
            legend.addArrangedSubview(item)
        }
        addArrangedSubview(legend)
    }

    /// A small copy of the patterns in Shaders.metal, over a grey image.
    private static func swatch(_ state: CoverageState) -> UIImage {
        let side: CGFloat = 22
        let bounds = CGRect(x: 0, y: 0, width: side, height: side)
        return UIGraphicsImageRenderer(size: bounds.size).image { context in
            UIBezierPath(roundedRect: bounds, cornerRadius: 5).addClip()
            let cg = context.cgContext
            switch state {
                case .none:
                    UIColor(white: 0.33, alpha: 1).setFill()
                    context.fill(bounds)
                    UIColor(white: 0.83, alpha: 1).setStroke()
                    cg.setLineWidth(3)
                    for x in stride(from: CGFloat(4), through: side * 2, by: 10) {
                        cg.move(to: CGPoint(x: x + 2, y: -2))
                        cg.addLine(to: CGPoint(x: x - side - 2, y: side + 2))
                    }
                    cg.strokePath()
                case .partial:
                    UIColor(red: 0.75, green: 0.63, blue: 0.37, alpha: 1).setFill()
                    context.fill(bounds)
                    UIColor(red: 1, green: 0.9, blue: 0.55, alpha: 1).setFill()
                    for x in [CGFloat(5), 15] {
                        for y in [CGFloat(5), 15] {
                            cg.fillEllipse(in: CGRect(x: x, y: y, width: 3, height: 3))
                        }
                    }
                case .complete:
                    UIColor(white: 0.6, alpha: 1).setFill()
                    context.fill(bounds)
                    UIColor(red: 0, green: 0.45, blue: 0.42, alpha: 0.8).setStroke()
                    cg.setLineWidth(1)
                    cg.move(to: CGPoint(x: 0, y: side * 0.7))
                    cg.addLine(to: CGPoint(x: side, y: side * 0.3))
                    cg.move(to: CGPoint(x: side * 0.25, y: 0))
                    cg.addLine(to: CGPoint(x: side * 0.7, y: side))
                    cg.strokePath()
            }
        }
    }
}

private extension UIStackView {
    func styleAsOverlay() {
        backgroundColor = UIColor(named: "DarkColor")?.withAlphaComponent(0.75)
        layer.cornerRadius = 12
        isLayoutMarginsRelativeArrangement = true
        layoutMargins = UIEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
        insetsLayoutMarginsFromSafeArea = false
    }
}
