import Testing
@testable import LipSyncDecoding

struct PersonalNamesTests {
    let saved = ["hello my name is robin miles": "Hello my name is Rowan Miles",
                 "my name is robert mills": "My name is rowan miles",
                 "my name is robin": "My name is Rowan"]

    @Test func namePartCanMoveAcrossSentences() {
        #expect(PersonalNames.name(in: "Hi, my name is rowan miles.") == "Rowan Miles")
        #expect(PersonalNames.resolve("My name is robin miles!", corrections: saved) == "My name is Rowan Miles!")
        #expect(PersonalNames.resolve("Please call robin miles tomorrow.", corrections: saved) == "Please call Rowan Miles tomorrow.")
        #expect(PersonalNames.resolve("My name is robin", corrections: saved) == "My name is Rowan")
        #expect(PersonalNames.resolve("robin miles", corrections: saved) == "Rowan Miles")
        #expect(PersonalNames.resolve("My name is another guess", corrections: [:],
                                      visual: [("Rowan Miles", 0.61)]) == "My name is Rowan Miles")
    }

    @Test func abstainsWhenAmbiguousOrUnsupported() {
        #expect(PersonalNames.name(in: "My name is not Rowan") == nil)
        #expect(PersonalNames.name(in: "My name is Rowan and I") == nil)
        #expect(PersonalNames.resolve("My name is Sandy Jones", corrections: saved) == nil)
        #expect(PersonalNames.resolve("A robin landed.", corrections: saved) == nil)
        #expect(PersonalNames.resolve("Meet robin milestone", corrections: saved) == nil)
        #expect(PersonalNames.resolve("My name is unknown person", corrections: saved,
                                      visual: [("Rowan Miles", 0.64), ("Ronan Hall", 0.66)]) == nil)
        #expect(PersonalNames.resolve("My name is unknown person", corrections: saved,
                                      visual: [("Rowan Miles", 0.34)]) == nil)
        #expect(PersonalNames.resolve("My name is Rowan", corrections: saved) == "My name is Rowan")
    }
}

extension PersonalNamesTests {
    @Test func surnameEvidenceNeedsACompleteIntroduction() {
        let visual: [(name: String,score: Float)] = [("Robin Lake",0.69),("Rowan Hall",0.67)]
        #expect(PersonalNames.supported(visual, by: ["My name is Robin Hill", "Lake"]).isEmpty)
        let beams = ["My name is Ron", "My name is Robert lake!"]
        #expect(PersonalNames.supported(visual, by: beams).isEmpty)
        let both = PersonalNames.supported([visual[0],("Robin",0.72)], by: beams)
        #expect(both.count == 2)
        #expect(PersonalNames.supported([visual[0]], by: beams).map { $0.name } == ["Robin Lake"])
        #expect(PersonalNames.conflictingIntroduction("My name is Robin Lake", candidates: ["My name is Ron Miles"]))
        #expect(!PersonalNames.conflictingIntroduction("My name is Robin Lake", candidates: beams))
        #expect(PersonalNames.supported(visual, by: ["My name is not Robin Lake"]).isEmpty)
    }
}
