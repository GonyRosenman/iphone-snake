import Foundation

struct ReminderProposal: Codable, Equatable, Identifiable {
    let id: String
    let title: String
    let dueAt: Double?
    let expiresAt: Double
    func validate(now: Date = Date()) throws {
        guard let uuid = UUID(uuidString: id), uuid.uuidString.lowercased() == id,
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              title.count <= 160, !title.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              expiresAt.isFinite, expiresAt > now.timeIntervalSince1970,
              expiresAt <= now.timeIntervalSince1970 + 601,
              dueAt == nil || (dueAt!.isFinite && dueAt! > now.timeIntervalSince1970 && dueAt! <= now.timeIntervalSince1970 + 367 * 86400)
        else { throw ReminderActionError.message("הבקשה פגה או אינה תקינה. בקש מהסוכן לבדוק את מצבה.") }
    }
    var summary: String {
        if let dueAt = dueAt {
            return title + " · " + Date(timeIntervalSince1970: dueAt).formatted(date: .abbreviated, time: .shortened)
        }
        return title + " · ללא מועד"
    }
}

enum ReminderActionError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

/// Local spent identities survive broker restart and lost HTTP receipts.
/// Persist BEFORE EventKit. An interrupted write/save is uncertain, never automatically retried.
struct ReminderJournal {
    let directory: URL
    func begin(_ proposal: ReminderProposal) throws -> URL {
        guard UUID(uuidString: proposal.id)?.uuidString.lowercased() == proposal.id else {
            throw ReminderActionError.message("זהות בקשה לא תקינה.")
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent(proposal.id + ".json")
        // withoutOverwriting is exclusive; concurrent Intent/UI attempts cannot both save.
        try JSONEncoder().encode(proposal).write(to: path, options: [.withoutOverwriting])
        let handle = try FileHandle(forWritingTo: path)
        defer { try? handle.close() }
        try handle.synchronize()
        return path
    }
}
