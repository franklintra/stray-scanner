//
//  SessionRow.swift
//  Stray Scanner
//
//  Created by Kenneth Blomqvist on 11/15/20.
//  Copyright © 2020 Stray Robots. All rights reserved.
//

import SwiftUI

struct SessionRow: View {
    let item: RecordingItem
    /// Nil while the size is being measured.
    let size: Int64?
    @State private var thumbnail: UIImage?

    var body: some View {
        HStack(spacing: 12) {
            picture
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .font(.body)
                    .foregroundStyle(Color("TextColor"))
                if item.customName != nil, let date = item.dateText {
                    Text(date)
                        .font(.caption)
                        .foregroundStyle(Color("MediumGrey"))
                }
                Text([RecordingFormat.duration(item.duration), size.map { RecordingFormat.size($0) }]
                    .compactMap { $0 }
                    .joined(separator: " · "))
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(Color("MediumGrey"))
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenLabel)
        .task(id: item.folder) {
            guard thumbnail == nil, let folder = item.folder else { return }
            thumbnail = await ThumbnailLoader.thumbnail(for: folder)
        }
    }

    private var picture: some View {
        ZStack {
            Color("MediumGrey").opacity(0.2)
            if let thumbnail = thumbnail {
                Image(uiImage: thumbnail)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "video")
                    .foregroundStyle(Color("MediumGrey"))
            }
        }
        .frame(width: 48, height: 64)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var spokenLabel: String {
        let date = item.customName == nil ? nil : item.dateText
        return [item.title, date, RecordingFormat.spokenDuration(item.duration), size.map { RecordingFormat.size($0) }]
            .compactMap { $0 }
            .joined(separator: ", ")
    }
}
