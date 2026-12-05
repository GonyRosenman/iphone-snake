import Foundation

// System audio activation can arrive before/after the start action, or again
// after an interruption. Only the first accepted activation admits signaling.
struct CallLifecycle {
    private(set) var id: UUID?
    private(set) var accepted = false
    private(set) var audioActive = false
    private var signalingStarted = false

    mutating func begin(_ id: UUID) -> Bool {
        guard self.id == nil else { return false }
        self.id = id; accepted = false; audioActive = false; signalingStarted = false
        return true
    }
    mutating func accept(_ id: UUID) -> Bool {
        guard self.id == id else { return false }
        accepted = true; return true
    }
    mutating func activate() { if id != nil { audioActive = true } }
    mutating func deactivate() { audioActive = false }
    mutating func takeSignalingStart() -> Bool {
        guard id != nil, accepted, audioActive, !signalingStarted else { return false }
        signalingStarted = true; return true
    }
    func owns(_ id: UUID) -> Bool { self.id == id }
    mutating func end() { id = nil; accepted = false; audioActive = false; signalingStarted = false }
}
