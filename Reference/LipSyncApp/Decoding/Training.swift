import Foundation

struct CalibrationStatus: Decodable, Sendable {
    let prompts: [String]
    let saved: Set<Int>
    let running: Bool
    let message: String
    let result: TrainingResult?

    // The Safari client can fill or retake any slot, so a count is not an index.
    var nextIndex: Int? { prompts.indices.first { !saved.contains($0) } }
}

struct TrainingResult: Decodable, Sendable {
    let words: Int
    let stock: Int
    let candidate: Int
    let active: Int
    let selected: Selection

    enum Selection: String, Decodable, Sendable { case stock, previous, new }

    var title: String {
        switch selected {
        case .new: return "New personal model active"
        case .previous: return "Previous personal model retained"
        case .stock: return "Stock model retained"
        }
    }
}

extension ServerDecoder {
    func calibrationStatus(matching prompts: [String]) async throws -> CalibrationStatus {
        let status: CalibrationStatus = try await trainingRequest("v1/calibration")
        guard status.prompts == prompts, status.saved.allSatisfy(prompts.indices.contains) else {
            throw DecodeError.server("The Mac and iPhone have different calibration prompts. Update both before recording.")
        }
        return status
    }

    func trainOnMac() async throws {
        struct Start: Decodable { let running: Bool }
        let response: Start = try await trainingRequest("v1/train", post: true)
        guard response.running else { throw DecodeError.invalidResponse }
    }
}
