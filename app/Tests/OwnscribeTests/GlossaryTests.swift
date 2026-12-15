import Foundation
import Testing
@testable import Ownscribe

@Suite("Glossary")
struct GlossaryTests {
    @Test func readsTermsAliasesAndSkipsNotes() {
        let g = Glossary(parsing: """
            # a note
              Ownscribe
            Claude   Code: cloud code ,  clod code, Claude Code

            : nothing before the colon
            """)
        #expect(g.terms == [
            .init(text: "Ownscribe", aliases: []),
            .init(text: "Claude Code", aliases: ["cloud code", "clod code"]),
        ])
    }

    @Test func writesAliasesAndCasingAsTheTerm() {
        let g = Glossary(parsing: "Claude Code: cloud code\nClaude\nGigaAM: giga am")
        #expect(g.apply(to: "ask cloud  Code, then claude; gigaam or Giga AM") == "ask Claude Code, then Claude; GigaAM or GigaAM")
    }

    @Test func touchesWholeWordsOnly() {
        let g = Glossary(parsing: "pill")
        #expect(g.apply(to: "Pill spilled pills") == "pill spilled pills")
    }

    @Test func fileIsReadAgainWhenItChanges() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("glossary-\(UUID()).txt")
        defer { try? FileManager.default.removeItem(at: url) }
        let file = GlossaryFile(url: url)
        #expect(file.current().isEmpty)
        try "Ownscribe".write(to: url, atomically: true, encoding: .utf8)
        #expect(file.current().terms.map(\.text) == ["Ownscribe"])
        try "Ownscribe\nParakeet".write(to: url, atomically: true, encoding: .utf8)
        #expect(file.current().terms.map(\.text) == ["Ownscribe", "Parakeet"])
    }

    // A tiny vocabulary: ids are positions, the blank is one past the end.
    private let vocab = ["<unk>", "▁c", "▁C", "▁cl", "aude", "▁code", "▁Code", "▁cat", "s"]
    private var blank: Int { vocab.count }
    private func id(_ piece: String) -> Int { vocab.firstIndex(of: piece)! }
    private func tail(_ pieces: String...) -> [Unicode.Scalar] {
        Array(pieces.joined().lowercased().unicodeScalars)
    }
    /// Logits with `plain` on top and every other token a little lower.
    private func pick(_ step: GlossaryBias.Step, plain: Int) -> Int? {
        var logits = [Float](repeating: 10, count: vocab.count + 1)
        logits[plain] = 12
        return logits.withUnsafeBufferPointer { step.pick(plain: plain, blank: blank, logits: $0) }
    }

    @Test func startsATermInPlaceOfAnotherWordButNotOfABlank() throws {
        let bias = try #require(GlossaryBias(glossary: Glossary(parsing: "Claude Code"), vocab: vocab))
        let start = bias.step(after: [])
        #expect(pick(start, plain: id("▁cat")) == id("▁cl"))
        #expect(pick(start, plain: blank) == nil)
        // "▁c" is too short to push, but the decoder choosing it is already on the way.
        #expect(!start.starts.contains(id("▁c")))
        #expect(pick(start, plain: id("▁C")) == nil)
    }

    @Test func carriesOnABegunTermEvenOverABlank() throws {
        let bias = try #require(GlossaryBias(glossary: Glossary(parsing: "Claude Code"), vocab: vocab))
        #expect(pick(bias.step(after: tail("▁cl")), plain: blank) == id("aude"))
        // "▁Code" or "▁C" (then "ode"): either spells the term on, cased as the term.
        let next = pick(bias.step(after: tail("▁cl", "aude")), plain: id("s"))
        #expect(next == id("▁Code") || next == id("▁C"))
    }

    @Test func prefersThePieceCasedAsTheTerm() throws {
        let bias = try #require(GlossaryBias(glossary: Glossary(parsing: "Claude Code"), vocab: vocab))
        let step = bias.step(after: tail("▁cl", "aude"))
        #expect(step.continuations.contains(id("▁Code")))
        #expect(!step.continuations.contains(id("▁code")))
    }

    @Test func skipsTermsShorterThanThreeLetters() {
        #expect(GlossaryBias(glossary: Glossary(parsing: "Go\nAI"), vocab: vocab) == nil)
    }
}
