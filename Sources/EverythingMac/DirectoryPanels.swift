import SwiftUI
import EverythingMacCore

struct FilterPanel: View {
    @ObservedObject var model: SearchViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Text("Type").fontWeight(.medium)
                Picker("Type", selection: $model.filters.type) {
                    ForEach(FileType.allCases, id: \.self) { type in Text(type.rawValue).tag(type) }
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 210)
                Divider().frame(height: 20)
                Text("Search in").fontWeight(.medium)
                Button {
                    if let path = model.directories(multiple: false).first { model.filters.root = path }
                } label: {
                    Label(model.filters.root ?? "Choose Folder…", systemImage: "folder")
                        .lineLimit(1).truncationMode(.middle)
                }
                .help(model.filters.root ?? "Choose a folder")
                if model.filters.root != nil { Button("Reset") { model.filters.root = nil } }
                Spacer()
                Button("Clear All") { model.filters = SearchFilters() }.disabled(model.filters.count == 0)
            }
            HStack {
                Text("Skip directories").fontWeight(.medium)
                Button {
                    let paths = model.directories(multiple: true)
                    model.filters.skipped = Paths.normalized(model.filters.skipped + paths)
                } label: { Label("Add", systemImage: "plus") }
            }
            if !model.filters.skipped.isEmpty {
                DirectoryList(paths: model.filters.skipped) { path in
                    model.filters.skipped.removeAll { $0 == path }
                }
                .frame(height: min(105, CGFloat(model.filters.skipped.count * 30 + 10)))
            }
        }
        .padding(13)
        .background(Theme.surface.opacity(0.68), in: RoundedRectangle(cornerRadius: 12))
    }
}

struct ExclusionSheet: View {
    @ObservedObject var model: SearchViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Excluded directories", systemImage: "folder.badge.minus").font(.title2.bold())
            Text("These folders and their contents are kept out of the index across sessions.")
                .foregroundStyle(.secondary)
            DirectoryList(paths: model.excluded) { path in
                model.changeExclusions(model.excluded.filter { $0 != path })
            }
            .disabled(!model.canEdit)
            .overlay {
                if model.excluded.isEmpty {
                    Text("No excluded directories").foregroundStyle(.secondary)
                }
            }
            HStack {
                Button {
                    let paths = model.directories(multiple: true)
                    model.changeExclusions(model.excluded + paths)
                } label: { Label("Add", systemImage: "plus") }
                .disabled(!model.canEdit)
                if model.editingIndex || model.indexing {
                    ProgressView().controlSize(.small)
                    Text(model.indexing ? "Building index…" : "Updating index…").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 575, height: 385)
    }
}

private struct DirectoryList: View {
    let paths: [String]
    let remove: (String) -> Void

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(paths, id: \.self) { path in
                    HStack(spacing: 8) {
                        Image(systemName: "folder.fill").foregroundStyle(.blue)
                        Text(path).lineLimit(1).truncationMode(.middle).help(path)
                        Spacer()
                        Button { remove(path) } label: {
                            Image(systemName: "minus.circle").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Remove \(path)")
                    }
                    .padding(.horizontal, 10).frame(height: 30)
                }
            }.padding(.vertical, 5)
        }
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.09)))
    }
}
