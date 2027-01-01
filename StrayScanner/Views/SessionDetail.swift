//
//  SessionDetailView.swift
//  StrayScanner
//
//  Created by Kenneth Blomqvist on 12/30/20.
//  Copyright © 2020 Stray Robots. All rights reserved.
//

import SwiftUI
import AVKit

struct SharedFile: Identifiable {
    let id = UUID()
    let url: URL
}

@MainActor
final class SessionDetailViewModel: ObservableObject {
    @Published private(set) var item: RecordingItem
    /// Nil while the files are being counted.
    @Published private(set) var details: RecordingDetails?
    @Published private(set) var player: AVPlayer?
    @Published private(set) var isPreparing = false
    @Published var sharedFile: SharedFile?
    @Published var exportError: String?

    private let daemon: AppDaemon
    private var exportTask: Task<Void, Never>?
    private var archive: URL?

    init(item: RecordingItem, daemon: AppDaemon) {
        self.item = item
        self.daemon = daemon
    }

    deinit {
        exportTask?.cancel()
    }

    var hasPointCloud: Bool {
        return details?.extraFiles.contains { $0.name == RecordingFiles.pointCloudName } ?? false
    }

    func load() async {
        guard details == nil, let folder = item.folder else { return }
        let found = await Task.detached(priority: .userInitiated) { RecordingFiles.details(of: folder) }.value
        if found.hasVideo {
            player = AVPlayer(url: folder.appendingPathComponent("rgb.mp4"))
        }
        details = found
    }

    func rename(to name: String) {
        daemon.rename(item.id, to: name)
        item = daemon.item(item.id) ?? item
    }

    func delete() async -> Bool {
        cancelExport()
        player?.pause()
        return await daemon.delete([item.id])
    }

    func export() {
        guard !isPreparing, let folder = item.folder else { return }
        isPreparing = true
        let name = RecordingFormat.fileName(customName: item.customName, date: item.createdAt)
        // A weak self, so that leaving the screen cancels the export.
        exportTask = Task { [weak self] in
            do {
                let url = try await ShareUtility.createArchive(of: folder, named: name)
                guard let self = self, !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: url)
                    return
                }
                self.isPreparing = false
                self.archive = url
                self.sharedFile = SharedFile(url: url)
            } catch let error {
                guard let self = self, !Task.isCancelled else { return }
                self.isPreparing = false
                self.exportError = error.localizedDescription
            }
        }
    }

    func cancelExport() {
        exportTask?.cancel()
        exportTask = nil
        isPreparing = false
    }

    func sharePointCloud() {
        guard let folder = item.folder else { return }
        sharedFile = SharedFile(url: folder.appendingPathComponent(RecordingFiles.pointCloudName))
    }

    func shareEnded() {
        guard let archive = archive else { return }
        self.archive = nil
        Task.detached { try? FileManager.default.removeItem(at: archive) }
    }
}

struct SessionDetailView: View {
    @StateObject private var viewModel: SessionDetailViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingDelete = false
    @State private var renaming: RecordingItem?
    @State private var newName = ""

    init(item: RecordingItem, daemon: AppDaemon) {
        _viewModel = StateObject(wrappedValue: SessionDetailViewModel(item: item, daemon: daemon))
    }

    var body: some View {
        screen
            .task { await viewModel.load() }
            // iOS suspends the app when the screen locks, and a large export takes minutes.
            .onChange(of: viewModel.isPreparing) { _, isPreparing in
                UIApplication.shared.isIdleTimerDisabled = isPreparing
            }
            .onDisappear {
                viewModel.player?.pause()
                if viewModel.isPreparing {
                    UIApplication.shared.isIdleTimerDisabled = false
                }
            }
            .renameAlert(item: $renaming, name: $newName) { _, name in
                viewModel.rename(to: name)
            }
            .alert("Delete this recording?", isPresented: $confirmingDelete) {
                Button("Delete", role: .destructive) {
                    Task {
                        if await viewModel.delete() { dismiss() }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                if let size = viewModel.details?.size {
                    Text("This frees \(RecordingFormat.size(size)). You can't undo it.")
                } else {
                    Text("You can't undo it.")
                }
            }
            .sheet(item: $viewModel.sharedFile, onDismiss: { viewModel.shareEnded() }) { file in
                ShareSheet(file: file.url) { viewModel.sharedFile = nil }
            }
            .alert("Export failed", isPresented: Binding(
                get: { viewModel.exportError != nil },
                set: { if !$0 { viewModel.exportError = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(viewModel.exportError ?? "")
            }
    }

    private var screen: some View {
        ScrollView {
            VStack(spacing: 20) {
                video
                facts
                    .padding(.horizontal)
                actions
                    .padding(.horizontal)
            }
            .padding(.bottom, 20)
        }
        .background(Color("BackgroundColor").ignoresSafeArea())
        .navigationTitle(viewModel.item.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Rename") {
                    newName = viewModel.item.customName ?? ""
                    renaming = viewModel.item
                }
                .tint(Color("TextColor"))
            }
        }
    }

    private var video: some View {
        ZStack {
            Color.black
            if let player = viewModel.player {
                VideoPlayer(player: player)
            } else if viewModel.details != nil {
                Text("The video is missing.")
                    .foregroundStyle(Color.white)
            }
        }
        .aspectRatio(4.0 / 3.0, contentMode: .fit)
        .frame(maxWidth: .infinity)
    }

    private var facts: some View {
        VStack(spacing: 10) {
            if viewModel.item.customName != nil, let date = viewModel.item.dateText {
                fact("Date", date)
            }
            fact("Duration", RecordingFormat.duration(viewModel.item.duration),
                 spoken: RecordingFormat.spokenDuration(viewModel.item.duration))
            fact("Size", viewModel.details.map { RecordingFormat.size($0.size) } ?? "…")
            fact("Frames", viewModel.details.map { "\($0.frames)" } ?? "…")
            ForEach(viewModel.details?.extraFiles ?? [], id: \.self) { file in
                fact(file.name, RecordingFormat.size(file.size))
            }
        }
    }

    private func fact(_ label: String, _ value: String, spoken: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .foregroundStyle(Color("MediumGrey"))
            Spacer()
            Text(value)
                .foregroundStyle(Color("TextColor"))
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
        }
        .font(.body)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(spoken ?? value)
    }

    private var actions: some View {
        VStack(spacing: 16) {
            if viewModel.isPreparing {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Preparing the export…")
                        .foregroundStyle(Color("TextColor"))
                }
                Button("Cancel") { viewModel.cancelExport() }
                    .foregroundStyle(Color("TextColor"))
            } else {
                Button {
                    viewModel.export()
                } label: {
                    Label("Share", systemImage: "square.and.arrow.up")
                        .font(.title3)
                        .padding(.vertical, 16)
                        .padding(.horizontal, 32)
                        .background(Color("TextColor"))
                        .foregroundStyle(Color("LightColor"))
                        .clipShape(Capsule())
                }
                if viewModel.hasPointCloud {
                    Button("Share point cloud only") { viewModel.sharePointCloud() }
                        .font(.subheadline)
                        .foregroundStyle(Color("TextColor"))
                }
            }
            Button("Delete", role: .destructive) { confirmingDelete = true }
                .foregroundStyle(Color("DangerColor"))
        }
        .padding(.top, 8)
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let file: URL
    let onEnd: () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [file], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in onEnd() }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
