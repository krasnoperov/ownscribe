import CoreML
import CryptoKit
import Foundation

/// Builds a ready-to-run model on this Mac from the official checkpoint and a bundled recipe.
///
/// The recipe (app/Recipes/<id>) holds the Core ML graph, a few hundred KB of non-learned constants
/// and a map of which checkpoint tensor goes where in the encoder's weight.bin. The checkpoint is
/// downloaded from its original Hugging Face repo at a pinned revision and checked by sha256; the
/// assembled weight.bin is checked against the hash of the model we tested.
/// Sendable: a recipe read once, and plain values.
final class ModelInstaller: Sendable {
    struct FileInfo: Decodable { let sha256: String; let size: Int }
    struct Source: Decodable { let repo: String; let revision: String; let files: [String: FileInfo] }
    struct Fill: Decodable { let offset: Int; let length: Int; let tensor: String; let transpose: Bool }
    struct Literal: Decodable { let offset: Int; let length: Int; let at: Int }
    struct Encoder: Decodable {
        let weightSize: Int; let weightSha256: String
        let fills: [Fill]; let literals: [Literal]; let buckets: [Int]
    }
    struct DecoderTensor: Decodable {
        let name: String; let sources: [String]
        init(from decoder: Swift.Decoder) throws {
            var c = try decoder.unkeyedContainer()
            name = try c.decode(String.self)
            sources = try c.decode([String].self)
        }
    }
    struct Decoder: Decodable { let blank: Int; let hidden: Int; let maxSymbols: Int; let tensors: [DecoderTensor] }
    struct Recipe: Decodable {
        let id: String; let title: String; let source: Source
        let encoder: Encoder; let decoder: Decoder; let tokenizer: String
    }

    enum Failure: LocalizedError {
        case checksum(String), missingTensor(String), badTensor(String), badTokenizer, badCheckpoint, badRecipe
        var errorDescription: String? {
            switch self {
            case .checksum(let f): "checksum mismatch: \(f)"
            case .missingTensor(let t): "tensor missing from the checkpoint: \(t)"
            case .badTensor(let t): "unexpected tensor format: \(t)"
            case .badTokenizer: "could not read the tokenizer"
            case .badCheckpoint: "could not read the checkpoint header"
            case .badRecipe: "the model recipe is damaged"
            }
        }
    }

    /// (what is happening, fraction 0…1 or nil)
    typealias Progress = (String, Double?) -> Void

    let recipeDir: URL
    let recipe: Recipe

    init(recipeDir: URL) throws {
        self.recipeDir = recipeDir
        recipe = try JSONDecoder().decode(Recipe.self, from: Data(contentsOf: recipeDir.appendingPathComponent("recipe.json")))
    }

    static var root: URL { AppPaths.root }

    /// Where the assembled model lives.
    var installDir: URL {
        Self.root.appendingPathComponent("Models/\(recipe.id)/\(recipe.source.revision.prefix(12))", isDirectory: true)
    }

    var isInstalled: Bool {
        FileManager.default.fileExists(atPath: installDir.appendingPathComponent("installed.json").path)
    }

    var downloadSize: Int { recipe.source.files.values.reduce(0) { $0 + $1.size } }

    // MARK: - Install

    func install(sourceDir: URL? = nil, progress: @escaping Progress) async throws {
        let fm = FileManager.default
        let downloads = Self.root.appendingPathComponent("Downloads/\(recipe.id)", isDirectory: true)
        let src = sourceDir ?? downloads
        try fm.createDirectory(at: src, withIntermediateDirectories: true)

        // 1. official files
        var done = 0
        let total = downloadSize
        for (name, info) in recipe.source.files.sorted(by: { $0.key < $1.key }) {
            let file = src.appendingPathComponent(name)
            if !(try Self.matches(file, info)) {
                guard sourceDir == nil else { throw Failure.checksum(name) }
                guard let url = URL(string: "https://huggingface.co/\(recipe.source.repo)/resolve/\(recipe.source.revision)/\(name)")
                else { throw Failure.badRecipe }
                let base = done
                while true {
                    let resumed = try await Self.download(url, to: file, size: info.size) { got in
                        progress("Downloading \(self.recipe.title)", Double(base + got) / Double(total))
                    }
                    progress("Verifying the download", nil)
                    if try Self.matches(file, info) { break }
                    try? fm.removeItem(at: file)
                    // a resumed file may have been glued from two different bodies: one clean try
                    guard resumed else { throw Failure.checksum(name) }
                }
            }
            done += info.size
        }

        progress("Assembling the model", nil)
        let tmp = Self.root.appendingPathComponent("Build-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        let checkpoint = try SafeTensors(url: src.appendingPathComponent("model.safetensors"))

        // 2. encoder package: graph from the recipe, weights from the checkpoint
        let weights = try buildEncoderWeights(checkpoint)
        let pkg = tmp.appendingPathComponent("Encoder.mlpackage")
        let data = pkg.appendingPathComponent("Data/com.apple.CoreML")
        try fm.createDirectory(at: data.appendingPathComponent("weights"), withIntermediateDirectories: true)
        try fm.copyItem(at: recipeDir.appendingPathComponent("Manifest.json"), to: pkg.appendingPathComponent("Manifest.json"))
        try fm.copyItem(at: recipeDir.appendingPathComponent("Encoder.mlmodel"), to: data.appendingPathComponent("model.mlmodel"))
        try weights.write(to: data.appendingPathComponent("weights/weight.bin"))

        // 3. decoder weights + vocabulary in the layout Transcriber reads
        let out = tmp.appendingPathComponent("out", isDirectory: true)
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        try writeDecoder(checkpoint, to: out)
        let vocab = try Self.sentencePieces(Data(contentsOf: src.appendingPathComponent(recipe.tokenizer)))
        try JSONSerialization.data(withJSONObject: vocab).write(to: out.appendingPathComponent("vocab.json"))

        // 4. compile for this Mac
        progress("Compiling the model", nil)
        for (name, package) in [("Encoder", pkg), ("Mel", recipeDir.appendingPathComponent("Mel.mlpackage"))] {
            let compiled = try await MLModel.compileModel(at: package)
            try fm.moveItem(at: compiled, to: out.appendingPathComponent("\(name).mlmodelc"))
        }
        let stamp: [String: Any] = ["id": recipe.id, "revision": recipe.source.revision, "date": ISO8601DateFormatter().string(from: Date())]
        try JSONSerialization.data(withJSONObject: stamp).write(to: out.appendingPathComponent("installed.json"))

        try? fm.removeItem(at: installDir)
        try fm.createDirectory(at: installDir.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: out, to: installDir)
        if sourceDir == nil { try? fm.removeItem(at: downloads) }  // the compiled model keeps its own copy
        progress("Done", 1)
    }

    private func buildEncoderWeights(_ ckpt: SafeTensors) throws -> Data {
        let e = recipe.encoder
        guard e.weightSize > 0 else { throw Failure.badRecipe }
        var buf = Data(count: e.weightSize)
        let literal = try Data(contentsOf: recipeDir.appendingPathComponent("literal.bin"))
        // every write must land inside weight.bin and every copy come from inside literal.bin
        func fits(_ at: Int, _ length: Int, _ count: Int) -> Bool { at >= 0 && length >= 0 && at <= count - length }
        guard e.literals.allSatisfy({ fits($0.offset, $0.length, buf.count) && fits($0.at, $0.length, literal.count) }),
              e.fills.allSatisfy({ fits($0.offset, $0.length, buf.count) && $0.offset % 2 == 0 })
        else { throw Failure.badRecipe }
        try buf.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
            guard let dstBase = dst.baseAddress else { throw Failure.badRecipe }
            try literal.withUnsafeBytes { lit in
                guard let litBase = lit.baseAddress else { if e.literals.isEmpty { return }; throw Failure.badRecipe }
                for l in e.literals {
                    dstBase.advanced(by: l.offset).copyMemory(from: litBase.advanced(by: l.at), byteCount: l.length)
                }
            }
            for f in e.fills {
                let out = dstBase.advanced(by: f.offset).assumingMemoryBound(to: Float16.self)
                try ckpt.writeFloat16(f.tensor, transpose: f.transpose, into: out, count: f.length / 2)
            }
        }
        guard SHA256.hash(data: buf).hex == e.weightSha256 else { throw Failure.checksum("weight.bin") }
        return buf
    }

    private func writeDecoder(_ ckpt: SafeTensors, to dir: URL) throws {
        var floats: [Float] = []
        var meta: [String: Any] = [:]
        for t in recipe.decoder.tensors {
            var sum: [Float]? = nil
            var shape: [Int] = []
            for s in t.sources {
                let (v, sh) = try ckpt.float32(s)
                if sum != nil, sh != shape { throw Failure.badTensor(s) }
                shape = sh
                sum = sum.map { zip($0, v).map { $0 + $1 } } ?? v
            }
            guard let sum else { throw Failure.badRecipe }
            meta[t.name] = ["shape": shape, "offset": floats.count]
            floats.append(contentsOf: sum)
        }
        let d = recipe.decoder
        meta["_"] = ["blank": d.blank, "hidden": d.hidden, "max_symbols": d.maxSymbols, "buckets": recipe.encoder.buckets]
        try floats.withUnsafeBufferPointer { Data(buffer: $0) }.write(to: dir.appendingPathComponent("decoder.bin"))
        try JSONSerialization.data(withJSONObject: meta).write(to: dir.appendingPathComponent("decoder.json"))
    }

    // MARK: - Helpers

    static func matches(_ file: URL, _ info: FileInfo) throws -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              (attrs[.size] as? Int) == info.size else { return false }
        return try sha256(of: file) == info.sha256
    }

    static func sha256(of file: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: file)
        defer { try? h.close() }
        var hasher = SHA256()
        while let chunk = try h.read(upToCount: 8 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().hex
    }

    /// Downloads `url` into `dest` through `dest.part`, which survives failures and relaunches:
    /// the next attempt asks only for the missing bytes (Range). `progress` gets bytes on disk.
    /// Returns true if it continued an earlier partial file.
    @discardableResult
    static func download(_ url: URL, to dest: URL, size: Int, progress: @escaping (Int) -> Void) async throws -> Bool {
        let part = dest.appendingPathExtension("part")
        let fm = FileManager.default
        let start = partSize(part)
        if start > size { try? fm.removeItem(at: part) }
        let resumed = start > 0 && start <= size
        var failures = 0
        while true {
            let have = partSize(part)
            if have == size { break }
            do {
                try await fetch(url, into: part, from: have, progress: progress)
                // the body ended early without an error: treat it like a dropped connection
                if partSize(part) < size { throw URLError(.networkConnectionLost) }
            } catch {
                // count only failures in a row: a flaky link that keeps making progress may continue
                if partSize(part) > have { failures = 0 }
                failures += 1
                guard isTransient(error), failures < 6 else { throw error }
                try await Task.sleep(for: .seconds(min(30, 1 << failures)))
            }
            // the server sent more or less than announced: start over rather than loop
            if partSize(part) > size { try? fm.removeItem(at: part); throw Failure.checksum(dest.lastPathComponent) }
        }
        try? fm.removeItem(at: dest)
        try fm.moveItem(at: part, to: dest)
        return resumed
    }

    private static func partSize(_ file: URL) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int) ?? 0
    }

    private static func isTransient(_ error: Error) -> Bool {
        if let http = error as? HTTPStatus { return http.code == 408 || http.code == 429 || http.code >= 500 }
        guard let e = error as? URLError else { return false }
        return [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost,
                .dnsLookupFailed, .resourceUnavailable, .secureConnectionFailed, .badServerResponse,
                .cannotLoadFromNetwork, .internationalRoamingOff, .dataNotAllowed, .callIsActive].contains(e.code)
    }

    struct HTTPStatus: LocalizedError {
        let code: Int; let file: String
        var errorDescription: String? { "HTTP \(code) for \(file)" }
    }

    /// Long downloads get their own sessions: they wait out short offline spells and never cache the body.
    static var sessionConfiguration: URLSessionConfiguration {
        let c = URLSessionConfiguration.default
        c.waitsForConnectivity = true
        c.timeoutIntervalForRequest = 60  // a stall this long drops the connection; the retry resumes
        c.timeoutIntervalForResource = 6 * 3600
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return c
    }

    /// One request: appends bytes from `offset` to `part` (or rewrites it if the server ignores Range).
    private static func fetch(_ url: URL, into part: URL, from offset: Int, progress: @escaping (Int) -> Void) async throws {
        var request = URLRequest(url: url)
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        try await PartWriter(part: part, offset: offset, progress: progress).run(request)
    }

    /// Pieces of a SentencePiece model: ModelProto.pieces (field 1) -> SentencePiece.piece (field 1).
    static func sentencePieces(_ data: Data) throws -> [String] {
        var pieces: [String] = []
        let bytes = [UInt8](data)
        // reads a varint at `i`, never past `end`
        func varint(_ i: inout Int, _ end: Int) throws -> Int {
            var v = 0, shift = 0
            while true {
                guard i < end, shift < 64 else { throw Failure.badTokenizer }
                let b = bytes[i]; i += 1
                v |= Int(b & 0x7f) << shift
                if b & 0x80 == 0 { return v }
                shift += 7
            }
        }
        // skips or returns the range of one field's value; nil if it is not length-delimited
        func field(_ i: inout Int, _ end: Int) throws -> (Int, Range<Int>?) {
            let key = try varint(&i, end)
            var value: Range<Int>? = nil
            switch key & 7 {
            case 0: _ = try varint(&i, end)
            case 1: i += 8
            case 5: i += 4
            case 2:
                let len = try varint(&i, end)
                guard len >= 0, len <= end - i else { throw Failure.badTokenizer }
                value = i..<(i + len)
                i += len
            default: throw Failure.badTokenizer
            }
            guard i <= end else { throw Failure.badTokenizer }
            return (key >> 3, value)
        }
        var i = 0
        while i < bytes.count {
            let (number, value) = try field(&i, bytes.count)
            guard number == 1, let value else { continue }
            var j = value.lowerBound, piece = ""
            while j < value.upperBound {
                let (inner, text) = try field(&j, value.upperBound)
                if inner == 1, let text { piece = String(decoding: bytes[text], as: UTF8.self) }
            }
            pieces.append(piece)
        }
        guard !pieces.isEmpty else { throw Failure.badTokenizer }
        return pieces
    }
}

/// Streams one response into a .part file. Keeps whatever arrived before a failure.
private final class PartWriter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    // touched only on the session's serial delegate queue
    private let part: URL
    private let offset: Int
    private let progress: (Int) -> Void
    private var handle: FileHandle?
    private var written = 0
    private var failure: Error?
    private var done: CheckedContinuation<Void, Error>?

    init(part: URL, offset: Int, progress: @escaping (Int) -> Void) {
        self.part = part; self.offset = offset; self.progress = progress
    }

    func run(_ request: URLRequest) async throws {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: ModelInstaller.sessionConfiguration, delegate: self, delegateQueue: queue)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                queue.addOperation {
                    self.done = cont
                    task.resume()
                }
            }
        } onCancel: { task.cancel() }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        do {
            switch status {
            case 206 where offset > 0:
                guard let range = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Range"),
                      range.hasPrefix("bytes \(offset)-") else { throw URLError(.badServerResponse) }
                let h = try FileHandle(forWritingTo: part)
                try h.truncate(atOffset: UInt64(offset))  // drop a torn tail, if any
                try h.seekToEnd()
                handle = h
                written = offset
            case 200:
                // a full body (Range ignored): start the file over
                FileManager.default.createFile(atPath: part.path, contents: nil)
                handle = try FileHandle(forWritingTo: part)
                written = 0
            case 416:
                // what we have does not fit the file on the server: throw it away, the retry starts clean
                try? FileManager.default.removeItem(at: part)
                throw URLError(.badServerResponse)
            default:
                throw ModelInstaller.HTTPStatus(code: status, file: response.url?.lastPathComponent ?? part.lastPathComponent)
            }
            progress(written)
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let handle, failure == nil else { return }
        do {
            try handle.write(contentsOf: data)
            written += data.count
            progress(written)
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? handle?.close()
        handle = nil
        if let e = failure ?? error { done?.resume(throwing: e) } else { done?.resume() }
        done = nil
    }
}

/// Minimal reader for the safetensors format (8-byte header length, JSON header, raw data).
struct SafeTensors {
    struct Info { let dtype: String; let shape: [Int]; let start: Int; let end: Int }
    let data: Data
    let tensors: [String: Info]
    let base: Int

    init(url: URL) throws {
        typealias F = ModelInstaller.Failure
        data = try Data(contentsOf: url, options: .alwaysMapped)
        guard data.count >= 8 else { throw F.badCheckpoint }
        let n = data.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
        guard n <= UInt64(data.count - 8),
              let header = try? JSONSerialization.jsonObject(with: data.subdata(in: 8..<(8 + Int(n)))) as? [String: Any]
        else { throw F.badCheckpoint }
        base = 8 + Int(n)
        var t: [String: Info] = [:]
        for (k, v) in header where k != "__metadata__" {
            guard let d = v as? [String: Any], let dtype = d["dtype"] as? String,
                  let shape = d["shape"] as? [Int], shape.allSatisfy({ $0 >= 0 }),
                  let off = d["data_offsets"] as? [Int], off.count == 2,
                  off[0] >= 0, off[0] <= off[1], off[1] <= data.count - base
            else { throw F.badTensor(k) }
            t[k] = Info(dtype: dtype, shape: shape, start: off[0], end: off[1])
        }
        tensors = t
    }

    /// The tensor's element count, after checking its bytes match its dtype and shape.
    private func checked(_ name: String) throws -> (Info, Int) {
        guard let t = tensors[name] else { throw ModelInstaller.Failure.missingTensor(name) }
        let width = t.dtype == "F32" ? 4 : t.dtype == "F16" ? 2 : 0
        let (n, overflow) = t.shape.reduce((1, false)) { acc, d in
            let (p, o) = acc.0.multipliedReportingOverflow(by: d); return (p, acc.1 || o)
        }
        guard width > 0, !overflow, n <= (t.end - t.start) / width, n * width == t.end - t.start else { throw ModelInstaller.Failure.badTensor(name) }
        return (t, n)
    }

    /// Writes tensor `name` as fp16 (rows/cols swapped if `transpose`) into `out`.
    func writeFloat16(_ name: String, transpose: Bool, into out: UnsafeMutablePointer<Float16>, count: Int) throws {
        let (t, n) = try checked(name)
        guard n == count, n > 0, !transpose || t.shape.count == 2 else { throw ModelInstaller.Failure.badTensor(name) }
        let rows = transpose ? t.shape[0] : 1, cols = transpose ? t.shape[1] : n
        data.withUnsafeBytes { raw in
            guard let p = raw.baseAddress?.advanced(by: base + t.start) else { return }
            func emit(_ value: (Int) -> Float16) {
                if transpose {
                    for r in 0..<rows { for c in 0..<cols { out[c * rows + r] = value(r * cols + c) } }
                } else {
                    for i in 0..<n { out[i] = value(i) }
                }
            }
            switch t.dtype {
            case "F32": emit { Float16(p.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self)) }
            case "F16": emit { p.loadUnaligned(fromByteOffset: $0 * 2, as: Float16.self) }
            default: break
            }
        }
    }

    func float32(_ name: String) throws -> ([Float], [Int]) {
        let (t, n) = try checked(name)
        return data.withUnsafeBytes { raw in
            guard let p = raw.baseAddress?.advanced(by: base + t.start) else { return ([], t.shape) }
            let v: [Float] = t.dtype == "F16"
                ? (0..<n).map { Float(p.loadUnaligned(fromByteOffset: $0 * 2, as: Float16.self)) }
                : (0..<n).map { p.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self) }
            return (v, t.shape)
        }
    }
}

extension Digest {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
