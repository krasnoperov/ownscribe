import AppKit
import Foundation
import Synchronization

/// Words the models find hard to hear, from a plain text file anyone, or an agent, can edit:
/// one term per line, as it should be written; after a colon, other ways it may come out,
/// separated by commas. Lines starting with # are notes.
///
///     Ownscribe
///     Kubernetes: cube netties, kuber nettis
///
/// The models are steered toward the terms (and their other spellings) while decoding, and the text
/// they give is then written with the terms: other spellings replaced, the term's capitals restored.
struct Glossary: Sendable, Equatable {
    struct Term: Sendable, Equatable {
        let text: String
        let aliases: [String]
        /// The term and its other spellings.
        var surfaces: [String] { [text] + aliases }
    }

    let terms: [Term]
    static let empty = Glossary(terms: [])
    var isEmpty: Bool { terms.isEmpty }

    init(terms: [Term]) { self.terms = terms }

    init(parsing file: String) {
        var terms: [Term] = []
        for line in file.split(whereSeparator: \.isNewline) {
            let line = line.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let text = Self.tidy(parts[0])
            guard !text.isEmpty else { continue }
            let aliases = parts.count > 1
                ? parts[1].split(separator: ",").map(Self.tidy).filter { !$0.isEmpty && $0.lowercased() != text.lowercased() }
                : []
            terms.append(Term(text: text, aliases: aliases))
        }
        self.terms = terms
    }

    private static func tidy(_ s: Substring) -> String {
        s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// `text` with every other spelling, and every capitalisation, of a term written as the term.
    /// Whole words only: "pill" is not touched inside "spilled".
    func apply(to text: String) -> String {
        guard !terms.isEmpty, !text.isEmpty else { return text }
        // Longer surfaces first, so "Claude Code" is matched before "Claude".
        let pairs = terms.flatMap { t in t.surfaces.map { ($0, t.text) } }.sorted { $0.0.count > $1.0.count }
        var out = text
        for (surface, term) in pairs {
            let words = surface.split(separator: " ").map { NSRegularExpression.escapedPattern(for: String($0)) }
            let pattern = "(?<![\\p{L}\\p{N}])" + words.joined(separator: "\\s+") + "(?![\\p{L}\\p{N}])"
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out),
                                              withTemplate: NSRegularExpression.escapedTemplate(for: term))
        }
        return out
    }
}

/// The glossary file, read again whenever it has changed: edits apply to the next dictation.
final class GlossaryFile: Sendable {
    static let shared = GlossaryFile(url: AppPaths.root.appendingPathComponent("glossary.txt"))

    let url: URL
    private let cache = Mutex<(stamp: Date?, size: Int, glossary: Glossary)>((nil, -1, .empty))

    init(url: URL) { self.url = url }

    /// The terms as the file has them now; empty if there is no file.
    func current() -> Glossary {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let stamp = attrs?[.modificationDate] as? Date
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? -1
        if let hit = cache.withLock({ $0.stamp == stamp && $0.size == size ? $0.glossary : nil }) { return hit }
        let glossary = (try? String(contentsOf: url, encoding: .utf8)).map(Glossary.init(parsing:)) ?? .empty
        cache.withLock { $0 = (stamp, size, glossary) }
        return glossary
    }

    static let template = """
        # Ownscribe glossary: words the speech model finds hard to hear.
        # One term per line, written the way it should appear.
        # After a colon, other ways it may come out, separated by commas: they are written as the term.
        #
        #   Ownscribe
        #   Kubernetes: cube netties, kuber nettis
        #
        # Terms need at least three letters. Changes apply to the next dictation.

        """

    /// Open the file in the text editor, writing the notes above first if there is none.
    @MainActor
    func edit() {
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Self.template.write(to: url, atomically: true, encoding: .utf8)
        }
        NSWorkspace.shared.open(url)
    }
}

/// Glossary biasing for a greedy RNN-T decoder (shallow fusion): at each step, a token whose piece
/// starts a term at a word start, or continues one the text so far has begun, gets `boost` added to
/// its logit, and wins if that beats the plain choice. Adding to the logit is adding to its log
/// probability, the softmax's normaliser being shared. Pieces are matched as lowercased text, so
/// whichever way the decoder is spelling a term out stays boostable.
final class GlossaryBias: Sendable {
    /// FluidAudio measured 4.5 best for its RNN-T hotword bias: lower missed terms, 6 split words.
    static let boost: Float = 4.5
    static let marker: Unicode.Scalar = "\u{2581}"

    /// What to do at one decoding step.
    struct Step: Sendable {
        /// Tokens that would start a term: they may replace another word's token, not a blank
        /// (pulling a word into a frame the decoder left empty would only start it early).
        var starts = Set<Int>()
        /// Tokens that would carry on a term already begun: they may replace anything.
        var continuations = Set<Int>()
        /// Every token that fits a term here, in any case or length: when the decoder picks one of
        /// these itself, it is already on the way and is left alone.
        var onPath = Set<Int>()

        /// The token to emit instead of `plain`, if a favoured one beats it after the boost.
        func pick(plain: Int, blank: Int, logits: UnsafeBufferPointer<Float>) -> Int? {
            guard !onPath.contains(plain) else { return nil }
            var best = logits[plain], choice: Int?
            for set in plain == blank ? [continuations] : [continuations, starts] {
                for id in set where id < logits.count && id != blank && logits[id] + GlossaryBias.boost > best {
                    best = logits[id] + GlossaryBias.boost
                    choice = id
                }
            }
            return choice
        }
    }

    /// Each surface as lowercased piece text: "▁claude▁code".
    private let forms: [[Unicode.Scalar]]
    /// Lowercased piece text per token id (empty for special tokens).
    private let pieces: [[Unicode.Scalar]]
    /// fitting[form][offset]: the token ids whose piece continues that form from that offset.
    private let fitting: [[[Int]]]
    /// favoured[form][offset]: of those, the ones to boost. A word start needs more than one letter
    /// ("▁c" fits too many words to push), and where the vocabulary has a piece as the term spells it
    /// ("▁Gi" for "GigaAM") only that one: a term that falls through must not leave a lowercased word.
    private let favoured: [[[Int]]]
    /// The longest form: how much emitted text a match can need.
    let tailLength: Int

    init?(glossary: Glossary, vocab: [String]) {
        let surfaces = glossary.terms.flatMap(\.surfaces).filter { $0.filter(\.isLetter).count >= 3 }
        guard !surfaces.isEmpty else { return nil }
        let exactForms = surfaces.map { Array(Self.pieceForm($0).unicodeScalars) }
        let forms = surfaces.map { Array(Self.fold(Self.pieceForm($0)).unicodeScalars) }
        let special = { (p: String) in p.hasPrefix("<") && p.hasSuffix(">") }
        let exactPieces = vocab.map { special($0) ? [] : Array($0.precomposedStringWithCanonicalMapping.unicodeScalars) }
        let pieces = vocab.map { special($0) ? [] : Array(Self.fold($0).unicodeScalars) }
        self.forms = forms
        self.pieces = pieces
        tailLength = forms.map(\.count).max() ?? 0
        let fitting = forms.map { form in
            (0..<form.count).map { d in
                pieces.indices.filter { id in
                    let p = pieces[id]
                    return !p.isEmpty && d + p.count <= form.count && form[d..<(d + p.count)].elementsEqual(p)
                }
            }
        }
        self.fitting = fitting
        favoured = forms.indices.map { f in
            let exact = exactForms[f]
            return fitting[f].enumerated().map { d, ids in
                let long = ids.filter { d > 0 || pieces[$0].count > 2 }
                // Folding can change the length (rare: "İ"); then case is not compared.
                guard exact.count == forms[f].count else { return long }
                var byText: [[Unicode.Scalar]: [Int]] = [:]
                for id in long { byText[pieces[id], default: []].append(id) }
                return byText.values.flatMap { same in
                    let cased = same.filter { id in
                        let p = exactPieces[id]
                        return p.count == pieces[id].count && exact[d..<(d + p.count)].elementsEqual(p)
                    }
                    return cased.isEmpty ? same : cased
                }
            }
        }
    }

    private static func pieceForm(_ surface: String) -> String {
        (marker.description + surface.replacingOccurrences(of: " ", with: marker.description)).precomposedStringWithCanonicalMapping
    }

    private static func fold(_ s: String) -> String { s.lowercased().precomposedStringWithCanonicalMapping }

    /// The piece text a token adds to the tail.
    func piece(_ id: Int) -> [Unicode.Scalar] { id < pieces.count ? pieces[id] : [] }

    /// What to favour after `tail`, the lowercased piece text emitted so far (its end).
    func step(after tail: [Unicode.Scalar]) -> Step {
        var step = Step()
        for (f, form) in forms.enumerated() {
            for d in 0..<form.count where d == 0 || (tail.count >= d && tail[(tail.count - d)...].elementsEqual(form[0..<d])) {
                if d == 0 { step.starts.formUnion(favoured[f][d]) } else { step.continuations.formUnion(favoured[f][d]) }
                step.onPath.formUnion(fitting[f][d])
            }
        }
        return step
    }
}
