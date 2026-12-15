import Accelerate
import CoreML
import Foundation
import Synchronization

/// GigaAM-v4 RNN-T (e2e head): Core ML mel + encoder, greedy RNN-T decoding on the CPU.
/// Unchecked only because Core ML's `MLModel` isn't marked Sendable: everything here is a `let` set
/// up in `init` (the glossary bias behind a Mutex), and a `Recognizer` calls one transcription at a time.
final class Transcriber: @unchecked Sendable {
    static let sampleRate = 16_000
    /// Longest piece the encoder accepts: 3000 mel frames.
    static let maxChunkSamples = 3000 * 160 + 160
    /// OWNSCRIBE_TRACE_BIAS=1: print each token the glossary changed (for --transcribe).
    static let traceBias = ProcessInfo.processInfo.environment["OWNSCRIBE_TRACE_BIAS"] != nil

    private struct Config: Decodable {
        let blank: Int
        let hidden: Int
        let max_symbols: Int
        let buckets: [Int]
    }

    private struct TensorInfo: Decodable {
        let shape: [Int]
        let offset: Int
    }

    enum Failure: LocalizedError {
        case damaged(String), noOutput(String)
        var errorDescription: String? {
            switch self {
            case .damaged(let f): "the model file is damaged: \(f)"
            case .noOutput(let o): "the model gave no \(o) output"
            }
        }
    }

    private let mel: MLModel
    private let encoders: [Int: MLModel]
    private let buckets: [Int]
    private let cfg: Config
    private let vocab: [String]
    private let weights: [Float]
    private let w: [String: Int]  // tensor name -> offset in `weights`
    private let tensorSize: [String: Int]
    /// The bias for the glossary last used, built again when it changes.
    private let bias = Mutex<(glossary: Glossary, bias: GlossaryBias?)>((.empty, nil))

    init(modelDir: URL, computeUnits: MLComputeUnits = .cpuAndNeuralEngine) throws {
        let melConfig = MLModelConfiguration()
        melConfig.computeUnits = .cpuOnly
        mel = try MLModel(contentsOf: modelDir.appendingPathComponent("Mel.mlmodelc"), configuration: melConfig)

        let metaData = try Data(contentsOf: modelDir.appendingPathComponent("decoder.json"))
        guard var raw = try? JSONSerialization.jsonObject(with: metaData) as? [String: Any],
              let cfgObj = raw.removeValue(forKey: "_"),
              let cfg = try? JSONDecoder().decode(Config.self, from: JSONSerialization.data(withJSONObject: cfgObj)),
              let infos = try? JSONDecoder().decode([String: TensorInfo].self, from: JSONSerialization.data(withJSONObject: raw))
        else { throw Failure.damaged("decoder.json") }
        self.cfg = cfg
        w = infos.mapValues(\.offset)
        buckets = cfg.buckets.sorted()

        let blob = try Data(contentsOf: modelDir.appendingPathComponent("decoder.bin"))
        weights = blob.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        guard let vocab = try? JSONDecoder().decode([String].self, from: Data(contentsOf: modelDir.appendingPathComponent("vocab.json")))
        else { throw Failure.damaged("vocab.json") }
        self.vocab = vocab

        // decode() reads these tensors by raw offset: each must be there and inside decoder.bin
        let H = cfg.hidden, V = vocab.count + 1
        guard H > 0, H <= 1 << 16, cfg.blank >= 0, cfg.blank < V, cfg.max_symbols > 0, !buckets.isEmpty
        else { throw Failure.damaged("decoder.json") }
        let needed = ["b": 4 * H, "w_ih": 4 * H * H, "w_hh": 4 * H * H, "embed": V * H, "pred_b": 1, "pred_w": H, "out_b": V, "out_w": V]
        var sizes: [String: Int] = [:]
        for (name, least) in needed {
            guard let t = infos[name], t.offset >= 0, t.shape.allSatisfy({ $0 > 0 }) else { throw Failure.damaged("decoder.json") }
            let (size, overflow) = t.shape.reduce((1, false)) { acc, d in
                let (p, o) = acc.0.multipliedReportingOverflow(by: d); return (p, acc.1 || o)
            }
            guard !overflow, size >= least, size <= weights.count - t.offset else { throw Failure.damaged("decoder.bin") }
            sizes[name] = size
        }
        guard sizes["out_b"] == V else { throw Failure.damaged("decoder.json") }
        tensorSize = sizes

        let encURL = modelDir.appendingPathComponent("Encoder.mlmodelc")
        encoders = try Dictionary(uniqueKeysWithValues: buckets.map { b in
            let c = MLModelConfiguration()
            c.computeUnits = computeUnits
            c.functionName = "t\(b)"
            return (b, try MLModel(contentsOf: encURL, configuration: c))
        })
    }

    /// Transcribe 16 kHz mono float samples. Audio longer than ~30 s is split at quiet points.
    func transcribe(_ samples: [Float], glossary: Glossary) throws -> String {
        let bias = bias.withLock { cached in
            if cached.glossary != glossary { cached = (glossary, GlossaryBias(glossary: glossary, vocab: vocab)) }
            return cached.bias
        }
        var parts: [String] = []
        for chunk in Self.split(samples) where chunk.count >= 1600 {
            let text = try transcribeChunk(chunk, bias: bias)
            if !text.isEmpty { parts.append(text) }
        }
        return parts.joined(separator: " ")
    }

    private func transcribeChunk(_ samples: [Float], bias: GlossaryBias?) throws -> String {
        // 1. log-mel [1, 64, F]
        let audio = try MLMultiArray(shape: [1, NSNumber(value: samples.count)], dataType: .float32)
        samples.withUnsafeBufferPointer { src in
            audio.dataPointer.assumingMemoryBound(to: Float.self).update(from: src.baseAddress!, count: samples.count)
        }
        let melOut = try mel.prediction(from: MLDictionaryFeatureProvider(dictionary: ["audio": audio]))
        guard let logmel = melOut.featureValue(for: "logmel")?.multiArrayValue, logmel.shape.count == 3, logmel.shape[1] == 64
        else { throw Failure.noOutput("logmel") }
        let frames = logmel.shape[2].intValue
        guard let bucket = buckets.first(where: { $0 >= frames }) else { return "" }

        // 2. pad to the bucket and encode -> proj [1, T', 320]
        let input = try MLMultiArray(shape: [1, 64, NSNumber(value: bucket)], dataType: .float32)
        let dst = input.dataPointer.assumingMemoryBound(to: Float.self)
        dst.initialize(repeating: 0, count: 64 * bucket)
        let ms = logmel.strides.map(\.intValue)
        logmel.withUnsafeBufferPointer(ofType: Float.self) { src in
            for m in 0..<64 {
                for t in 0..<frames { dst[m * bucket + t] = src[m * ms[1] + t * ms[2]] }
            }
        }
        let length = try MLMultiArray(shape: [1], dataType: .int32)
        length[0] = NSNumber(value: frames)
        guard let encoder = encoders[bucket] else { return "" }
        let encOut = try encoder.prediction(
            from: MLDictionaryFeatureProvider(dictionary: ["logmel": input, "length": length]))
        guard let proj = encOut.featureValue(for: "proj")?.multiArrayValue, proj.shape.count == 3
        else { throw Failure.noOutput("proj") }
        let n = min(((frames + 1) / 2 + 1) / 2, proj.shape[1].intValue)
        let dim = proj.shape[2].intValue
        // the decoder's projections must match the encoder's width
        let H = cfg.hidden, V = vocab.count + 1
        guard tensorSize["pred_b"] == dim, tensorSize["pred_w"] == dim * H, tensorSize["out_w"] == V * dim
        else { throw Failure.damaged("decoder.bin") }
        let ps = proj.strides.map(\.intValue)
        var enc = [Float](repeating: 0, count: n * dim)
        if proj.dataType == .float16 {
            proj.withUnsafeBufferPointer(ofType: Float16.self) { src in
                for t in 0..<n { for d in 0..<dim { enc[t * dim + d] = Float(src[t * ps[1] + d * ps[2]]) } }
            }
        } else {
            proj.withUnsafeBufferPointer(ofType: Float.self) { src in
                for t in 0..<n { for d in 0..<dim { enc[t * dim + d] = src[t * ps[1] + d * ps[2]] } }
            }
        }

        // 3. greedy RNN-T
        return detokenize(decode(enc, frames: n, dim: dim, bias: bias))
    }

    private func decode(_ enc: [Float], frames n: Int, dim: Int, bias: GlossaryBias?) -> [Int] {
        let H = cfg.hidden, V = vocab.count + 1, blank = cfg.blank
        var h = [Float](repeating: 0, count: H), c = h
        var gates = [Float](repeating: 0, count: 4 * H)
        var pred = [Float](repeating: 0, count: dim)
        var joint = [Float](repeating: 0, count: dim)
        var logits = [Float](repeating: 0, count: V)
        var nh = h, nc = c
        var out: [Int] = []
        // Glossary: the lowercased text emitted so far (as much as a match needs), and what it favours.
        var tail: [Unicode.Scalar] = []
        var favour = bias?.step(after: tail)

        weights.withUnsafeBufferPointer { W in
            let base = W.baseAddress!
            func gemv(_ name: String, rows: Int, cols: Int, x: UnsafePointer<Float>, y: UnsafeMutablePointer<Float>, beta: Float) {
                cblas_sgemv(CblasRowMajor, CblasNoTrans, Int32(rows), Int32(cols), 1, base + w[name]!, Int32(cols), x, 1, beta, y, 1)
            }
            /// One LSTM step on `token` (nil = start) from (h, c) into (nh, nc), then pred = Linear(nh).
            func step(_ token: Int?) {
                gates.withUnsafeMutableBufferPointer { g in
                    g.baseAddress!.update(from: base + w["b"]!, count: 4 * H)
                    if let token {
                        gemv("w_ih", rows: 4 * H, cols: H, x: base + w["embed"]! + token * H, y: g.baseAddress!, beta: 1)
                    }
                    h.withUnsafeBufferPointer { gemv("w_hh", rows: 4 * H, cols: H, x: $0.baseAddress!, y: g.baseAddress!, beta: 1) }
                }
                for j in 0..<H {
                    let i = sigmoid(gates[j]), f = sigmoid(gates[H + j])
                    let gg = tanhf(gates[2 * H + j]), o = sigmoid(gates[3 * H + j])
                    nc[j] = f * c[j] + i * gg
                    nh[j] = o * tanhf(nc[j])
                }
                pred.withUnsafeMutableBufferPointer { p in
                    p.baseAddress!.update(from: base + w["pred_b"]!, count: dim)
                    nh.withUnsafeBufferPointer { gemv("pred_w", rows: dim, cols: H, x: $0.baseAddress!, y: p.baseAddress!, beta: 1) }
                }
            }

            step(nil)
            var t = 0, symbols = 0
            while t < n {
                for d in 0..<dim { joint[d] = max(enc[t * dim + d] + pred[d], 0) }
                logits.withUnsafeMutableBufferPointer { l in
                    l.baseAddress!.update(from: base + w["out_b"]!, count: V)
                    joint.withUnsafeBufferPointer { gemv("out_w", rows: V, cols: dim, x: $0.baseAddress!, y: l.baseAddress!, beta: 1) }
                }
                var best: Float = 0
                var k: vDSP_Length = 0
                vDSP_maxvi(logits, 1, &best, &k, vDSP_Length(V))
                if let favour, let id = logits.withUnsafeBufferPointer({ favour.pick(plain: Int(k), blank: blank, logits: $0) }) {
                    if Self.traceBias { print("bias: \(Int(k) == blank ? "<blank>" : vocab[Int(k)]) -> \(vocab[id]) (\(logits[Int(k)]) vs \(logits[id]))") }
                    k = vDSP_Length(id)
                }
                if Int(k) == blank {
                    t += 1; symbols = 0
                    continue
                }
                out.append(Int(k))
                if let bias {
                    tail += bias.piece(Int(k))
                    if tail.count > bias.tailLength { tail.removeFirst(tail.count - bias.tailLength) }
                    favour = bias.step(after: tail)
                }
                h = nh; c = nc
                step(Int(k))
                symbols += 1
                if symbols >= cfg.max_symbols { t += 1; symbols = 0 }
            }
        }
        return out
    }

    private func detokenize(_ ids: [Int]) -> String {
        ids.filter { $0 > 0 && $0 < vocab.count }
            .map { vocab[$0] }
            .joined()
            .replacingOccurrences(of: "▁", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    /// Split into pieces the encoder accepts, cutting at the quietest 100 ms in the last 10 s of each piece.
    static func split(_ s: [Float]) -> [[Float]] {
        var result: [[Float]] = []
        var start = 0
        while s.count - start > maxChunkSamples {
            let hi = start + maxChunkSamples - 1600
            let cut = quietCut(s, in: max(start + 1600, hi - 10 * sampleRate)..<hi)
            result.append(Array(s[start..<cut]))
            start = cut
        }
        result.append(Array(s[start...]))
        return result
    }

    /// Middle of the quietest 100 ms window inside `range`.
    static func quietCut(_ s: [Float], in range: Range<Int>) -> Int {
        let win = 1600
        var cut = range.upperBound, best = Float.greatestFiniteMagnitude
        var i = range.lowerBound
        s.withUnsafeBufferPointer { p in
            while i + win <= min(range.upperBound, s.count) {
                var e: Float = 0
                vDSP_svesq(p.baseAddress! + i, 1, &e, vDSP_Length(win))
                if e < best { best = e; cut = i + win / 2 }
                i += win / 2
            }
        }
        return cut
    }
}

@inline(__always) private func sigmoid(_ x: Float) -> Float { 1 / (1 + expf(-x)) }
