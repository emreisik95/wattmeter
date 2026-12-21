import Foundation
import CryptoKit

/// Cache parsed usage by file, never by message text. Only files still present in
/// the active directory contribute to the current snapshot.
final class TranscriptCache: @unchecked Sendable {
    private struct Record: Codable {
        let modified: Date
        let bytes: Int
        let entries: [UsageEntry]
    }
    private let lock = NSLock()
    private var records: [URL: Record] = [:]
    private let directory: URL?

    init(directory: URL? = nil) {
        self.directory = directory
        if let directory {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    func entries(at url: URL, modified: Date, bytes: Int,
                 parse: () -> [UsageEntry]?) -> [UsageEntry] {
        func valid(_ record: Record) -> Bool {
            record.modified == modified && record.bytes == bytes
        }
        return autoreleasepool {
            if let hit = lock.withLock({ records[url] }), valid(hit) { return hit.entries }
            let disk = directory.map { root in
                let key = SHA256.hash(data: Data(url.path.utf8)).map { String(format: "%02x", $0) }.joined()
                return root.appendingPathComponent(key + ".plist")
            }
            if let disk, let data = try? Data(contentsOf: disk),
               let hit = try? PropertyListDecoder().decode(Record.self, from: data), valid(hit) {
                lock.withLock { records[url] = hit }
                return hit.entries
            }
            guard let entries = parse() else { return [] }
            let record = Record(modified: modified, bytes: bytes, entries: entries)
            lock.withLock { records[url] = record }
            if let disk, let data = try? PropertyListEncoder().encode(record) {
                try? data.write(to: disk, options: .atomic)
            }
            return entries
        }
    }

    func retain(_ urls: Set<URL>) {
        lock.withLock { records = records.filter { urls.contains($0.key) } }
    }
}

/// Split in bounded blocks. A single transcript can be hundreds of MB.
enum JSONLines {
    static func read(_ url: URL, visit: (Data) -> Void) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var tail = Data()
        while try autoreleasepool(invoking: { () throws -> Bool in
            guard let block = try handle.read(upToCount: 1024 * 1024), !block.isEmpty else { return false }
            if Task.isCancelled { throw CancellationError() }
            var start = 0
            block.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress else { return }
                while start < bytes.count, let newline = memchr(base + start, 10, bytes.count - start) {
                    let end = UnsafeRawPointer(newline) - base
                    if tail.isEmpty {
                        if end > start { visit(block[start..<end]) }
                    } else {
                        tail.append(block[start..<end])
                        visit(tail)
                        tail = Data()
                    }
                    start = end + 1
                }
            }
            tail.append(block[start...])
            return true
        }) {}
        if !tail.isEmpty { visit(tail) }
    }
}
