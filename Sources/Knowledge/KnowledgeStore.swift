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
    /// GPU batch embedding from the local engine (much faster); falls back to Apple's sentence embedding.
    var batchEmbed: (@Sendable ([String]) async -> [[Float]]?)?

    static let textExtensions: Set<String> = [
        "md", "markdown", "txt", "rtf", "html", "htm", "csv", "json", "yaml", "yml", "xml", "toml", "ini", "cfg",
        "swift", "cs", "ts", "tsx", "js", "jsx", "py", "rb", "go", "java", "kt", "c", "h", "cpp", "hpp", "m", "mm",
        "sql", "sh", "ps1", "tf", "graphql", "proto", "razor", "cshtml", "vue", "svelte", "php", "rs", "scala",
    ]
    static let docExtensions: Set<String> = ["pdf", "docx", "doc", "pages", "odt"]
    static let skipDirs: Set<String> = [".git", "node_modules", "bin", "obj", ".build", "build", "dist", "Pods", ".venv", "venv",
                                        "__pycache__", ".next", "DerivedData", ".idea", ".vs", "packages", "vendor", "coverage",
                                        ".derived", ".gradle", "target", "out", ".nuxt", ".svelte-kit", ".turbo", ".cache", "wwwroot/lib"]

    static let skipFiles: Set<String> = ["package-lock.json", "yarn.lock", "pnpm-lock.yaml", "podfile.lock", "cargo.lock",
                                         "composer.lock", "gemfile.lock", "packages.lock.json", "poetry.lock"]

    init() {
        queue.sync {
            sqlite3_open(Paths.knowledgeDB.path, &db)
            exec("PRAGMA journal_mode=WAL")
            exec("PRAGMA synchronous=NORMAL")
            exec("""
            CREATE TABLE IF NOT EXISTS chunks(id INTEGER PRIMARY KEY, source TEXT, path TEXT, idx INTEGER, text TEXT, vec BLOB);
            CREATE INDEX IF NOT EXISTS chunks_source ON chunks(source);
            CREATE TABLE IF NOT EXISTS files(source TEXT, path TEXT, mtime REAL, PRIMARY KEY(source, path));
            CREATE INDEX IF NOT EXISTS chunks_source_path ON chunks(source, path);
            CREATE VIRTUAL TABLE IF NOT EXISTS chunks_fts USING fts5(text, content='chunks', content_rowid='id');
            CREATE TRIGGER IF NOT EXISTS chunks_ai AFTER INSERT ON chunks BEGIN INSERT INTO chunks_fts(rowid, text) VALUES (new.id, new.text); END;
            CREATE TRIGGER IF NOT EXISTS chunks_ad AFTER DELETE ON chunks BEGIN INSERT INTO chunks_fts(chunks_fts, rowid, text) VALUES('delete', old.id, old.text); END;
            """)
            loadVectors()
        }
    }

    // MARK: indexing

    /// Indexes one source in two phases:
    /// 1. **Fast:** reads only new or changed files (in parallel), splits them into passages and stores them in one
    ///    transaction with full-text search. The source is searchable right away (and Claude can read it directly).
    /// 2. **Background:** adds on-device meaning embeddings in parallel, so searches also match by meaning.
    /// Returns the number of passages in the source.
    func index(_ source: KnowledgeSource, progress: @escaping (String) -> Void) async -> Int {
        let key = source.id.uuidString
        let started = Date()
        progress("Scanning \(source.name)…")
        let files = Self.collectFiles(source)
        let known = queue.sync { fileMTimes(key) }
        var todo: [(url: URL, rel: String, mtime: Double)] = []
        var seen = Set<String>()
        for f in files {
            let rel = f.path.replacingOccurrences(of: source.localPath + "/", with: "")
            let mtime = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate?.timeIntervalSince1970) ?? 0
            seen.insert(rel)
            if known[rel] != mtime { todo.append((f, rel, mtime)) }
        }
        let removed = Set(known.keys).subtracting(seen)

        // Phase 1: read + chunk in parallel, store in one transaction.
        progress("Reading \(todo.count) new or changed files in \(source.name)…")
        var results = [(rel: String, mtime: Double, chunks: [String])?](repeating: nil, count: todo.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: todo.count) { i in
            let item = todo[i]
            let ext = item.url.pathExtension.lowercased()
            let text = Self.extractText(item.url) ?? ""
            let chunks = text.isEmpty ? [] : Self.chunk(text, isCode: Self.textExtensions.contains(ext) && !["md", "txt", "markdown"].contains(ext))
            lock.lock(); results[i] = (item.rel, item.mtime, chunks); lock.unlock()
        }
        queue.sync {
            exec("BEGIN")
            for rel in removed { deletePath(key, rel) }
            for case let r? in results {
                deletePath(key, r.rel)
                for (i, c) in r.chunks.enumerated() { insert(source: key, path: r.rel, idx: i, text: c, vec: nil) }
                setMTime(key, r.rel, r.mtime)
            }
            exec("COMMIT")
        }
        let total = queue.sync { count(key) }
        progress(String(format: "%@ is searchable: %d passages from %d files (%.1f s). Adding meaning search…",
                        source.name, total, files.count, Date().timeIntervalSince(started)))

        // Phase 2: meaning-search vectors for passages that don't have one yet.
        let probe = await embedBatch(["probe"])
        let dim = probe.first?.count ?? 0
        if dim > 0 {
            // Vectors from a different embedding model have another size; redo those.
            queue.sync { exec("UPDATE chunks SET vec = NULL WHERE vec IS NOT NULL AND length(vec) != \(dim * 4)") }
        }
        let missing = queue.sync { missingVectors(key) }
        var done = 0
        for batchStart in stride(from: 0, to: missing.count, by: 1024) {
            let batch = Array(missing[batchStart..<min(missing.count, batchStart + 1024)])
            let vecs = await embedBatch(batch.map { "\($0.path)\n\($0.text)" })
            queue.sync {
                exec("BEGIN")
                for (i, item) in batch.enumerated() where i < vecs.count && !vecs[i].isEmpty { setVector(item.id, vecs[i]) }
                exec("COMMIT")
            }
            done += batch.count
            progress("Adding meaning search to \(source.name): \(done)/\(missing.count)")
        }
        queue.sync { loadVectors() }
        progress(String(format: "Indexed %@: %d passages from %d files in %.1f s", source.name, total, files.count, Date().timeIntervalSince(started)))
        return total
    }

    func remove(_ source: KnowledgeSource) {
        queue.sync {
            deleteSource(source.id.uuidString)
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM files WHERE source = ?", -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, source.id.uuidString, -1, SQLITE_TRANSIENT)
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
            loadVectors()
        }
    }

    // MARK: search

    /// Embeds with the GPU engine when it's available, otherwise with Apple's sentence embedding (in parallel).
    private func embedBatch(_ texts: [String]) async -> [[Float]] {
        if let batchEmbed, let v = await batchEmbed(texts), v.count == texts.count { return v }
        let workers = max(2, min(8, ProcessInfo.processInfo.activeProcessorCount - 2))
        let embedders = (0..<workers).map { _ in Embedder() }
        var out = [[Float]](repeating: [], count: texts.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: workers) { w in
            var i = w
            while i < texts.count {
                let v = embedders[w].embed(texts[i])
                lock.lock(); out[i] = v; lock.unlock()
                i += workers
            }
        }
        return out
    }

    func search(_ query: String, sources: [KnowledgeSource], limit: Int = 6) async -> [KnowledgeHit] {
        let q = await embedBatch([query]).first ?? []
        return searchSync(query, queryVector: q, sources: sources, limit: limit)
    }

    private func searchSync(_ query: String, queryVector q: [Float], sources: [KnowledgeSource], limit: Int) -> [KnowledgeHit] {
        let names = Dictionary(uniqueKeysWithValues: sources.map { ($0.id.uuidString, $0.name) })
        let enabled = Set(sources.filter(\.enabled).map { $0.id.uuidString })
        guard !enabled.isEmpty else { return [] }
        return queue.sync {
            var scores: [Int64: Double] = [:]
            // Meaning (cosine similarity), reciprocal-rank fused with keyword (BM25) results.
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
            let name = url.lastPathComponent.lowercased()
            if skipFiles.contains(name) || name.contains(".min.") || name.hasSuffix(".map") || name.hasSuffix(".designer.cs") { continue }
            let limit = docExtensions.contains(ext) ? 20_000_000 : 600_000   // big text files are generated, not docs
            if let size = vals?.fileSize, size > limit { continue }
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

    private func deletePath(_ source: String, _ path: String) {
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM chunks WHERE source = ? AND path = ?", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, source, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, path, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
        if sqlite3_prepare_v2(db, "DELETE FROM files WHERE source = ? AND path = ?", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, source, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, path, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
    }

    private func fileMTimes(_ source: String) -> [String: Double] {
        var out: [String: Double] = [:]
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT path, mtime FROM files WHERE source = ?", -1, &stmt, nil) == SQLITE_OK else { return out }
        sqlite3_bind_text(stmt, 1, source, -1, SQLITE_TRANSIENT)
        while sqlite3_step(stmt) == SQLITE_ROW { out[String(cString: sqlite3_column_text(stmt, 0))] = sqlite3_column_double(stmt, 1) }
        sqlite3_finalize(stmt)
        return out
    }

    private func setMTime(_ source: String, _ path: String, _ mtime: Double) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO files(source, path, mtime) VALUES (?,?,?)", -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_text(stmt, 1, source, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, path, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 3, mtime)
        sqlite3_step(stmt)
        sqlite3_finalize(stmt)
    }

    private func count(_ source: String) -> Int {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM chunks WHERE source = ?", -1, &stmt, nil) == SQLITE_OK else { return 0 }
        sqlite3_bind_text(stmt, 1, source, -1, SQLITE_TRANSIENT)
        let n = sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
        sqlite3_finalize(stmt)
        return n
    }

    private func missingVectors(_ source: String) -> [(id: Int64, path: String, text: String)] {
        var out: [(Int64, String, String)] = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT id, path, text FROM chunks WHERE source = ? AND vec IS NULL", -1, &stmt, nil) == SQLITE_OK else { return [] }
        sqlite3_bind_text(stmt, 1, source, -1, SQLITE_TRANSIENT)
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append((sqlite3_column_int64(stmt, 0), String(cString: sqlite3_column_text(stmt, 1)), String(cString: sqlite3_column_text(stmt, 2))))
        }
        sqlite3_finalize(stmt)
        return out.map { (id: $0.0, path: $0.1, text: $0.2) }
    }

    private func setVector(_ id: Int64, _ vec: [Float]) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "UPDATE chunks SET vec = ? WHERE id = ?", -1, &stmt, nil) == SQLITE_OK else { return }
        _ = vec.withUnsafeBytes { sqlite3_bind_blob(stmt, 1, $0.baseAddress, Int32($0.count), SQLITE_TRANSIENT) }
        sqlite3_bind_int64(stmt, 2, id)
        sqlite3_step(stmt)
        sqlite3_finalize(stmt)
    }

    private func insert(source: String, path: String, idx: Int, text: String, vec: [Float]?) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT INTO chunks(source, path, idx, text, vec) VALUES (?,?,?,?,?)", -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_text(stmt, 1, source, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, path, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 3, Int32(idx))
        sqlite3_bind_text(stmt, 4, text, -1, SQLITE_TRANSIENT)
        if let vec, !vec.isEmpty {
            _ = vec.withUnsafeBytes { sqlite3_bind_blob(stmt, 5, $0.baseAddress, Int32($0.count), SQLITE_TRANSIENT) }
        } else {
            sqlite3_bind_null(stmt, 5)
        }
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

/// On-device text embeddings with Apple's sentence embedding: fast enough to index a large project in about a minute.
/// (Keyword search and Claude reading the files directly cover precise lookups; this adds "means the same" matching.)
/// Vectors are L2-normalized.
final class Embedder: @unchecked Sendable {
    private let model = NLEmbedding.sentenceEmbedding(for: .english)
    private let lock = NSLock()
    static let dimension = NLEmbedding.sentenceEmbedding(for: .english)?.dimension ?? 512

    func embed(_ text: String) -> [Float] {
        lock.lock(); defer { lock.unlock() }
        // Sentence embeddings work best on a focused span: the path plus the start of the passage.
        let t = String(text.prefix(600))
        if let v = model?.vector(for: t) { return Self.normalize(v.map(Float.init)) }
        return []
    }

    private static func normalize(_ v: [Float]) -> [Float] {
        let n = sqrt(v.reduce(0) { $0 + $1 * $1 })
        return n > 0 ? v.map { $0 / n } : v
    }
}
