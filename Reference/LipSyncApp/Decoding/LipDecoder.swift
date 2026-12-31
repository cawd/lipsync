import Foundation

struct MouthClip: Sendable {
    static let frameSize = 88 * 88
    let frames: [Data]
    let audio: Data?

    init(frames: [Data], audio: Data? = nil) {
        self.frames = frames
        self.audio = audio
    }

    func validate() throws {
        guard (5...375).contains(frames.count),
              frames.allSatisfy({ $0.count == Self.frameSize }) else {
            throw DecodeError.invalidFrames
        }
        if let audio, audio.isEmpty || !audio.count.isMultiple(of: 2) || audio.count > 16_000 * 2 * 15 {
            throw DecodeError.invalidAudio
        }
    }
}

struct DecodeResult: Codable, Sendable {
    let text: String
    let alternatives: [String]
    let mock: Bool
    let original: String?

    init(text: String, alternatives: [String], mock: Bool, original: String? = nil) {
        self.text = text
        self.alternatives = alternatives
        self.mock = mock
        self.original = original
    }
}

/// Both standalone cleanup tools build with this file. Check only changed
/// words, before either scorer sees an option. Keep this independent of the
/// Mac spell dictionaries so the first pass never needs to load them.
enum CleanupMeaning {
    private static let protected = Set("""
        no nor never neither not without nothing nobody cannot none cancel false true yes
        do dont cant wont should must might could would can will always only except unless
        didnt couldnt wouldnt shouldnt hasnt havent hadnt isnt arent wasnt werent doesnt aint
        mustnt neednt mightnt shant oughtnt
        agree disagree allow deny accept reject enable disable positive negative refuse on off
        before after above below near under left right up down east west north south
        northeast northwest southeast southwest
        start stop increase decrease increased decreased increasing decreasing more less
        zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen
        sixteen seventeen eighteen nineteen twenty thirty forty fifty sixty seventy eighty ninety
        hundred thousand million billion trillion dozen first second third fourth fifth sixth seventh
        eighth ninth tenth eleventh twelfth half quarter double single triple once twice
        day week month year hour minute
        monday tuesday wednesday thursday friday saturday sunday today tomorrow yesterday
        january february march april may june july august september october november december
        mon tue tues wed thu thur thurs fri sat sun jan feb mar apr jun jul aug sep sept oct nov dec
        tonight midnight noon morning evening afternoon weekend next last daily weekly monthly annually
        am pm dollar cent dime pound euro
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    static func allowsEdit<Word: StringProtocol>(from source: ArraySlice<Word>, to target: ArraySlice<Word>) -> Bool {
        !source.contains { protects($0) } && !target.contains { protects($0) }
    }

    private static func protects(_ token: some StringProtocol) -> Bool {
        // The same contraction may be decoded with either apostrophe or none.
        let word = token.lowercased().filter { $0 != "'" && $0 != "’" }
        return protected.contains(word) || word.hasSuffix("teenth") || word.hasSuffix("tieth")
            || (word.hasSuffix("s") && protected.contains(String(word.dropLast())))
            || word.contains(where: \.isNumber)
    }
}

protocol LipDecoder: Sendable {
    func decode(_ clip: MouthClip, context: String) async throws -> DecodeResult
}

enum DecodeError: LocalizedError {
    case modelUnavailable, invalidFrames, invalidAudio, invalidServer, invalidResponse, unauthorized
    case server(String)
    case keychain(OSStatus)

    var errorDescription: String? {
        switch self {
        case .modelUnavailable: return "Rebuild LipSync with the local model files."
        case .invalidFrames: return "Keep your mouth in view and hold a little longer."
        case .invalidAudio: return "Couldn’t read the audio. Try again with whisper off."
        case .invalidServer: return "Set the Mac address in LipSync’s server settings."
        case .invalidResponse: return "The Mac returned an unreadable result. Try again."
        case .unauthorized: return "Check your server token in LipSync."
        case .server(let message): return message
        case .keychain(let code): return "Couldn’t access the server token (\(code))."
        }
    }
}
