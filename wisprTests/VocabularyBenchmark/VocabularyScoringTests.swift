//
//  VocabularyScoringTests.swift
//  wisprTests
//
//  Checks the benchmark's scoring on small cases whose expected numbers can be
//  counted by hand.
//

import Testing

@Suite("Vocabulary scoring Tests")
struct VocabularyScoringTests {

    @Test("Words split on spaces and apostrophes, with edge punctuation dropped")
    func testTokens() {
        #expect(VocabularyScoring.tokens("On a migré l'API d’EC2, vite !") == ["On", "a", "migré", "l", "API", "d", "EC2", "vite"])
        #expect(VocabularyScoring.tokens("Route 53.") == ["Route", "53"])
    }

    @Test("Edit distance counts one substitution and one insertion as two errors")
    func testEditDistance() {
        #expect(VocabularyScoring.editDistance(["the", "cat", "sat"], ["the", "cat", "sit", "on"]) == 2)
        #expect(VocabularyScoring.editDistance([], ["a", "b"]) == 2)
        #expect(VocabularyScoring.editDistance(["a", "b"], []) == 2)
        #expect(VocabularyScoring.editDistance(["a", "b"], ["a", "b"]) == 0)
    }

    @Test("A multi-word term is found as consecutive words")
    func testOccurrences() {
        let words = ["send", "it", "to", "amazon", "s3", "and", "Amazon", "S3"]
        #expect(VocabularyScoring.occurrences(of: ["Amazon", "S3"], in: words, caseSensitive: true) == 1)
        #expect(VocabularyScoring.occurrences(of: ["Amazon", "S3"], in: words, caseSensitive: false) == 2)
        #expect(VocabularyScoring.occurrences(of: ["S3", "and", "x"], in: ["S3"], caseSensitive: true) == 0)
    }

    @Test("A term split into two words is a miss; wrong case is an any-case hit only")
    func testTermHits() {
        let split = VocabularyScoring.score(
            reference: "I use DynamoDB", hypothesis: "I use dynamo DB",
            terms: ["DynamoDB"], vocabulary: ["DynamoDB"])
        #expect(split.expectedTerms == 1)
        #expect(split.exactTerms == 0)
        #expect(split.anyCaseTerms == 0)
        // "dynamodb" substituted by "dynamo", plus "db" inserted.
        #expect(split.wordErrors == 2)

        let lowercase = VocabularyScoring.score(
            reference: "I use DynamoDB", hypothesis: "I use dynamodb.",
            terms: ["DynamoDB"], vocabulary: ["DynamoDB"])
        #expect(lowercase.exactTerms == 0)
        #expect(lowercase.anyCaseTerms == 1)
        #expect(lowercase.wordErrors == 0)
    }

    @Test("A term the speaker did not say counts as a false insertion")
    func testFalseInsertion() {
        let score = VocabularyScoring.score(
            reference: "a swift answer", hypothesis: "a Swift answer",
            terms: [], vocabulary: ["Swift", "Soto"])
        #expect(score.falseInsertions == 1)
        #expect(score.expectedTerms == 0)
        #expect(score.exactTermRate == nil)
        #expect(score.wordErrors == 0)
    }

    @Test("Scores add up across sentences")
    func testSum() {
        let a = VocabularyScoring.score(
            reference: "Amazon S3 and Lambda", hypothesis: "Amazon S3 and lambda",
            terms: ["Amazon S3", "Lambda"], vocabulary: ["Amazon S3", "Lambda"])
        let b = VocabularyScoring.score(
            reference: "use Kiro", hypothesis: "use Kiro",
            terms: ["Kiro"], vocabulary: ["Kiro"])
        let total = a + b
        #expect(total.expectedTerms == 3)
        #expect(total.exactTerms == 2)
        #expect(total.anyCaseTerms == 3)
        #expect(total.referenceWords == 6)
        #expect(total.wordErrorRate == 0)
    }
}
