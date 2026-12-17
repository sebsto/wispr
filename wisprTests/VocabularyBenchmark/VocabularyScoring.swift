//
//  VocabularyScoring.swift
//  wisprTests
//
//  Scores one transcription against the sentence that was read aloud: how many
//  vocabulary terms came out spelled right, how many terms appeared that were
//  never said, and the word error rate of the whole sentence.
//

import Foundation

/// Text scoring used by the vocabulary benchmark. Pure functions, no engine involved.
nonisolated enum VocabularyScoring {

    /// The score of one transcription.
    struct Score: Codable, Equatable, Sendable {
        /// Term occurrences in the reference sentence.
        var expectedTerms = 0
        /// Expected terms found with the exact spelling and case ("DynamoDB").
        var exactTerms = 0
        /// Expected terms found when case is ignored ("dynamodb").
        var anyCaseTerms = 0
        /// Vocabulary terms in the transcription, exact case, beyond those in the reference.
        /// A rewrite of an ordinary word ("swift" to "Swift") counts here.
        var falseInsertions = 0
        /// Words in the reference sentence.
        var referenceWords = 0
        /// Word-level edit distance between reference and transcription, ignoring case.
        var wordErrors = 0

        static func + (lhs: Score, rhs: Score) -> Score {
            Score(
                expectedTerms: lhs.expectedTerms + rhs.expectedTerms,
                exactTerms: lhs.exactTerms + rhs.exactTerms,
                anyCaseTerms: lhs.anyCaseTerms + rhs.anyCaseTerms,
                falseInsertions: lhs.falseInsertions + rhs.falseInsertions,
                referenceWords: lhs.referenceWords + rhs.referenceWords,
                wordErrors: lhs.wordErrors + rhs.wordErrors)
        }

        /// Share of expected terms spelled exactly right, or `nil` when none were expected.
        var exactTermRate: Double? {
            expectedTerms == 0 ? nil : Double(exactTerms) / Double(expectedTerms)
        }

        /// Share of expected terms found ignoring case, or `nil` when none were expected.
        var anyCaseTermRate: Double? {
            expectedTerms == 0 ? nil : Double(anyCaseTerms) / Double(expectedTerms)
        }

        /// Word error rate, or `nil` for an empty reference.
        var wordErrorRate: Double? {
            referenceWords == 0 ? nil : Double(wordErrors) / Double(referenceWords)
        }
    }

    /// Scores `hypothesis` against `reference`.
    ///
    /// - Parameters:
    ///   - terms: The terms said in this sentence, in their canonical spelling.
    ///   - vocabulary: Every term of the benchmark, used to count false insertions.
    static func score(
        reference: String, hypothesis: String, terms: [String], vocabulary: [String]
    ) -> Score {
        let ref = tokens(reference)
        let hyp = tokens(hypothesis)

        var score = Score()
        score.referenceWords = ref.count
        score.wordErrors = editDistance(ref.map { $0.lowercased() }, hyp.map { $0.lowercased() })

        for term in Set(terms) {
            let termTokens = tokens(term)
            let expected = occurrences(of: termTokens, in: ref, caseSensitive: true)
            score.expectedTerms += expected
            score.exactTerms += min(expected, occurrences(of: termTokens, in: hyp, caseSensitive: true))
            score.anyCaseTerms += min(expected, occurrences(of: termTokens, in: hyp, caseSensitive: false))
        }

        for term in Set(vocabulary) {
            let termTokens = tokens(term)
            let said = occurrences(of: termTokens, in: ref, caseSensitive: true)
            let heard = occurrences(of: termTokens, in: hyp, caseSensitive: true)
            score.falseInsertions += max(0, heard - said)
        }
        return score
    }

    /// Splits text into words.
    ///
    /// Words are separated by white space and apostrophes, so the French "l'API"
    /// gives "l" and "API". Punctuation at either end of a word is dropped;
    /// punctuation inside a word is kept.
    static func tokens(_ text: String) -> [String] {
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "'’"))
        let edges = CharacterSet.punctuationCharacters.union(.symbols)
        return text.components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: edges) }
            .filter { !$0.isEmpty }
    }

    /// Number of non-overlapping times `term` appears as consecutive words in `words`.
    static func occurrences(of term: [String], in words: [String], caseSensitive: Bool) -> Int {
        guard !term.isEmpty, term.count <= words.count else { return 0 }
        let normalize: (String) -> String = caseSensitive ? { $0 } : { $0.lowercased() }
        let needle = term.map(normalize)
        let haystack = words.map(normalize)

        var count = 0
        var index = 0
        while index + needle.count <= haystack.count {
            if Array(haystack[index..<(index + needle.count)]) == needle {
                count += 1
                index += needle.count
            } else {
                index += 1
            }
        }
        return count
    }

    /// Fewest word insertions, deletions and substitutions turning `a` into `b`.
    static func editDistance(_ a: [String], _ b: [String]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                let substitution = previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1)
                current[j] = min(previous[j] + 1, current[j - 1] + 1, substitution)
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }
}
