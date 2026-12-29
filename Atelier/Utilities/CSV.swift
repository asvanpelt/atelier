import Foundation

enum CSV {
    /// Con coma decimal (español), Excel separa las columnas por punto y coma.
    static var localSeparator: String {
        Locale.current.decimalSeparator == "," ? ";" : ","
    }

    /// Incluye BOM para que Excel reconozca los acentos.
    static func data(header: [String], rows: [[String]], separator: String = localSeparator) -> Data {
        let lines = ([header] + rows).map { $0.map(field).joined(separator: separator) }
        return Data(("\u{FEFF}" + lines.joined(separator: "\r\n") + "\r\n").utf8)
    }

    private static func field(_ value: String) -> String {
        // El texto leído de una foto puede empezar como una fórmula.
        let safe = value.first.map { "=+-@".contains($0) } == true ? "'" + value : value
        return "\"" + safe.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
