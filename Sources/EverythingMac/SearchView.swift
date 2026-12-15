import SwiftUI
import EverythingMacCore

struct SearchView: View {
    @ObservedObject var model: SearchViewModel
    @FocusState private var searching: Bool
    @State private var showFilters = false
    @State private var showExcluded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 14) {
                HStack(spacing: 10) {
                    searchField
                    Button {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) { showFilters.toggle() }
                    } label: {
                        HStack(spacing: 6) {
                            Label("Filters", systemImage: "line.3.horizontal.decrease")
                            if model.filters.count > 0 {
                                Text("\(model.filters.count)").font(.caption.bold())
                                    .padding(.horizontal, 5).padding(.vertical, 1)
                                    .background(.white.opacity(0.22), in: Capsule())
                            }
                        }
                    }
                    .buttonStyle(PillStyle(active: showFilters || model.filters.count > 0))
                    Button { model.rebuild() } label: {
                        HStack(spacing: 6) {
                            RotatingIcon(active: model.indexing)
                            Text("Reindex")
                        }
                    }
                    .buttonStyle(PillStyle())
                    .help("Reindex All (⇧⌘R)")
                    Button { showExcluded = true } label: {
                        Label("Excluded", systemImage: "folder.badge.minus")
                    }
                    .buttonStyle(PillStyle())
                }
                if showFilters { FilterPanel(model: model) }
                if model.needsAccess { permissionNotice }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 15)
            .background(Theme.wash)
            Divider()
            resultsTable
            Divider()
            footer
        }
        .background(Theme.background)
        .tint(.indigo)
        .defaultFocus($searching, true)
        .sheet(isPresented: $showExcluded) { ExclusionSheet(model: model) }
        .task {
            // Wait until the native window has installed its initial responder.
            await Task.yield()
            searching = true
        }
        .onChange(of: showExcluded) { value in if !value { searching = true } }
    }

    private var searchField: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass").font(.system(size: 17, weight: .medium))
                .foregroundStyle(Theme.accent)
            TextField("Search files and folders", text: $model.text)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .focused($searching)
                .onExitCommand { model.text = "" }
            if !model.text.isEmpty {
                Button {
                    model.text = ""
                    searching = true
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 13)
        .frame(height: 40)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 11))
        .overlay {
            RoundedRectangle(cornerRadius: 11)
                .strokeBorder(Theme.accent.opacity(searching ? 0.78 : 0.18), lineWidth: searching ? 1.5 : 1)
        }
        .shadow(color: .black.opacity(0.04), radius: 3, y: 1)
    }

    private var permissionNotice: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.shield").foregroundStyle(.orange)
            Text("Some folders may be unavailable. Allow Full Disk Access to include protected locations.")
                .foregroundStyle(.secondary)
            Spacer()
            Button("Open Settings") { model.openSettings() }
            Button { model.needsAccess = false } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain).accessibilityLabel("Dismiss")
        }
        .font(.callout)
    }

    private var resultsTable: some View {
        Table(model.displayed, selection: $model.selection, sortOrder: $model.order) {
            TableColumn("Name", value: \.name) { file in
                let type = FileKind.of(file)
                HStack(spacing: 7) {
                    Image(systemName: type.symbol)
                        .foregroundStyle(type.color)
                        .frame(width: 18)
                    Text(file.name).lineLimit(1).truncationMode(.middle)
                }
                .padding(.vertical, 4)
                .help(file.name)
            }
            .width(min: 150, ideal: 245)
            TableColumn("Path", value: \.path) { file in
                Text(file.path).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(.secondary).help(file.path)
            }
            .width(min: 200, ideal: 390)
            TableColumn("Kind", value: \.kind) { file in
                Text(file.kind).lineLimit(1)
            }
            .width(min: 80, ideal: 105, max: 175)
            TableColumn("Size", value: \.sizeKey) { file in
                Text(file.size.map { Theme.bytes.string(fromByteCount: $0) } ?? "—")
                    .monospacedDigit().lineLimit(1)
            }
            .width(min: 78, ideal: 90, max: 140)
            TableColumn("Modified", value: \.timeKey) { file in
                Text(file.modified.map { Theme.timestamp.string(from: $0) } ?? "")
                    .monospacedDigit().lineLimit(1)
            }
            .width(min: 135, ideal: 160, max: 220)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: true))
        .contextMenu(forSelectionType: String.self) { ids in
            if let path = model.target(ids) {
                Button("Open") { model.open(path) }
                Button("Reveal in Finder") { model.reveal(path) }
                Button("Copy Path") { model.copy(path) }
                Divider()
                Button("Move to Trash", role: .destructive) { model.trash(ids) }
                    .disabled(!model.canEdit)
            }
        } primaryAction: { ids in
            if let path = model.target(ids) { model.open(path) }
        }
        .overlay {
            if model.results.isEmpty {
                VStack(spacing: 12) {
                    if model.indexing {
                        ProgressView().controlSize(.regular)
                        Text("Building index…")
                    } else {
                        Image(systemName: model.hint == .short ? "keyboard" : "magnifyingglass")
                            .font(.system(size: 30)).foregroundStyle(Theme.accent)
                        Text(model.hint == .short ? "Keep typing" : "No matches")
                    }
                }
                .font(.headline).foregroundStyle(.secondary).allowsHitTesting(false)
            }
        }
    }

    private var state: (Color, String, String) {
        switch model.status {
        case .idle: return (.gray, "Idle", "")
        case .indexing:
            guard let p = model.progress else { return (.orange, "Indexing", "Preparing…") }
            return (.orange, "Indexing", "\(p.count.formatted()) scanned  ·  \(p.scope)")
        case .ready: return (.green, "Ready", "\(model.indexed.formatted()) indexed")
        case .failed(let error): return (.red, "Failed", error)
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            StatusLight(color: state.0, active: model.indexing)
            Text(state.1).fontWeight(.medium)
            Text(state.2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(state.2)
            Spacer(minLength: 12)
            Text(model.resultText).foregroundStyle(model.hint == .none ? Color.primary : Color.orange)
                .layoutPriority(1)
            Divider().frame(height: 13)
            Text("Limit 100").foregroundStyle(.secondary)
        }
        .font(.callout).monospacedDigit()
        .padding(.horizontal, 19).frame(height: 36)
    }
}
