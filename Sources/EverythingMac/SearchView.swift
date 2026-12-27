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
        GeometryReader { bounds in
            TableHost(model: model, empty: model.resultCount == 0, canEdit: model.canEdit)
                .frame(width: bounds.size.width, height: bounds.size.height)
        }
        .overlay {
            if model.resultCount == 0 {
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

    private var searchField: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass").font(.system(size: 17, weight: .medium))
                .foregroundStyle(Theme.accent)
            QueryField(text: $model.text)
                .focused($searching)
                .frame(maxWidth: .infinity)
            if model.hasText {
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
}

// AppKit owns the field editor, marked text and cursor while the user types.
private struct QueryField: NSViewRepresentable {
    @Binding var text: String

    func makeCoordinator() -> Coordinator { Coordinator($text) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.delegate = context.coordinator
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.placeholderString = "Search files and folders"
        field.font = .systemFont(ofSize: 15)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        if field.stringValue != text { field.stringValue = text }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextField, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 200, height: nsView.intrinsicContentSize.height)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        let text: Binding<String>
        init(_ text: Binding<String>) { self.text = text }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField {
                text.wrappedValue = field.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard command == #selector(NSResponder.cancelOperation(_:)) else { return false }
            textView.string = ""
            text.wrappedValue = ""
            return true
        }
    }
}
