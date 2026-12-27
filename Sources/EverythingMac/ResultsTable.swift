import SwiftUI
import EverythingMacCore

// Keep the table and its visible cell hosts alive while replacing search results.
// File identity, selection across updates and actions use paths, never row numbers.
final class ResultSlot: Identifiable, ObservableObject {
    let id: Int
    @Published private(set) var file: SearchResult

    var name: String { file.name }
    var path: String { file.path }
    var kind: String { file.kind }
    var sizeKey: Int64 { file.sizeKey }
    var timeKey: Double { file.timeKey }

    init(id: Int, file: SearchResult) {
        self.id = id
        self.file = file
    }

    func update(_ newValue: SearchResult) {
        if newValue != file { file = newValue }
    }
}

@MainActor
final class ResultList: ObservableObject {
    @Published private(set) var slots = [ResultSlot]()
    @Published var order = [KeyPathComparator<ResultSlot>]() {
        didSet { update(results) }
    }
    @Published private(set) var selected = Set<Int>()
    private(set) var results = [SearchResult]()

    func paths(_ ids: Set<Int>) -> [String] {
        ids.sorted().compactMap { results.indices.contains($0) ? slots[$0].path : nil }
    }

    func select(_ ids: Set<Int>) {
        let valid = ids.filter { results.indices.contains($0) }
        if valid != selected { selected = valid }
    }

    func deselectMoved(_ roots: [String]) {
        select(selected.filter { id in
            !roots.contains { Paths.contains(slots[id].path, in: $0) }
        })
    }

    func update(_ matches: [SearchResult]) {
        let selection = Set(paths(selected))
        results = matches
        let files = order.isEmpty ? matches : matches.enumerated()
            .map { ResultSlot(id: $0.offset, file: $0.element) }
            .sorted(using: order).map(\.file)
        // With no results the host is hidden, selection is cleared and paths()
        // returns nothing. Keep at most one page of cells for the next query.
        guard !files.isEmpty else { select([]); return }
        if slots.count != files.count {
            var next = Array(slots.prefix(files.count))
            for i in next.count..<files.count { next.append(ResultSlot(id: i, file: files[i])) }
            slots = next
        }
        for slot in slots {
            slot.update(files[slot.id])
        }
        if !selected.isEmpty {
            select(Set(files.indices.filter { selection.contains(files[$0].path) }))
        }
    }
}

private struct ResultCell<Content: View>: View {
    @ObservedObject var slot: ResultSlot
    @ViewBuilder let content: (SearchResult) -> Content

    var body: some View {
        content(slot.file)
    }
}

struct TableHost: NSViewRepresentable {
    let model: SearchViewModel
    let empty: Bool
    let canEdit: Bool

    // The viewport is sized by the window, never by cell contents. Otherwise
    // each keystroke makes Auto Layout measure the whole hosted view tree.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSHostingView<ResultsTable>,
                      context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    func makeNSView(context: Context) -> NSHostingView<ResultsTable> {
        let host = NSHostingView(rootView: ResultsTable(model: model, list: model.list, canEdit: canEdit))
        host.sizingOptions = []
        return host
    }

    func updateNSView(_ host: NSHostingView<ResultsTable>, context: Context) {
        if host.isHidden != empty { host.isHidden = empty }
        if host.rootView.canEdit != canEdit {
            host.rootView = ResultsTable(model: model, list: model.list, canEdit: canEdit)
        }
    }
}

struct ResultsTable: View {
    let model: SearchViewModel
    @ObservedObject var list: ResultList
    let canEdit: Bool

    private func nameCell(_ file: SearchResult) -> some View {
        let name = file.name
        let type = FileKind.of(file, name: name)
        return HStack(spacing: 7) {
            Image(systemName: type.symbol)
                .foregroundStyle(type.color)
                .frame(width: 18)
            Text(name).lineLimit(1).truncationMode(.middle)
        }
        .padding(.vertical, 4)
        .help(name)
    }

    var body: some View {
        Table(list.slots, selection: Binding(get: { list.selected }, set: list.select), sortOrder: $list.order) {
            TableColumn("Name", value: \.name) { (slot: ResultSlot) in
                ResultCell(slot: slot) { file in
                    nameCell(file)
                }
            }
            .width(min: 115, ideal: 140, max: 186)
            TableColumn("Path", value: \.path) { (slot: ResultSlot) in
                ResultCell(slot: slot) { file in
                    Text(verbatim: file.path)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 4)
                        .help(file.path)
                }
            }
            .width(min: 310, ideal: 350)
            TableColumn("Kind", value: \.kind) { (slot: ResultSlot) in
                ResultCell(slot: slot) { file in Text(file.kind).lineLimit(1) }
            }
            .width(min: 68, ideal: 80, max: 94)
            TableColumn("Size", value: \.sizeKey) { (slot: ResultSlot) in
                ResultCell(slot: slot) { file in
                    Text(file.size.map { Theme.bytes.string(fromByteCount: $0) } ?? "—")
                        .monospacedDigit().lineLimit(1)
                }
            }
            .width(min: 64, ideal: 68, max: 82)
            TableColumn("Modified", value: \.timeKey) { (slot: ResultSlot) in
                ResultCell(slot: slot) { file in
                    Text(file.modified.map { Theme.timestamp.string(from: $0) } ?? "")
                        .monospacedDigit().lineLimit(1)
                }
            }
            .width(min: 122, ideal: 128, max: 140)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: true))
        .contextMenu(forSelectionType: Int.self) { positions in
            let targets = list.paths(positions)
            if let path = targets.first {
                Button("Open") { model.open(path) }
                Button("Reveal in Finder") { model.reveal(path) }
                Button("Copy Path") { model.copy(path) }
                Divider()
                Button("Move to Trash", role: .destructive) { model.trash(Set(targets)) }
                    .disabled(!canEdit)
            }
        } primaryAction: { positions in
            if let path = list.paths(positions).first { model.open(path) }
        }
    }
}
