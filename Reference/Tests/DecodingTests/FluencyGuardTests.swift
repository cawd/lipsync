import Foundation
import Testing
@testable import LipSyncDecoding

struct FluencyGuardTests {
    @Test func normalizesContractionsCaseAndNumbersInEitherSpan() {
        let alternate = ["have"][...]
        for token in ["Haven't", "HAVEN’T", "havent", "MUSTN'T", "NORTH", "Fifteenth", "€42", "Dollars"] {
            let changed = [token][...]
            #expect(!CleanupMeaning.allowsEdit(from: changed, to: alternate))
            #expect(!CleanupMeaning.allowsEdit(from: alternate, to: changed))
        }
    }

    @Test func allowsSmallAlternativeReadingsWithContextOnMac() {
        let pairs = [
            ("Would you put the dishes in the zinc", "Would you put the dishes in the sink"),
            ("What is the content of the sentence", "What is the context of the sentence"),
            ("We should check the brake light", "We should check the brake lights"),
            ("Bring the glass in and put the glass here", "Bring the class in and put the class here")
        ]
        FluencyGuard.warmUp()
        for (primary, alternative) in pairs {
            #if os(macOS)
            let installed = ["web2", "propernames"].allSatisfy {
                FileManager.default.isReadableFile(atPath: "/usr/share/dict/" + $0)
            }
            #else
            let installed = false
            #endif
            #expect(FluencyGuard.accepts(primary, alternative) == installed)
        }
    }

    @Test func protectsTimeNumbersDirectionAndPolarity() {
        for (a, b) in [
            ("tomorrow", "yesterday"), ("monday", "sunday"), ("february", "january"),
            ("sixteenth", "seventeenth"), ("sixty", "six"), ("first", "last"),
            ("more", "less"), ("hour", "minute"), ("$12", "$15"), ("9:30", "9:00"),
            ("yes", "no"), ("do", "don't"), ("should", "shouldnt"), ("enable", "disable"),
            ("turn on", "turn off"), ("left", "right"), ("up", "down"), ("positive", "negative"),
            ("north", "south"), ("increase", "decrease"), ("increased", "decreased"),
            ("increases", "decreases"), ("increasing", "decreasing"), ("down", "town"),
            ("havent", "have"), ("haven't", "have"), ("haven’t", "have")
        ] {
            let primary = "Please make sure the value is \(a) before the update"
            let alternative = "Please make sure the value is \(b) before the update"
            #expect(!FluencyGuard.accepts(primary, alternative))
            #expect(!FluencyGuard.accepts(alternative, primary))
        }
    }

    @Test func protectsIdentityAndAddressingEvenWhenLowercased() {
        for (a, b) in [
            ("My name is rose and welcome", "My name is road and welcome"),
            ("They call me river at school", "They call me driver at school"),
            ("We can meet rose near there", "We can meet road near there"),
            ("Please ask doctor hill about it", "Please ask doctor fill about it"),
            ("I can speak with dr. hill tonight", "I can speak with dr. fill tonight"),
            ("I spoke to my friend rose", "I spoke to my friend road"),
            ("Hi this is river speaking now", "Hi this is driver speaking now"),
            ("He said i am river today", "He said i am driver today"),
            ("We can speak to parker today", "We can speak to marker today"),
            ("Did you hear from mark yesterday", "Did you hear from park yesterday"),
            ("I discussed it with Lily today", "I discussed it with Millie today"),
            ("It was intended for smith today", "It was intended for swift today")
        ] {
            #expect(!FluencyGuard.accepts(a, b))
        }
    }

    @Test func rejectsInsertionsUnrelatedEditsAndInvalidInputs() {
        for (a, b) in [
            ("This was the same sentence", "This was the same sentence"),
            ("This was the glass", "This was the class"),
            ("Save the file on the drive", "Leave the file on the drive"),
            ("We talked about the glass at dinner", "We talked about glass at dinner"),
            ("We can try the glass on the table", "We can try the class on the desk"),
            ("Please put the glass on the table", "Please put the green class under the table"),
            ("Please put the glass\non the table", "Please put the class\non the table"),
            ("Please save the file for @work", "Please save the fire for @work"),
            ("Please put the glass on the table", "Please put the xyqzg on the table")
        ] {
            #expect(!FluencyGuard.accepts(a, b))
        }
        let prefix = String(repeating: "a ", count: 130)
        #expect(!FluencyGuard.accepts(prefix + "glass", prefix + "class"))
    }
}
