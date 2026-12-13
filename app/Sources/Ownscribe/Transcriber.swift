import Accelerate
import CoreML
import Foundation

/// GigaAM-v4 RNN-T (e2e head): Core ML mel + encoder, greedy RNN-T decoding on the CPU.
final class Transcriber {
    static let sampleRate = 16_000
    /// Longest piece the encoder accepts: 3000 mel frames.
    static let maxChunkSamples = 3000 * 160 + 160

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

    private let mel: MLModel
    private var encoders: [Int: MLModel] = [:]
    private let buckets: [Int]
    private let cfg: Config
    private let vocab: [String]
    private let weights: [Float]
    private let w: [String: Int]  // tensor name -> offset in `weights`

    init(modelDir: URL, computeUnits: MLComputeUnits = .cpuAndNeuralEngine) throws {
        let melConfig = MLModelConfiguration()
        melConfig.computeUnits = .cpuOnly
        mel = try MLModel(contentsOf: modelDir.appendingPathComponent("Mel.mlmodelc"), configuration: melConfig)

        let metaData = try Data(contentsOf: modelDir.appendingPathComponent("decoder.json"))
        var raw = try JSONSerialization.jsonObject(with: metaData) as! [String: Any]
        let cfgObj = raw.removeValue(forKey: "_")!
        cfg = try JSONDecoder().decode(Config.self, from: JSONSerialization.data(withJSONObject: cfgObj))
        let infos = try JSONDecoder().decode([String: TensorInfo].self, from: JSONSerialization.data(withJSONObject: raw))
        w = infos.mapValues(\.offset)
        buckets = cfg.buckets.sorted()

        let blob = try Data(contentsOf: modelDir.appendingPathComponent("decoder.bin"))
        weights = blob.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        vocab = try JSONDecoder().decode([String].self, from: Data(contentsOf: modelDir.appendingPathComponent("vocab.json")))

        let encURL = modelDir.appendingPathComponent("Encoder.mlmodelc")
        for b in buckets {
            let c = MLModelConfiguration()
            c.computeUnits = computeUnits
            c.functionName = "t\(b)"
            encoders[b] = try MLModel(contentsOf: encURL, configuration: c)
        }
    }

    /// Transcribe 16 kHz mono float samples. Audio longer than ~30 s is split at quiet points.
    func transcribe(_ samples: [Float]) throws -> String {
        var parts: [String] = []
        for chunk in Self.split(samples) where chunk.count >= 1600 {
            let text = try transcribeChunk(chunk)
            if !text.isEmpty { parts.append(text) }
        }
        return parts.joined(separator: " ")
    }

    private func transcribeChunk(_ samples: [Float]) throws -> String {
        // 1. log-mel [1, 64, F]
        let audio = try MLMultiArray(shape: [1, NSNumber(value: samples.count)], dataType: .float32)
        samples.withUnsafeBufferPointer { src in
            audio.dataPointer.assumingMemoryBound(to: Float.self).update(from: src.baseAddress!, count: samples.count)
        }
        let melOut = try mel.prediction(from: MLDictionaryFeatureProvider(dictionary: ["audio": audio]))
        let logmel = melOut.featureValue(for: "logmel")!.multiArrayValue!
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
        let encOut = try encoders[bucket]!.prediction(
            from: MLDictionaryFeatureProvider(dictionary: ["logmel": input, "length": length]))
        let proj = encOut.featureValue(for: "proj")!.multiArrayValue!
        let n = ((frames + 1) / 2 + 1) / 2
        let dim = proj.shape[2].intValue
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
        return detokenize(decode(enc, frames: n, dim: dim))
    }

    private func decode(_ enc: [Float], frames n: Int, dim: Int) -> [Int] {
        let H = cfg.hidden, V = vocab.count + 1, blank = cfg.blank
        var h = [Float](repeating: 0, count: H), c = h
        var gates = [Float](repeating: 0, count: 4 * H)
        var pred = [Float](repeating: 0, count: dim)
        var joint = [Float](repeating: 0, count: dim)
        var logits = [Float](repeating: 0, count: V)
        var nh = h, nc = c
        var out: [Int] = []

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
                if Int(k) == blank {
                    t += 1; symbols = 0
                    continue
                }
                out.append(Int(k))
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
