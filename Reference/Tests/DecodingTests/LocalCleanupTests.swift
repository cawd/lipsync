import Foundation
import Testing
@testable import LipSyncDecoding

struct LocalCleanupTests {
    @Test func choosesExistingWordsAndRetainsOriginal() async {
        let raw = DecodeResult(text: "Can you pack it", alternatives: ["Can you back it", "Can you buy it"], mock: false)
        let output = await LocalCleanup.choose(raw, context: String(repeating: "x", count: 300)) { prompt in
            #expect(prompt.hasPrefix("Preceding text: \"" + String(repeating: "x", count: 240) + "\"\n"))
            #expect(prompt.hasSuffix("Can you ____ it\nA: pack\nB: back\nBest:"))
            return "B?"
        }
        #expect(output.text == "Can you back it?")
        #expect(output.alternatives == [raw.text, "Can you buy it"])
        #expect(output.original == raw.text)
    }

    @Test func ranksNovelWordAndBoundaryAmbiguitiesWithoutRewritingTheSentence() async {
        for (first, other) in [
            ("Please empty the washing marine", "Please empty the washing machine"),
            ("I need to replace the broken class", "I need to replace the broken glass"),
            ("I saved a copy on my desk top", "I saved a copy on my desktop"),
            ("Can you grab the clean towel", "Can you grab the clean towels")
        ] {
            let input = DecodeResult(text: first, alternatives: [other], mock: false)
            let result = await LocalCleanup.choose(input, context: "") { prompt in
                #expect(prompt.contains("____"))
                return "B"
            }
            #expect(result.text == other)
            #expect(result.original == first && result.alternatives.first == first)
        }
    }

    @Test func preservesAgreementEvenWhenAnotherWordSplits() async {
        let raw = DecodeResult(text: "We should check the brake light",
                               alternatives: ["We should check the brake lights",
                                              "We should check the break light"], mock: false)
        let split = DecodeResult(text: "Please bring the notebook here",
                                 alternatives: ["Please bring the note book here",
                                                "Please bring the notebook hear"], mock: false)
        for input in [raw, split] {
            let result = await LocalCleanup.choose(input, context: "") { _ in
                Issue.record("Two readings already agree at the disputed span")
                return "B"
            }
            #expect(result.text == input.text)
        }
    }

    @Test func ignoresUnrelatedEditsWhenConsideringAnotherSpan() async {
        let first = "Please check the brake light"
        let input = DecodeResult(text: first, alternatives: ["Please check the brake lights",
                                                            "Please check the break light"], mock: false)
        let result = await LocalCleanup.choose(input, context: "") { prompt in
            #expect(!prompt.contains("C:"))
            return "C"
        }
        #expect(result.text == first)
    }

    @Test func rejectsChangesToNamesNumbersAndMeaning() async {
        let raw = DecodeResult(text: "Meet Sam at 10", alternatives: ["Meet Pam at 10", "Meet Sam at 11"], mock: false)
        for reply in ["B", "C", "A. Delete this", "Anything else", "A\nB", ""] {
            let output = await LocalCleanup.choose(raw, context: "") { _ in reply }
            #expect(output.text == raw.text)
            #expect(output.original == nil)
        }
        let negative = DecodeResult(text: "Do not pay five", alternatives: ["Do pay five", "Do not pay nine"], mock: false)
        let output = await LocalCleanup.choose(negative, context: "") { _ in "B" }
        #expect(output.text == negative.text)
    }

    @Test func neitherDirectionOfACriticalEditReachesGeneration() async {
        for (first, other) in [
            ("The train goes north today", "The train goes south today"),
            ("The train goes northwest today", "The train goes southwest today"),
            ("The price will increase tomorrow", "The price will decrease tomorrow"),
            ("The price increased again today", "The price decreased again today"),
            ("We havent made the payment", "We have made the payment"),
            ("We haven't made the payment", "We have made the payment"),
            ("We haven’t made the payment", "We have made the payment"),
            ("She hasnt left the office", "She has left the office"),
            ("The train leaves at five", "The train leaves at nine"),
            ("We should leave at noon", "We should leave at moon"),
            ("I can make it tonight", "I can make it night"),
            ("Please drive down the road", "Please drive town the road"),
            ("Please check the day again", "Please check the they again"),
            ("I can spare a dime", "I can spare a time"),
            ("We visited the park twice", "We visited the park price")
        ] {
            for (text, alternate) in [(first, other), (other, first)] {
                let input = DecodeResult(text: text, alternatives: [alternate], mock: false)
                let output = await LocalCleanup.choose(input, context: "") { _ in
                    Issue.record("Protected edit reached generation: \(text) → \(alternate)")
                    return "B"
                }
                #expect(output.text == text)
                #expect(output.original == nil)
                #expect(output.alternatives == input.alternatives)
            }
        }
    }

    @Test func removesOnlyTheUnsafeOptionBeforeAssigningLetters() async {
        let top = "I have the wrong key"
        let protected = "I havent the wrong key"
        let safe = "I gave the wrong key"
        for alternatives in [[protected, safe], [safe, protected]] {
            let input = DecodeResult(text: top, alternatives: alternatives, mock: false)
            let output = await LocalCleanup.choose(input, context: "") { prompt in
                #expect(prompt == "I ____ the wrong key\nA: have\nB: gave\nBest:")
                return "B"
            }
            #expect(output.text == safe)
            #expect(output.original == top)
            #expect(output.alternatives == [top, protected])
            let expired = await LocalCleanup.choose(input, context: "", timeout: .milliseconds(5)) { _ in
                try? await Task.sleep(for: .milliseconds(30))
                return "B"
            }
            #expect(expired.text == top)
            #expect(expired.original == nil)
        }
    }

    @Test func unchangedCriticalWordsStillAllowHomophones() async {
        for (top, alternate) in [
            ("We havent seen there house today", "We havent seen their house today"),
            ("Please check you're five tickets", "Please check your five tickets"),
            ("We will meat at noon", "We will meet at noon")
        ] {
            let input = DecodeResult(text: top, alternatives: [alternate], mock: false)
            let output = await LocalCleanup.choose(input, context: "") { _ in "B" }
            #expect(output.text == alternate)
            #expect(output.original == top)
        }
    }

    @Test func removesStuttersAndOffersOnlyConservativeShortenings() async {
        let raw = DecodeResult(text: "I I need to I need to get the the train", alternatives: [], mock: false)
        let output = await LocalCleanup.choose(raw, context: "") { _ in
            Issue.record("A deterministic correction should not invoke generation")
            return "B."
        }
        #expect(output.text == "I need to get the train")
        #expect(output.alternatives == [raw.text])
        #expect(output.original == raw.text)
        let trailing = DecodeResult(text: "See you tomorrow at the", alternatives: ["See you tomorrow"], mock: false)
        let shortened = await LocalCleanup.choose(trailing, context: "") { _ in "B" }
        #expect(shortened.text == "See you tomorrow")
        let keep = DecodeResult(text: "Sam Sam had had two two very very good days", alternatives: [], mock: false)
        let unchanged = await LocalCleanup.choose(keep, context: "") { _ in "A" }
        #expect(unchanged.text == keep.text)
    }

    @Test func neverRunsForMockOrPersonalizedText() async {
        for value in [
            DecodeResult(text: "Test", alternatives: [], mock: true),
            DecodeResult(text: "Personalized", alternatives: ["Draft"], mock: false, original: "Draft")
        ] {
            let output = await LocalCleanup.choose(value, context: "") { _ in
                Issue.record("Cleanup must bypass this result")
                return "A."
            }
            #expect(output.text == value.text)
            #expect(output.original == value.original)
        }
    }

    @Test func fallsBackOnErrorOrDeadline() async {
        let raw = DecodeResult(text: "Can you pack it", alternatives: ["Can you back it"], mock: false)
        let failed = await LocalCleanup.choose(raw, context: "") { _ in throw CancellationError() }
        #expect(failed.text == raw.text)
        let start = ContinuousClock.now
        let timedOut = await LocalCleanup.choose(raw, context: "", timeout: .milliseconds(20)) { _ in
            // Detached work simulates an API that ignores its parent's cancellation.
            await Task.detached {
                try? await Task.sleep(for: .seconds(2))
                return "A."
            }.value
        }
        #expect(start.duration(to: .now) < .seconds(1))
        #expect(timedOut.text == raw.text)
        #expect(timedOut.original == nil)
    }

    @Test func predictableOrProtectedBeamsNeverInvokeTheModel() async {
        for (text, alternatives) in [
            ("See you later", []),
            ("Hold the door", ["Hold the the door", "Hold the door"]),
            ("He started his freshman year", ["He started his fresh way year"]),
            ("Please set the timer now", ["Please set the tie her now"]),
            ("My name is park", ["My name is bark"]),
            ("Hi my name is sky bay", ["Hi my name is sky pay"]),
            ("Can you call Pat", ["Can you call Bat"]),
            ("Please text park tomorrow", ["Please text bark tomorrow"]),
            ("Meet may tomorrow", ["Meet pay tomorrow"]),
            ("Who is it for", ["Who is it"]),
            ("We will not meet at seven", ["We will meet at seven", "We will not meet at eleven"]),
            ("Do not pay $24", ["Do not pay $42", "Do pay $24"]),
            ("Please meet June on Sunday", ["Please meet Jane on Sunday"]),
            ("We should ask lily tonight", ["We should ask lilly tonight"]),
            ("I will visit Mark tomorrow", ["I will visit Marc tomorrow"]),
            ("Please send it to maria", ["Please send it to marie"]),
            ("This is the fifth floor", ["This is the sixth floor"]),
            ("I dont need a ride", ["I want a ride"]),
            ("Move the meeting to fifteen minutes", ["Move the meeting to fifty minutes"]),
            ("We must never leave early", ["We must ever leave early"]),
            ("He cannot wait until Monday", ["He can wait until Monday"]),
            ("I will pay for the next train", ["I will pay for the last train"]),
            ("Go left near the bridge", ["Go right near the bridge"]),
            ("The train is late again", ["The plane is safe again"])
        ] {
            let input = DecodeResult(text: text, alternatives: alternatives, mock: false)
            let output = await LocalCleanup.choose(input, context: "") { _ in
                Issue.record("Unexpected model call")
                return "B."
            }
            #expect(output.text == text)
            #expect(output.original == nil)
        }
    }

    @Test func malformedOrTimedOutChoicesKeepTheDeterministicCleanup() async {
        let input = DecodeResult(text: "Can you you pack it", alternatives: ["Can you back it"], mock: false)
        for reply in ["C", "A. Delete this", "A\nB", ""] {
            let output = await LocalCleanup.choose(input, context: "") { _ in reply }
            #expect(output.text == "Can you pack it")
            #expect(output.original == input.text)
            #expect(output.alternatives == [input.text, "Can you back it"])
        }
        let expired = await LocalCleanup.choose(input, context: "", timeout: .zero) { _ in
            Issue.record("No remaining time for generation")
            return "B"
        }
        #expect(expired.text == "Can you pack it")
    }

    @Test func cancellingParentStopsGenerationAndDiscardsLateReplies() async throws {
        let input = DecodeResult(text: "Can you pack it", alternatives: ["Can you back it"], mock: false)
        let (started, ready) = AsyncStream<Void>.makeStream()
        let (cancelled, stopped) = AsyncStream<Void>.makeStream()
        let task = Task {
            defer { ready.finish() }
            return await LocalCleanup.choose(input, context: "", timeout: .seconds(3)) { _ in
                ready.yield()
                do { try await Task.sleep(for: .seconds(2)) }
                catch { stopped.yield() }
                stopped.finish()
                return "B"
            }
        }
        var start = started.makeAsyncIterator()
        try #require(await start.next() != nil)
        let time = ContinuousClock.now
        task.cancel()
        let output = await task.value
        var end = cancelled.makeAsyncIterator()
        let observed = await end.next() != nil
        #expect(observed)
        #expect(time.duration(to: .now) < .seconds(1))
        #expect(output.text == input.text)
    }
}

extension LocalCleanupTests {
    @Test func presentationKeepsTheCorrectableReadingAndPreservesPersonalSpelling() {
        let input = DecodeResult(text: "When i arrive i'll call, i’m here!",
            alternatives: ["When i arrive i've got time"], mock: false, original: "When i arrive")
        let text = LocalCleanup.present(input, personalized: false)
        #expect(text.text == "When I arrive I'll call, I’m here!")
        #expect(text.original == input.original)
        #expect(text.alternatives == ["When I arrive I've got time"])
        #expect(LocalCleanup.present(input, personalized: true).text == input.text)
        #expect(LocalCleanup.capitalizingPronouns("iOS i.com a@i.org i/1 iii  i'd.") == "iOS i.com a@i.org i/1 iii  I'd.")
        let draft = DecodeResult(text: "And i agree", alternatives: [], mock: false)
        #expect(LocalCleanup.present(draft, personalized: false).original == nil)
    }

    @Test func onlyAddsSpacesForContinuations() {
        #expect(LocalCleanup.separator(after: "See you", before: "Tomorrow") == " ")
        #expect(LocalCleanup.separator(after: "", before: "Today") == "")
        #expect(LocalCleanup.separator(after: "Already ", before: "spaced") == "")
        #expect(LocalCleanup.separator(after: "Well", before: ",") == "")
        #expect(LocalCleanup.separator(after: "(", before: "Yes") == "")
    }
}
