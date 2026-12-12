import Foundation
import NaturalLanguage
import PDFKit
import SQLite3

struct KnowledgeSource: Identifiable, Codable, Equatable {
    enum Kind: String, Codable, CaseIterable {
        case folder, repository, document
        var label: String {
            switch self {
            case .folder: return "folder"
            case .repository: return "code repository"
            case .document: return "document"
            }
        }
    }
    var id = UUID()
    var kind: Kind
    var name: String
    var localPath: String
    var remoteURL: String = ""
    var notes: String = ""
    var enabled = true
    var lastIndexed: Date?
    var chunkCount = 0
}

struct KnowledgeHit {
    let source: String
    let path: String
    let text: String
    let score: Double
}

/// Local knowledge index: documents are split into passages, embedded on-device
/// (NaturalLanguage), and stored in SQLite with a full-text index. Search mixes meaning and keywords.
/// Code repositories are also handed to Claude directly so it can read and grep them live.
final class KnowledgeStore: @unchecked Sendable {
    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "com.dlundh.DanielAvatar.knowledge")
    private var vectors: [(id: Int64, vec: [Float])] = []
    private let embedder = Embedder()

    static let textExtensions: Set<String> = [
        "md", "markdown", "txt", "rtf", "html", "htm", "csv", "json", "yaml", "yml", "xml", "toml", "ini", "cfg",
        "swift", "cs", "ts", "tsx", "js", "jsx", "py", "rb", "go", "java", "kt", "c", "h", "cpp", "hpp", "m", "mm",
        "sql", "sh", "ps1", "tf", "graphql", "proto", "razor", "cshtml", "vue", "svelte", "php", "rs", "scala",
    ]
    static let docExtensions: Set<String> = ["pdf", "docx", "doc", "pages", "odt"]
    static let skipDirs: Set<String> = [".git", "node_modules", "bin", "obj", ".build", "build", "dist", "Pods", ".venv", "venv",
                                        "__pycache__", ".next", "DerivedData", ".idea", ".vs", "packages", "vendor", "coverage"]

    init() {
        queue.sync {
            sqlite3_open(Paths.knowledgeDB.path, &db)
            exec("PRAGMA journal_mode=WAL")
            exec("""
            CREATE TABLE IF NOT EXISTS chunks(id INTEGER PRIMARY KEY, source TEXT, path TEXT, idx INTEGER, text TEXT, vec BLOB);
            CREATE INDEX IF NOT EXISTS chunks_source ON chunks(source);
            CREATE VIRTUAL TABLE IF NOT EXISTS chunks_fts USING fts5(text, content='chunks', content_rowid='id');
            CREATE TRIGGER IF NOT EXISTS chunks_ai AFTER INSERT ON chunks BEGIN INSERT INTO chunks_fts(rowid, text) VALUES (new.id, new.text); END;
            CREATE TRIGGER IF NOT EXISTS chunks_ad AFTER DELETE ON chunks BEGIN INSERT INTO chunks_fts(chunks_fts, rowid, text) VALUES('delete', old.id, old.text); END;
            """)
            loadVectors()
        }
    }

    // MARK: indexing

    /// Re-indexes one source. Returns the number of passages stored.
    func index(_ source: KnowledgeSource, progress: @escaping (String) -> Void) async -> Int {
        let files = Self.collectFiles(source)
        let sourceKey = source.id.uuidString
        queue.sync { deleteSource(sourceKey) }
        var count = 0
        for (n, file) in files.enumerated() {
            if n % 20 == 0 { progress("Indexing \(source.name): \(n)/\(files.count) files") }
            guard let text = Self.extractText(file), !text.isEmpty else { continue }
            let rel = file.path.replacingOccurrences(of: source.localPath + "/", with: "")
            let chunks = Self.chunk(text, isCode: Self.textExtensions.contains(file.pathExtension.lowercased()) && !["md", "txt", "markdown"].contains(file.pathExtension.lowercased()))
            for (i, c) in chunks.enumerated() {
                let vec = embedder.embed("\(rel)\n\(c)")
                queue.sync { insert(source: sourceKey, path: rel, idx: i, text: c, vec: vec) }
                count += 1
            }
            if count > 60_000 { break }
        }
        queue.sync { loadVectors() }
        progress("Indexed \(source.name): \(count) passages from \(files.count) files")
        return count
    }

    func remove(_ source: KnowledgeSource) {
        queue.sync { deleteSource(source.id.uuidString); loadVectors() }
    }

    // MARK: search

    func search(_ query: String, sources: [KnowledgeSource], limit: Int = 6) -> [KnowledgeHit] {
        let names = Dictionary(uniqueKeysWithValues: sources.map { ($0.id.uuidString, $0.name) })
        let enabled = Set(sources.filter(\.enabled).map { $0.id.uuidString })
        guard !enabled.isEmpty else { return [] }
        return queue.sync {
            var scores: [Int64: Double] = [:]
            // Meaning (cosine similarity), reciprocal-rank fused with keyword (BM25) results.
            let q = embedder.embed(query)
            if !q.isEmpty {
                let ranked = vectors.map { ($0.id, Self.dot(q, $0.vec)) }.sorted { $0.1 > $1.1 }.prefix(40)
                for (rank, item) in ranked.enumerated() { scores[item.0, default: 0] += 1.0 / Double(60 + rank) }
            }
            let terms = query.lowercased().split { !$0.isLetter && !$0.isNumber }.filter { $0.count > 2 }.map { "\"\($0)\"" }
            if !terms.isEmpty {
                let sql = "SELECT rowid FROM chunks_fts WHERE chunks_fts MATCH ? ORDER BY bm25(chunks_fts) LIMIT 40"
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                    sqlite3_bind_text(stmt, 1, terms.joined(separator: " OR "), -1, SQLITE_TRANSIENT)
                    var rank = 0
                    while sqlite3_step(stmt) == SQLITE_ROW {
                        scores[sqlite3_column_int64(stmt, 0), default: 0] += 1.0 / Double(60 + rank)
                        rank += 1
                    }
                }
                sqlite3_finalize(stmt)
            }
            var hits: [KnowledgeHit] = []
            for (id, score) in scores.sorted(by: { $0.value > $1.value }) {
                guard hits.count < limit else { break }
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, "SELECT source, path, text FROM chunks WHERE id = ?", -1, &stmt, nil) == SQLITE_OK else { continue }
                sqlite3_bind_int64(stmt, 1, id)
                if sqlite3_step(stmt) == SQLITE_ROW {
                    let src = String(cString: sqlite3_column_text(stmt, 0))
                    if enabled.contains(src) {
                        hits.append(KnowledgeHit(source: names[src] ?? "?", path: String(cString: sqlite3_column_text(stmt, 1)),
                                                 text: String(cString: sqlite3_column_text(stmt, 2)), score: score))
                    }
                }
                sqlite3_finalize(stmt)
            }
            return hits
        }
    }

    /// Formats hits as context for a prompt.
    static func contextBlock(_ hits: [KnowledgeHit]) -> String {
        guard !hits.isEmpty else { return "" }
        var s = "Possibly relevant passages from the knowledge base (verify before relying on them):\n"
        for h in hits { s += "--- \(h.source) › \(h.path)\n\(h.text.prefix(900))\n" }
        return s
    }

    // MARK: files

    static func collectFiles(_ source: KnowledgeSource) -> [URL] {
        let root = URL(fileURLWithPath: source.localPath)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDir) else { return [] }
        if !isDir.boolValue { return [root] }
        var out: [URL] = []
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey]
        guard let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return [] }
        for case let url as URL in en {
            let vals = try? url.resourceValues(forKeys: Set(keys))
            if vals?.isDirectory == true {
                if skipDirs.contains(url.lastPathComponent) { en.skipDescendants() }
                continue
            }
            let ext = url.pathExtension.lowercased()
            guard textExtensions.contains(ext) || docExtensions.contains(ext) else { continue }
            if let size = vals?.fileSize, size > 2_000_000 { continue }
            out.append(url)
            if out.count > 20_000 { break }
        }
        return out
    }

    static func extractText(_ url: URL) -> String? {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "pdf":
            return PDFDocument(url: url)?.string
        case "docx", "doc", "rtf", "odt", "html", "htm":
            return (try? NSAttributedString(url: url, options: [:], documentAttributes: nil))?.string
        default:
            guard let data = try? Data(contentsOf: url), !data.contains(0) else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
    }

    static func chunk(_ text: String, isCode: Bool) -> [String] {
        let size = isCode ? 1400 : 1100, overlap = 200
        var chunks: [String] = []
        var current = ""
        for para in text.components(separatedBy: isCode ? "\n\n" : "\n\n") {
            if current.count + para.count > size, !current.isEmpty {
                chunks.append(current)
                current = String(current.suffix(overlap))
            }
            if para.count > size * 2 {
                var rest = Substring(para)
                while !rest.isEmpty {
                    let piece = rest.prefix(size)
                    chunks.append(current + piece)
                    current = ""
                    rest = rest.dropFirst(size - overlap > 0 ? size - overlap : size)
                    if rest.count < overlap { break }
                }
            } else {
                current += (current.isEmpty ? "" : "\n\n") + para
            }
        }
        if !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { chunks.append(current) }
        return chunks
    }

    // MARK: sqlite

    private func exec(_ sql: String) { sqlite3_exec(db, sql, nil, nil, nil) }

    private func deleteSource(_ key: String) {
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM chunks WHERE source = ?", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, key, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
    }

    private func insert(source: String, path: String, idx: Int, text: String, vec: [Float]) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT INTO chunks(source, path, idx, text, vec) VALUES (?,?,?,?,?)", -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_text(stmt, 1, source, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, path, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 3, Int32(idx))
        sqlite3_bind_text(stmt, 4, text, -1, SQLITE_TRANSIENT)
        vec.withUnsafeBytes { sqlite3_bind_blob(stmt, 5, $0.baseAddress, Int32($0.count), SQLITE_TRANSIENT) }
        sqlite3_step(stmt)
        sqlite3_finalize(stmt)
    }

    private func loadVectors() {
        vectors = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT id, vec FROM chunks", -1, &stmt, nil) == SQLITE_OK else { return }
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = sqlite3_column_int64(stmt, 0)
            let bytes = Int(sqlite3_column_bytes(stmt, 1))
            guard bytes > 0, let blob = sqlite3_column_blob(stmt, 1) else { continue }
            let vec = Array(UnsafeBufferPointer(start: blob.assumingMemoryBound(to: Float.self), count: bytes / MemoryLayout<Float>.size))
            vectors.append((id, vec))
        }
        sqlite3_finalize(stmt)
    }

    private static func dot(_ a: [Float], _ b: [Float]) -> Double {
        guard a.count == b.count else { return 0 }
        var s: Float = 0
        for i in 0..<a.count { s += a[i] * b[i] }
        return Double(s)
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// On-device text embeddings: Apple's contextual embedding model when available, otherwise the
/// static sentence embedding. Vectors are L2-normalized.
final class Embedder: @unchecked Sendable {
    private let contextual: NLContextualEmbedding? = {
        guard let e = NLContextualEmbedding(language: .english) else { return nil }
        if !e.hasAvailableAssets { e.requestAssets { _, _ in } }
        return e
    }()
    private lazy var sentence = NLEmbedding.sentenceEmbedding(for: .english)
    private var loaded = false
    private let lock = NSLock()

    func embed(_ text: String) -> [Float] {
        lock.lock(); defer { lock.unlock() }
        let t = String(text.prefix(1200))
        if let c = contextual, c.hasAvailableAssets {
            if !loaded { try? c.load(); loaded = true }
            if let result = try? c.embeddingResult(for: t, language: .english) {
                var sum = [Double](repeating: 0, count: c.dimension)
                var n = 0
                result.enumerateTokenVectors(in: t.startIndex..<t.endIndex) { vec, _ in
                    for i in 0..<min(vec.count, sum.count) { sum[i] += vec[i] }
                    n += 1
                    return true
                }
                if n > 0 { return Self.normalize(sum.map { Float($0 / Double(n)) }) }
            }
        }
        if let v = sentence?.vector(for: t) { return Self.normalize(v.map(Float.init)) }
        return []
    }

    private static func normalize(_ v: [Float]) -> [Float] {
        let n = sqrt(v.reduce(0) { $0 + $1 * $1 })
        return n > 0 ? v.map { $0 / n } : v
    }
}
