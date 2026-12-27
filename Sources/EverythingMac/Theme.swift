import SwiftUI
import EverythingMacCore

enum Theme {
    static let accent = LinearGradient(colors: [.indigo, .cyan], startPoint: .leading, endPoint: .trailing)
    static let wash = LinearGradient(colors: [.indigo.opacity(0.10), .cyan.opacity(0.055)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing)
    static let background = Color(nsColor: .windowBackgroundColor)
    static let surface = Color(nsColor: .textBackgroundColor)

    static let bytes: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    static let timestamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter
    }()
}

struct PillStyle: ButtonStyle {
    var active = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hover = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .padding(.horizontal, 13)
            .frame(height: 34)
            .foregroundStyle(active ? Color.white : Color.primary)
            .background {
                Capsule().fill(active ? Color.indigo : Theme.surface.opacity(0.88))
                Capsule().fill(Color.indigo.opacity(configuration.isPressed ? 0.22 : (hover ? 0.10 : 0)))
                Capsule().strokeBorder(Color.primary.opacity(0.10))
            }
            .opacity(enabled ? 1 : 0.5)
            .contentShape(Capsule())
            .onHover { hover = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hover)
    }
}

struct FileKind {
    let label: String
    let symbol: String
    let color: Color

    init(_ label: String, _ symbol: String, _ color: Color) {
        self.label = label
        self.symbol = symbol
        self.color = color
    }

    static func of(_ file: FileRecord, name: String) -> Self {
        let ext = (name as NSString).pathExtension.lowercased()
        if ext == "app" { return Self("Application", "app.fill", .indigo) }
        if file.isDirectory { return Self("Folder", "folder.fill", .blue) }
        switch ext {
        case "jpg", "jpeg", "png", "gif", "tiff", "heic", "webp", "svg", "avif", "bmp", "ico":
            return Self("Image", "photo.fill", .teal)
        case "mp4", "m4v", "mov", "webm", "avi", "mkv", "mpg", "wmv":
            return Self("Video", "film.fill", .purple)
        case "mp3", "wav", "m4a", "aac", "aiff", "flac", "ogg":
            return Self("Audio", "music.note", .pink)
        case "pdf": return Self("PDF", "doc.richtext.fill", .red)
        case "txt", "rtf", "doc", "docx", "pages", "md", "odt", "epub":
            return Self("Document", "doc.text.fill", .blue)
        case "xls", "xlsx", "csv", "numbers", "tsv", "ods":
            return Self("Spreadsheet", "tablecells.fill", .green)
        case "ppt", "pptx", "key", "odp":
            return Self("Presentation", "rectangle.on.rectangle.angled", .orange)
        case "zip", "7z", "tar", "gz", "rar", "bz2", "xz", "tgz", "zst":
            return Self("Archive", "archivebox.fill", .brown)
        case "swift", "m", "mm", "py", "js", "ts", "tsx", "jsx", "rb", "go", "java", "rs",
             "cpp", "h", "c", "css", "html", "sh", "json", "xml", "yaml", "sql", "kt":
            return Self("Code", "chevron.left.forwardslash.chevron.right", .indigo)
        case "pkg", "dmg", "iso": return Self("Installer", "shippingbox.fill", .orange)
        default: return Self(ext.isEmpty ? "File" : ext.uppercased(), "doc.fill", .secondary)
        }
    }
}

extension FileRecord {
    var kind: String { FileKind.of(self, name: name).label }
    var sizeKey: Int64 { size ?? -1 }
    var timeKey: Double { modified?.timeIntervalSince1970 ?? -.infinity }
}

struct RotatingIcon: View {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !active || reduceMotion)) { date in
            let time = date.date.timeIntervalSinceReferenceDate
            Image(systemName: "arrow.triangle.2.circlepath")
                .rotationEffect(.degrees(active && !reduceMotion ? time.truncatingRemainder(dividingBy: 1.4) * 360 / 1.4 : 0))
        }
    }
}

struct StatusLight: View {
    let color: Color
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 24, paused: !active || reduceMotion)) { date in
            let wave = active && !reduceMotion ? sin(date.date.timeIntervalSinceReferenceDate * 4) : 0
            Circle().fill(color).frame(width: 8, height: 8)
                .background(Circle().fill(color.opacity(0.15)).frame(width: 14, height: 14)
                    .scaleEffect(1 + wave * 0.18))
        }
    }
}
