import Foundation

/// Generation-based admission for software packet reads, EOF, errors, and terminal loop parking.
enum SoftwareReadAdmission {
    static func admits(readGeneration: UInt64, requestedGeneration: UInt64,
                       settledGeneration: UInt64, stopRequested: Bool) -> Bool {
        !stopRequested && readGeneration == requestedGeneration && requestedGeneration == settledGeneration
    }

    static func admitsSessionFailure(stopRequested: Bool) -> Bool { !stopRequested }
}

struct SoftwareTerminalGeneration {
    private var terminal: UInt64?

    mutating func record(_ generation: UInt64) -> Bool {
        guard terminal != generation else { return false }
        terminal = generation
        return true
    }

    func shouldPark(generation: UInt64) -> Bool { terminal == generation }
}
