//
//  RecordButton.swift
//  StrayScanner
//
//  Created by Kenneth Blomqvist on 12/27/20.
//  Copyright © 2020 Stray Robots. All rights reserved.
//

import Foundation
import UIKit

@IBDesignable
class RecordButton : UIView {
    private let circleStroke: CGFloat = 5.0
    private let animationDuration = 0.1
    private let disk = CALayer()
    private let circleLayer = CAShapeLayer()
    private var callback: Optional<() -> Void> = Optional.none

    /// The owner sets it, so the button never shows a recording that did not start.
    var isRecording = false {
        didSet {
            guard isRecording != oldValue else { return }
            accessibilityLabel = isRecording ? "Stop recording" : "Start recording"
            if isRecording {
                animateToRecording()
            } else {
                animateToIdle()
            }
        }
    }

    var isEnabled = true {
        didSet {
            isUserInteractionEnabled = isEnabled
            alpha = isEnabled ? 1.0 : 0.4
        }
    }

    override public init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    required public init?(coder aCoder: NSCoder) {
        super.init(coder: aCoder)
        setup()
    }

    func setCallback(callback: @escaping () -> Void) {
        self.callback = Optional.some(callback)
    }

    @objc func buttonPressed() {
        self.callback?()
    }

    override func accessibilityActivate() -> Bool {
        buttonPressed()
        return true
    }

    private func setup() {
        self.backgroundColor = UIColor.clear
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = "Start recording"

        disk.backgroundColor = UIColor.red.cgColor
        circleLayer.fillColor = UIColor.clear.cgColor
        circleLayer.lineWidth = circleStroke
        self.layer.addSublayer(disk)
        self.layer.addSublayer(circleLayer)
        self.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(buttonPressed)))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let center = CGPoint(x: self.bounds.midX, y: self.bounds.midY)
        let diameter = self.bounds.height - circleStroke * 4.0
        disk.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
        disk.position = center
        disk.cornerRadius = diameter * 0.5

        let path = CGMutablePath()
        path.addArc(center: center, radius: self.bounds.height * 0.5 - circleStroke, startAngle: 0, endAngle: CGFloat.pi * 2.0, clockwise: false)
        circleLayer.path = path
        // Here and not in setup: the colour depends on the light or dark style of the parent view.
        circleLayer.strokeColor = UIColor(named: "DarkColor")?.cgColor
    }

    private func animateToRecording() {
        let squaringAnimation = CABasicAnimation(keyPath: "cornerRadius")
        squaringAnimation.fromValue = cornerRadius(recording: false)
        squaringAnimation.toValue = cornerRadius(recording: true)
        squaringAnimation.isRemovedOnCompletion = false
        squaringAnimation.fillMode = CAMediaTimingFillMode.forwards

        let scaleAnimation = CABasicAnimation(keyPath: "transform.scale")
        scaleAnimation.fromValue = 1.0
        scaleAnimation.toValue = 0.5
        scaleAnimation.isRemovedOnCompletion = false
        scaleAnimation.fillMode = CAMediaTimingFillMode.forwards

        let animationGroup = CAAnimationGroup()
        animationGroup.animations = [squaringAnimation, scaleAnimation]
        animationGroup.isRemovedOnCompletion = false
        animationGroup.fillMode = CAMediaTimingFillMode.forwards
        animationGroup.duration = animationDuration
        disk.add(animationGroup, forKey: "cornerRadius")
    }

    private func animateToIdle() {
        let roundingAnimation = CABasicAnimation(keyPath: "cornerRadius")
        roundingAnimation.fromValue = cornerRadius(recording: true)
        roundingAnimation.toValue = cornerRadius(recording: false)
        roundingAnimation.fillMode = CAMediaTimingFillMode.forwards
        roundingAnimation.isRemovedOnCompletion = false

        let scaleAnimation = CABasicAnimation(keyPath: "transform.scale")
        scaleAnimation.fromValue = 0.5
        scaleAnimation.toValue = 1.0
        scaleAnimation.isRemovedOnCompletion = false
        scaleAnimation.fillMode = CAMediaTimingFillMode.forwards

        let animationGroup = CAAnimationGroup()
        animationGroup.animations = [roundingAnimation, scaleAnimation]
        animationGroup.isRemovedOnCompletion = false
        animationGroup.fillMode = CAMediaTimingFillMode.forwards
        animationGroup.duration = animationDuration
        disk.add(animationGroup, forKey: "cornerRadius")
    }

    private func cornerRadius(recording: Bool) -> CGFloat {
        if recording {
            return 10.0
        } else {
            return (self.bounds.height - circleStroke * 4.0) * 0.5
        }
    }
}
