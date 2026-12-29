import Foundation

/// File names come from another device, so nothing in them is trusted.
enum SafeFiles {
    /// One harmless path component: no folders, no hidden files, no control characters.
    static func component(_ raw: String?, fallback: String = "File") -> String {
        let last = (raw ?? "").split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        let bad = CharacterSet.controlCharacters.union(.illegalCharacters).union(CharacterSet(charactersIn: ":\u{202E}\u{202D}"))
        var name = String(String.UnicodeScalarView(last.unicodeScalars.map { bad.contains($0) ? "_" : $0 }))
        name = name.trimmingCharacters(in: .whitespaces)
        while name.hasPrefix(".") { name.removeFirst() }
        if name.isEmpty { return fallback }
        // Leave room for " (12)" and the temporary suffix inside the 255-byte limit.
        let ext = (name as NSString).pathExtension
        if name.utf8.count > 200 {
            let keepExt = !ext.isEmpty && ext.utf8.count <= 20
            var stem = keepExt ? (name as NSString).deletingPathExtension : name
            while stem.utf8.count > 170 { stem.removeLast() }
            name = keepExt ? stem + "." + ext : stem
        }
        return name
    }

    /// Folder path sent by the phone, cleaned one level at a time.
    static func folderComponents(_ raw: String?) -> [String] {
        (raw ?? "").split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init)
            .filter { !$0.allSatisfy { $0 == "." } }
            .prefix(8).map { component($0, fallback: "Folder") }
    }

    static func freeURL(for name: String, in folder: URL) -> URL {
        let fm = FileManager.default
        let first = folder.appendingPathComponent(name)
        if !fm.fileExists(atPath: first.path) { return first }
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        for n in 2... {
            let candidate = folder.appendingPathComponent(ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)")
            if !fm.fileExists(atPath: candidate.path) { return candidate }
        }
        fatalError("unreachable")
    }

    /// Same mark AirDrop and Safari leave, so macOS checks apps before they first run.
    static func quarantine(_ url: URL) {
        var target = url
        var values = URLResourceValues()
        values.quarantineProperties = [
            kLSQuarantineAgentNameKey as String: "DropBridge",
            kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String,
        ]
        try? target.setResourceValues(values)
    }
}
