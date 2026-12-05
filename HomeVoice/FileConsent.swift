import Foundation

// A displayed prompt and its timer can act only on their immutable ticket.
// Expiry/replacement never transfers an old button's authority to a new file.
struct FileConsent {
    enum Decision { case foreign, confirmed, cancelled, expired }
    private var pending: (id:String, epoch:UUID, deadline:TimeInterval)?
    mutating func issue(id: String, epoch: UUID, deadline: TimeInterval) -> Bool {
        guard pending == nil else { return false }
        pending = (id,epoch,deadline); return true
    }
    mutating func take(id: String, epoch: UUID, now: TimeInterval, confirmed: Bool) -> Decision {
        guard let ticket = pending, ticket.id == id, ticket.epoch == epoch else { return .foreign }
        pending = nil
        if now >= ticket.deadline { return .expired }
        return confirmed ? .confirmed : .cancelled
    }
    mutating func reset() { pending = nil }
}
