import CryptoKit
import Foundation

struct CaptureProgress {
    let directory: URL

    init(workbook: URL) {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let path = workbook.standardizedFileURL.resolvingSymlinksInPath().path.precomposedStringWithCanonicalMapping
        let digest = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        directory = appSupport.appendingPathComponent("LinkWord/Progress", isDirectory: true)
            .appendingPathComponent(digest, isDirectory: true)
    }

    private var manifest: URL { directory.appendingPathComponent("captures.json") }

    private struct Archive: Codable {
        let keyword: String
        let captures: [Record]
        let removedRows: [Int]?
    }

    func restore(into rows: inout [Record]) throws -> (keyword: String, count: Int, removed: [Record])? {
        guard FileManager.default.fileExists(atPath: manifest.path) else { return nil }
        let archive = try JSONDecoder().decode(Archive.self, from: Data(contentsOf: manifest))
        var captures: [Int: Record] = [:]
        for item in archive.captures { captures[item.row] = item }
        var restored = 0
        let removedIDs = Set(archive.removedRows ?? [])
        var removed: [Record] = []
        for index in rows.indices {
            let item = rows[index]
            guard let capture = captures[item.row], capture.url == item.url, capture.title == item.title,
                  capture.author == item.author, capture.platform == item.platform else { continue }
            if let name = capture.image, !name.isEmpty, name == URL(fileURLWithPath: name).lastPathComponent {
                let image = directory.appendingPathComponent(name)
                if FileManager.default.isReadableFile(atPath: image.path) {
                    rows[index].image = image.path
                    if !removedIDs.contains(item.row) { restored += 1 }
                }
            }
            rows[index].keyword = capture.keyword
            rows[index].status = capture.status
            rows[index].unavailableReason = capture.unavailableReason
            if removedIDs.contains(item.row) { removed.append(rows[index]) }
        }
        let restoredIDs = Set(removed.map(\.row))
        rows.removeAll { restoredIDs.contains($0.row) }
        return (archive.keyword, restored, removed)
    }

    func makeImageURL() throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(UUID().uuidString + ".png")
    }

    func save(_ rows: [Record], keyword: String, removed: [Record] = []) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let captures = (rows.filter { $0.image != nil || $0.status != nil || $0.unavailableReason != nil } + removed).map { item in
            var relative = item
            relative.image = item.image.map { URL(fileURLWithPath: $0).lastPathComponent }
            return relative
        }
        let archive = Archive(keyword: keyword, captures: captures, removedRows: removed.map(\.row))
        try JSONEncoder().encode(archive).write(to: manifest, options: .atomic)
    }
}
