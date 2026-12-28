import Foundation

/// Registro degli eventi, da condividere quando qualcosa non funziona.
final class DiagnosticLog: ObservableObject {
    static let shared = DiagnosticLog()

    @Published private(set) var lines: [String] = []
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    var text: String { lines.joined(separator: "\n") }

    func add(_ message: String) {
        DispatchQueue.main.async {
            self.lines.append("\(self.formatter.string(from: Date()))  \(message)")
            if self.lines.count > 800 { self.lines.removeFirst(200) }
        }
    }
}

func logLine(_ message: String) { DiagnosticLog.shared.add(message) }

extension Data {
    var hexPreview: String {
        prefix(48).map { String(format: "%02x", $0) }.joined(separator: " ")
    }
}
