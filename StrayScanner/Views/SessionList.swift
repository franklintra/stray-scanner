//
//  SessionList.swift
//  Stray Scanner
//
//  Created by Kenneth Blomqvist on 11/15/20.
//  Copyright © 2020 Stray Robots. All rights reserved.
//

import SwiftUI
import Combine
import CoreData

@MainActor
final class SessionListViewModel: ObservableObject {
    @Published private(set) var items: [RecordingItem] = []
    /// Bytes on the disk, by folder name. A recording does not change after it is saved.
    @Published private(set) var sizes: [String: Int64] = [:]
    @Published private(set) var freeBytes: Int64?

    private let daemon: AppDaemon
    private var measuring: Task<Void, Never>?
    private var changes: AnyCancellable?

    init(daemon: AppDaemon) {
        self.daemon = daemon
        // The recording screen saves from its own context, so its save is the signal for a new recording.
        changes = NotificationCenter.default.publisher(for: .NSManagedObjectContextDidSave)
            .merge(with: NotificationCenter.default.publisher(for: .sessionsChanged))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.reload() }
        reload()
    }

    func refresh() {
        daemon.removeDeletedEntries()
        reload()
    }

    func size(of item: RecordingItem) -> Int64? {
        return item.folder.flatMap { sizes[$0.lastPathComponent] }
    }

    /// Nil while a size is still missing.
    func totalSize(of items: [RecordingItem]) -> Int64? {
        let known = items.compactMap { size(of: $0) }
        return known.count == items.count ? known.reduce(0, +) : nil
    }

    var summary: String {
        var parts: [String] = []
        if !items.isEmpty {
            let count = items.count == 1 ? "1 recording" : "\(items.count) recordings"
            parts.append([count, totalSize(of: items).map { RecordingFormat.size($0) }].compactMap { $0 }.joined(separator: ", "))
        }
        if let freeBytes = freeBytes {
            parts.append("\(RecordingFormat.size(freeBytes)) free on this phone")
        }
        return parts.joined(separator: " · ")
    }

    func delete(_ ids: [NSManagedObjectID]) {
        Task { await daemon.delete(ids) }
    }

    func rename(_ item: RecordingItem, to name: String) {
        daemon.rename(item.id, to: name)
    }

    private func reload() {
        do {
            let latest = try daemon.items()
            if latest != items {
                withAnimation { items = latest }
            }
        } catch let error {
            print("Could not read the recordings. \(error.localizedDescription)")
        }
        measure()
    }

    private func measure() {
        measuring?.cancel()
        let missing = items.compactMap { $0.folder }.filter { sizes[$0.lastPathComponent] == nil }
        measuring = Task { [weak self] in
            let free = await Task.detached(priority: .utility) { StorageMonitor.freeBytes() }.value
            self?.freeBytes = free
            for folder in missing {
                if Task.isCancelled { return }
                let size = await Task.detached(priority: .utility) { StorageMonitor.directorySize(folder) }.value
                if RecordingFiles.isMissing(folder) { continue }
                self?.sizes[folder.lastPathComponent] = size
            }
        }
    }
}

struct SessionList: View {
    @ObservedObject private var daemon: AppDaemon
    @StateObject private var viewModel: SessionListViewModel
    @State private var showingInfo = false
    @State private var editMode: EditMode = .inactive
    @State private var selection: Set<NSManagedObjectID> = []
    @State private var confirmingDelete = false
    @State private var toDelete: [RecordingItem] = []
    @State private var renaming: RecordingItem?
    @State private var newName = ""

    init(daemon: AppDaemon) {
        self.daemon = daemon
        _viewModel = StateObject(wrappedValue: SessionListViewModel(daemon: daemon))
    }

    var body: some View {
        NavigationStack {
            screen
                .onAppear { viewModel.refresh() }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                    viewModel.refresh()
                }
                .onChange(of: viewModel.items.isEmpty) { _, isEmpty in
                    if isEmpty { endEditing() }
                }
                .sheet(isPresented: $showingInfo) {
                    InformationView()
                }
                .alert("Delete \(countText(toDelete.count))?", isPresented: $confirmingDelete) {
                    Button("Delete", role: .destructive) {
                        viewModel.delete(toDelete.map { $0.id })
                        endEditing()
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    if let size = viewModel.totalSize(of: toDelete) {
                        Text("This frees \(RecordingFormat.size(size)). You can't undo it.")
                    } else {
                        Text("The size is not measured yet. You can't undo the deletion.")
                    }
                }
        }
        .alert("Something went wrong", isPresented: Binding(
            get: { daemon.failure != nil },
            set: { if !$0 { daemon.failure = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(daemon.failure ?? "")
        }
    }

    private var screen: some View {
        VStack(spacing: 0) {
            if viewModel.items.isEmpty {
                emptyState
            } else {
                recordings
            }
            Text(viewModel.summary)
                .font(.caption)
                .foregroundStyle(Color("MediumGrey"))
                .multilineTextAlignment(.center)
                .padding(.horizontal)
                .padding(.top, 8)
            if isEditing {
                deleteButton
            } else {
                recordButton
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color("BackgroundColor").ignoresSafeArea())
        .navigationTitle("Recordings")
        .toolbar { toolbarItems }
        .environment(\.editMode, $editMode)
    }

    private var isEditing: Bool {
        return editMode == .active
    }

    private var selectedItems: [RecordingItem] {
        return viewModel.items.filter { selection.contains($0.id) }
    }

    @ToolbarContentBuilder
    private var toolbarItems: some ToolbarContent {
        if !viewModel.items.isEmpty {
            ToolbarItem(placement: .topBarLeading) {
                Button(isEditing ? "Done" : "Edit") {
                    if isEditing {
                        endEditing()
                    } else {
                        withAnimation { editMode = .active }
                    }
                }
                .tint(Color("TextColor"))
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button {
                showingInfo = true
            } label: {
                Image(systemName: "info.circle")
            }
            .tint(Color("TextColor"))
            .accessibilityLabel("About this app")
        }
    }

    private var emptyState: some View {
        ContentUnavailableView(
            "No recordings yet",
            systemImage: "cube.transparent",
            description: Text("Tap “Record new session” and walk slowly around a room. The recording will appear here.")
        )
    }

    private var recordings: some View {
        List(selection: $selection) {
            ForEach(viewModel.items) { item in
                NavigationLink {
                    SessionDetailView(item: item, daemon: daemon)
                } label: {
                    SessionRow(item: item, size: viewModel.size(of: item))
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    // Without the destructive role, which takes the row away before the answer.
                    Button {
                        toDelete = [item]
                        confirmingDelete = true
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                    .tint(Color("DangerColor"))
                }
                .contextMenu {
                    Button {
                        newName = item.customName ?? ""
                        renaming = item
                    } label: {
                        Label("Rename", systemImage: "pencil")
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .renameAlert(item: $renaming, name: $newName) { item, name in
            viewModel.rename(item, to: name)
        }
    }

    private var recordButton: some View {
        NavigationLink {
            NewSessionView()
        } label: {
            Text("Record new session")
                .font(.title3)
                .padding(20)
                .background(Color("TextColor"))
                .foregroundStyle(Color("LightColor"))
                .clipShape(Capsule())
                .padding(16)
        }
    }

    private var deleteButton: some View {
        let count = selectedItems.count
        return Button {
            toDelete = selectedItems
            confirmingDelete = true
        } label: {
            Text(count == 0 ? "Select recordings" : "Delete \(countText(count))")
                .font(.title3)
                .padding(20)
                .background(count == 0 ? Color("MediumGrey") : Color("DangerColor"))
                .foregroundStyle(Color.white)
                .clipShape(Capsule())
                .padding(16)
        }
        .disabled(count == 0)
    }

    private func countText(_ count: Int) -> String {
        return count == 1 ? "1 recording" : "\(count) recordings"
    }

    private func endEditing() {
        withAnimation { editMode = .inactive }
        selection = []
    }
}

extension View {
    func renameAlert(
        item: Binding<RecordingItem?>,
        name: Binding<String>,
        save: @escaping (RecordingItem, String) -> Void
    ) -> some View {
        alert("Rename recording", isPresented: Binding(
            get: { item.wrappedValue != nil },
            set: { if !$0 { item.wrappedValue = nil } }
        ), presenting: item.wrappedValue) { renamed in
            TextField("Name, such as Kitchen", text: name)
            Button("Save") { save(renamed, name.wrappedValue) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Leave the name empty to show the date.")
        }
    }
}
