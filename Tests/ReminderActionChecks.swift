import Foundation

// Mutations: save a stale/invalid proposal, overwrite a spent identity or allow
// a restarted UI/Intent to issue another EventKit write for the same identity.
@main struct ReminderActionChecks {
    static func main() throws {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let p = ReminderProposal(id: UUID().uuidString.lowercased(), title: "בדיקה", dueAt: nil, expiresAt: now.timeIntervalSince1970 + 600)
        try p.validate(now: now)
        do { try p.validate(now: now.addingTimeInterval(601)); fatalError("Accepted expired confirmation") } catch {}
        let bad = ReminderProposal(id: "../outside", title: "x", dueAt: nil, expiresAt: p.expiresAt)
        do { try bad.validate(now: now); fatalError("Accepted path identity") } catch {}
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        // Test-generated files only; no user content.
        defer { try? FileManager.default.removeItem(at: dir) }
        let journal = ReminderJournal(directory: dir)
        let path = try journal.begin(p)
        let original = try Data(contentsOf: path)
        let written = try JSONDecoder().decode(ReminderProposal.self, from: original)
        precondition(written == p)
        do { _ = try ReminderJournal(directory: dir).begin(p); fatalError("Replayed a spent identity") } catch {}
        let retained = try Data(contentsOf: path)
        precondition(retained == original, "Replay changed the original receipt bytes")
        let next = ReminderProposal(id: UUID().uuidString.lowercased(), title: "B", dueAt: nil, expiresAt: p.expiresAt)
        _ = try journal.begin(next)
        let concurrent = ReminderProposal(id: UUID().uuidString.lowercased(), title: "C", dueAt: nil, expiresAt: p.expiresAt)
        let lock = NSLock()
        var successes = 0
        DispatchQueue.concurrentPerform(iterations: 2) { _ in
            if (try? journal.begin(concurrent)) != nil {
                lock.lock(); successes += 1; lock.unlock()
            }
        }
        precondition(successes == 1, "Two actual filesystem contenders both spent one identity")
        print("Reminder validation + exclusive persisted spend PASS (not EventKit/Siri qualification)")
    }
}
