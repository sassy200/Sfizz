import Foundation

/// What the UI needs from an .sfz file and its includes.
struct SFZText {
    var labels: [Int: String] = [:]
    var values: [Int: Double] = [:]
    var missing: [String] = []
    private var prefix = ""
    private var seen: Set<String> = []

    init() {}
    init(file: URL) {
        parse(file, base: file.deletingLastPathComponent(), depth: 0)
    }

    private mutating func parse(_ file: URL, base: URL, depth: Int) {
        guard depth < 5, let data = try? Data(contentsOf: file) else { return }
        for raw in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let line = String(raw).components(separatedBy: "//")[0]
            if let m = line.firstMatch(of: #/include\s+"([^"]+)"/#) {
                let path = String(m.1).replacingOccurrences(of: "\\", with: "/")
                parse(base.appendingPathComponent(path), base: base, depth: depth + 1)
            }
            if let m = line.firstMatch(of: #/default_path=(.+?)(?=\s+\w+=|\s*<|\s*$)/#) {
                prefix = String(m.1)
            }
            for m in line.matches(of: #/(?:^|\s|>)sample=(.+?)(?=\s+\w+=|\s*<|\s*$)/#) {
                let name = (prefix + String(m.1)).replacingOccurrences(of: "\\", with: "/")
                // Built-in waves and names with variables cannot be checked here
                guard !m.1.hasPrefix("*"), !name.contains("$"), seen.insert(name).inserted else { continue }
                if !FileManager.default.fileExists(atPath: base.appendingPathComponent(name).path) {
                    missing.append(name)
                }
            }
            for m in line.matches(of: #/label_cc(\d+)=([^<]+?)(?=\s+\w+=|\s*<|\s*$)/#) {
                if let n = Int(m.1), n < 128 { labels[n] = String(m.2) }
            }
            for m in line.matches(of: #/set_(hd)?cc(\d+)=([0-9.]+)/#) {
                if let n = Int(m.2), let v = Double(m.3) {
                    values[n] = min(1, m.1 == nil ? v / 127 : v)
                }
            }
        }
    }
}
