import Foundation

/// A .cube file on disk (parsed lazily, only when selected).
nonisolated struct LUTEntry: Identifiable, Hashable, Sendable {
    let url: URL
    var id: String { url.lastPathComponent }
    var name: String {
        url.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "_", with: " ")
    }
}

/// A parsed 3D LUT, ready for CIColorCubeWithColorSpace (RGBA float32, red fastest).
nonisolated struct FilmLUT: Sendable {
    let dimension: Int
    let data: Data
}

enum LUTLibrary {
    static var userDirectory: URL {
        let dir = URL.documentsDirectory.appending(path: "LUTs", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// .cube files bundled with the app (folder "LUTs" or loose) plus any imported by the user.
    static func entries() -> [LUTEntry] {
        var urls = Bundle.main.urls(forResourcesWithExtension: "cube", subdirectory: "LUTs") ?? []
        urls += Bundle.main.urls(forResourcesWithExtension: "cube", subdirectory: nil) ?? []
        let imported = (try? FileManager.default.contentsOfDirectory(at: userDirectory, includingPropertiesForKeys: nil)) ?? []
        urls += imported.filter { $0.pathExtension.lowercased() == "cube" }
        return urls.map(LUTEntry.init(url:))
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func importFile(_ source: URL) throws {
        let target = userDirectory.appendingPathComponent(source.lastPathComponent)
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.copyItem(at: source, to: target)
    }
}

nonisolated enum CubeParser {
    static func parse(url: URL) throws -> FilmLUT {
        let text = try String(contentsOf: url, encoding: .utf8)
        var size = 0
        var values: [Float] = []

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("TITLE") || line.hasPrefix("DOMAIN_") { continue }
            if line.hasPrefix("LUT_1D_SIZE") { throw AppError.badLUT("1D LUTs are not supported") }
            if line.hasPrefix("LUT_3D_SIZE") {
                size = Int(line.split(separator: " ").last ?? "") ?? 0
                guard (2...128).contains(size) else { throw AppError.badLUT("unsupported LUT_3D_SIZE") }
                values.reserveCapacity(size * size * size * 4)
                continue
            }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 3,
                  let r = Float(parts[0]), let g = Float(parts[1]), let b = Float(parts[2]) else { continue }
            values.append(contentsOf: [r, g, b, 1])
        }

        guard size > 0, values.count == size * size * size * 4 else {
            throw AppError.badLUT("expected \(size * size * size) entries")
        }
        return FilmLUT(dimension: size, data: values.withUnsafeBufferPointer { Data(buffer: $0) })
    }
}
