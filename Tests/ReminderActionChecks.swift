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
        let written = try JSONDecoder().decode(ReminderProposal.self, from: Data(contentsOf: path))
        precondition(written == p)
        do { _ = try ReminderJournal(directory: dir).begin(p); fatalError("Replayed a spent identity") } catch {}
        let retained = try Data(contentsOf: path), expected = try JSONEncoder().encode(p)
        precondition(retained == expected)
        let next = ReminderProposal(id: UUID().uuidString.lowercased(), title: "B", dueAt: nil, expiresAt: p.expiresAt)
        _ = try journal.begin(next)
        print("Reminder validation + exclusive persisted spend PASS (not EventKit/Siri qualification)")
    }
}
