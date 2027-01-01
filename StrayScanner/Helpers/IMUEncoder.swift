//
//  OdometryEncoder.swift
//  StrayScanner
//
//  Created by Kenneth Blomqvist on 1/31/21.
//  Copyright © 2021 Stray Robots. All rights reserved.
//

import Foundation
import simd

class IMUEncoder {
    private let file: LineFile

    init(url: URL) {
        file = LineFile(url: url, header: "timestamp, a_x, a_y, a_z, alpha_x, alpha_y, alpha_z")
    }

    func add(timestamp: Double, linear: simd_double3, angular: simd_double3) {
        file.write("\(timestamp), \(linear.x), \(linear.y), \(linear.z), \(angular.x), \(angular.y), \(angular.z)")
    }

    func done() {
        file.close()
    }
}
