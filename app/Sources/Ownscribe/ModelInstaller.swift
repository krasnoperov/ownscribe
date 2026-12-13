import CoreML
import CryptoKit
import Foundation

/// Builds a ready-to-run model on this Mac from the official checkpoint and a bundled recipe.
///
/// The recipe (app/Recipes/<id>) holds the Core ML graph, a few hundred KB of non-learned constants
/// and a map of which checkpoint tensor goes where in the encoder's weight.bin. The checkpoint is
/// downloaded from its original Hugging Face repo at a pinned revision and checked by sha256; the
/// assembled weight.bin is checked against the hash of the model we tested.
final class ModelInstaller {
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
        case checksum(String), missingTensor(String), badTensor(String), badTokenizer
        var errorDescription: String? {
            switch self {
            case .checksum(let f): "checksum mismatch: \(f)"
            case .missingTensor(let t): "tensor missing from the checkpoint: \(t)"
            case .badTensor(let t): "unexpected tensor format: \(t)"
            case .badTokenizer: "could not read the tokenizer"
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
                let url = URL(string: "https://huggingface.co/\(recipe.source.repo)/resolve/\(recipe.source.revision)/\(name)")!
                let base = done
                try await Self.download(url, to: file) { got in
                    progress("Downloading \(self.recipe.title)", Double(base + got) / Double(total))
                }
                progress("Verifying the download", nil)
                guard try Self.matches(file, info) else {
                    try? fm.removeItem(at: file)
                    throw Failure.checksum(name)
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
        var buf = Data(count: e.weightSize)
        let literal = try Data(contentsOf: recipeDir.appendingPathComponent("literal.bin"))
        try buf.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
            literal.withUnsafeBytes { lit in
                for l in e.literals {
                    dst.baseAddress!.advanced(by: l.offset).copyMemory(from: lit.baseAddress!.advanced(by: l.at), byteCount: l.length)
                }
            }
            for f in e.fills {
                let out = dst.baseAddress!.advanced(by: f.offset).assumingMemoryBound(to: Float16.self)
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
                shape = sh
                sum = sum.map { zip($0, v).map { $0 + $1 } } ?? v
            }
            meta[t.name] = ["shape": shape, "offset": floats.count]
            floats.append(contentsOf: sum!)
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

    static func download(_ url: URL, to dest: URL, progress: @escaping (Int) -> Void) async throws {
        let (tmp, response): (URL, URLResponse) = try await withCheckedThrowingContinuation { cont in
            var observation: NSKeyValueObservation?
            let task = URLSession.shared.downloadTask(with: url) { tmp, response, error in
                observation?.invalidate()
                if let error { cont.resume(throwing: error); return }
                // the temp file vanishes when this handler returns: move it first
                let keep = dest.appendingPathExtension("part")
                try? FileManager.default.removeItem(at: keep)
                do {
                    try FileManager.default.moveItem(at: tmp!, to: keep)
                    cont.resume(returning: (keep, response!))
                } catch { cont.resume(throwing: error) }
            }
            observation = task.progress.observe(\.completedUnitCount) { p, _ in progress(Int(p.completedUnitCount)) }
            task.resume()
        }
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode) for \(url.lastPathComponent)"])
        }
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tmp, to: dest)
    }

    /// Pieces of a SentencePiece model: ModelProto.pieces (field 1) -> SentencePiece.piece (field 1).
    static func sentencePieces(_ data: Data) throws -> [String] {
        var pieces: [String] = []
        let bytes = [UInt8](data)
        var i = 0
        func varint() throws -> Int {
            var v = 0, shift = 0
            while true {
                guard i < bytes.count else { throw Failure.badTokenizer }
                let b = bytes[i]; i += 1
                v |= Int(b & 0x7f) << shift
                if b & 0x80 == 0 { return v }
                shift += 7
            }
        }
        while i < bytes.count {
            let key = try varint()
            let field = key >> 3, wire = key & 7
            switch wire {
            case 0: _ = try varint()
            case 1: i += 8
            case 5: i += 4
            case 2:
                let len = try varint()
                let end = i + len
                if field == 1 {
                    var j = i, piece = ""
                    while j < end {
                        // inner message: read key/len manually with a local cursor
                        var k = 0, shift = 0
                        while true { let b = bytes[j]; j += 1; k |= Int(b & 0x7f) << shift; if b & 0x80 == 0 { break }; shift += 7 }
                        switch k & 7 {
                        case 0: while bytes[j] & 0x80 != 0 { j += 1 }; j += 1
                        case 5: j += 4
                        case 1: j += 8
                        case 2:
                            var l = 0, s = 0
                            while true { let b = bytes[j]; j += 1; l |= Int(b & 0x7f) << s; if b & 0x80 == 0 { break }; s += 7 }
                            if k >> 3 == 1 { piece = String(decoding: bytes[j..<(j + l)], as: UTF8.self) }
                            j += l
                        default: throw Failure.badTokenizer
                        }
                    }
                    pieces.append(piece)
                }
                i = end
            default: throw Failure.badTokenizer
            }
        }
        guard !pieces.isEmpty else { throw Failure.badTokenizer }
        return pieces
    }
}

/// Minimal reader for the safetensors format (8-byte header length, JSON header, raw data).
struct SafeTensors {
    struct Info { let dtype: String; let shape: [Int]; let start: Int; let end: Int }
    let data: Data
    let tensors: [String: Info]
    let base: Int

    init(url: URL) throws {
        data = try Data(contentsOf: url, options: .alwaysMapped)
        let n = data.withUnsafeBytes { Int($0.loadUnaligned(as: UInt64.self).littleEndian) }
        let header = try JSONSerialization.jsonObject(with: data.subdata(in: 8..<(8 + n))) as! [String: Any]
        var t: [String: Info] = [:]
        for (k, v) in header where k != "__metadata__" {
            let d = v as! [String: Any]
            let off = d["data_offsets"] as! [Int]
            t[k] = Info(dtype: d["dtype"] as! String, shape: d["shape"] as! [Int], start: off[0], end: off[1])
        }
        tensors = t
        base = 8 + n
    }

    /// Writes tensor `name` as fp16 (rows/cols swapped if `transpose`) into `out`.
    func writeFloat16(_ name: String, transpose: Bool, into out: UnsafeMutablePointer<Float16>, count: Int) throws {
        guard let t = tensors[name] else { throw ModelInstaller.Failure.missingTensor(name) }
        let n = t.shape.reduce(1, *)
        guard n == count, !transpose || t.shape.count == 2 else { throw ModelInstaller.Failure.badTensor(name) }
        let rows = transpose ? t.shape[0] : 1, cols = transpose ? t.shape[1] : n
        data.withUnsafeBytes { raw in
            let p = raw.baseAddress!.advanced(by: base + t.start)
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
        guard t.dtype == "F32" || t.dtype == "F16" else { throw ModelInstaller.Failure.badTensor(name) }
    }

    func float32(_ name: String) throws -> ([Float], [Int]) {
        guard let t = tensors[name] else { throw ModelInstaller.Failure.missingTensor(name) }
        let n = t.shape.reduce(1, *)
        return data.withUnsafeBytes { raw in
            let p = raw.baseAddress!.advanced(by: base + t.start)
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
