//
//  Recording+CoreDataProperties.swift
//  StrayScanner
//
//  Created by Kenneth Blomqvist on 12/30/20.
//  Copyright © 2020 Stray Robots. All rights reserved.
//
//

import Foundation
import CoreData


extension Recording {

    @nonobjc public class func fetchRequest() -> NSFetchRequest<Recording> {
        return NSFetchRequest<Recording>(entityName: "Recording")
    }

    @NSManaged public var createdAt: Date?
    @NSManaged public var duration: Double
    @NSManaged public var name: String?
    @NSManaged public var id: UUID?
    @NSManaged public var rgbFilePath: String?
    @NSManaged public var depthFilePath: String?

    static var documents: URL {
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
    }

    /// The folder of the recording, always a direct child of `documents`.
    func directoryPath(in documents: URL = Recording.documents) -> URL? {
        guard let path = self.rgbFilePath else { return Optional.none }
        let folder = (path as NSString).deletingLastPathComponent
        let name = (folder as NSString).lastPathComponent
        // Without this check, a path with no folder would make a deletion remove all the recordings.
        guard !["", ".", "..", "/"].contains(name) else { return Optional.none }
        return documents.appendingPathComponent(name, isDirectory: true)
    }
}

extension Recording : Identifiable {

}
