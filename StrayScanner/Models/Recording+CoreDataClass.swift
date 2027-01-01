//
//  Recording+CoreDataClass.swift
//  StrayScanner
//
//  Created by Kenneth Blomqvist on 12/29/20.
//  Copyright © 2020 Stray Robots. All rights reserved.
//
//

import Foundation
import CoreData

@objc(Recording)
public class Recording: NSManagedObject {
    /// The name that the app gives. The screens show the date in its place.
    static func isDefaultName(_ name: String) -> Bool {
        return name.range(of: "^(Recording( [0-9]+)?)?$", options: .regularExpression) != nil
    }
}

/// What the screens show of a recording. A value, because a managed object
/// can't cross threads and can't be read after its deletion.
struct RecordingItem: Identifiable, Hashable {
    let id: NSManagedObjectID
    /// Nil when the user gave no name.
    let customName: String?
    let createdAt: Date?
    let duration: Double
    let folder: URL?

    init(_ recording: Recording, documents: URL) {
        id = recording.objectID
        let name = (recording.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        customName = Recording.isDefaultName(name) ? nil : name
        createdAt = recording.createdAt
        duration = recording.duration
        folder = recording.directoryPath(in: documents)
    }

    var dateText: String? {
        return createdAt.map { RecordingFormat.date($0) }
    }

    var title: String {
        return customName ?? dateText ?? "Recording"
    }
}

enum RecordingFormat {
    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .long
        formatter.timeStyle = .short
        return formatter
    }()

    private static let fileDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm"
        return formatter
    }()

    static func date(_ date: Date) -> String {
        return dateFormatter.string(from: date)
    }

    /// m:ss. The minutes go over 59 for a recording of more than an hour.
    static func duration(_ seconds: Double) -> String {
        let total = wholeSeconds(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    static func spokenDuration(_ seconds: Double) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.hour, .minute, .second]
        formatter.unitsStyle = .full
        return formatter.string(from: TimeInterval(wholeSeconds(seconds))) ?? duration(seconds)
    }

    static func size(_ bytes: Int64) -> String {
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// A file name without extension that every system accepts, such as "Living-room_2027-01-31_14-05".
    static func fileName(customName: String?, date: Date?) -> String {
        let plain = (customName ?? "").applyingTransform(.toLatin, reverse: false) ?? ""
        let folded = plain.folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        let words = folded.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
        let name = String(words.joined(separator: "-").prefix(60))
        let parts: [String?] = [name.isEmpty ? "Scan" : name, date.map { fileDateFormatter.string(from: $0) }]
        return parts.compactMap { $0 }.joined(separator: "_")
    }

    private static func wholeSeconds(_ seconds: Double) -> Int {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return Int(seconds.rounded())
    }
}
