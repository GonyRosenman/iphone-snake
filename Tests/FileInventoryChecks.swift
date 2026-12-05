// Mutations: follow symlink/outside grant, allow stale snapshot/changed file,
// recursive folder deletion, or silently claim a capped scan is complete.
import Foundation
@main
struct FileInventoryChecks {
    static func main() throws {
        let fm = FileManager.default
        let fixture = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: fixture) }
        let root = fixture.appendingPathComponent("selected"), outside = fixture.appendingPathComponent("outside")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        let torrent = root.appendingPathComponent("new.torrent"), secret = outside.appendingPathComponent("outside.torrent")
        try Data("fixture".utf8).write(to: torrent); try Data("outside fixture".utf8).write(to: secret)
        try fm.createSymbolicLink(at: root.appendingPathComponent("escape"), withDestinationURL: outside)
        let grant = FolderGrant(id: UUID().uuidString, url: root)
        let scan = FileInventory(grants: [grant])
        print("Filesystem probe: \(scan.report.entries.map(\.relativePath)); partial=\(scan.report.partial); unreadable=\(scan.report.unreadableCount)")
        precondition(scan.report.entries.map(\.relativePath) == ["new.torrent"], "Must stay inside selected folder; got \(scan.report.entries.map(\.relativePath)), partial=\(scan.report.partial), unreadable=\(scan.report.unreadableCount)")
        let entry = scan.report.entries[0]
        do { try scan.deleteConfirmedFile(entryID: entry.id, snapshotID: UUID().uuidString); fatalError("Stale snapshot accepted") }
        catch is FileInventoryError {}
        precondition(fm.fileExists(atPath: torrent.path))
        try Data("changed fixture".utf8).write(to: torrent)
        do { try scan.deleteConfirmedFile(entryID: entry.id, snapshotID: scan.report.snapshotID); fatalError("Changed file deleted") }
        catch is FileInventoryError {}
        precondition(fm.fileExists(atPath: torrent.path))
        let current = FileInventory(grants: [grant]); let currentEntry = current.report.entries.first { $0.kind == "file" }!
        try current.deleteConfirmedFile(entryID: currentEntry.id, snapshotID: current.report.snapshotID)
        precondition(!fm.fileExists(atPath: torrent.path) && fm.fileExists(atPath: secret.path))
        let expiryFile = root.appendingPathComponent("expired.torrent");try Data("fixture".utf8).write(to:expiryFile)
        let expiryScan = FileInventory(grants:[grant]);let expiryEntry = expiryScan.report.entries.first { $0.relativePath == "expired.torrent" }!
        do { try expiryScan.deleteConfirmedFile(entryID:expiryEntry.id,snapshotID:expiryScan.report.snapshotID,expiresAt:0);fatalError("Expired approval deleted a file") }
        catch is FileInventoryError {}
        precondition(fm.fileExists(atPath:expiryFile.path))
        let nested = root.appendingPathComponent("nested");try fm.createDirectory(at:nested,withIntermediateDirectories:true)
        try Data("fixture".utf8).write(to:nested.appendingPathComponent("outside.torrent"))
        let nestedScan = FileInventory(grants:[grant])
        guard let nestedEntry = nestedScan.report.entries.first(where: { $0.relativePath == "nested/outside.torrent" }) else {
            fatalError("Nested fixture missing; got \(nestedScan.report.entries.map(\.relativePath)), partial=\(nestedScan.report.partial), unreadable=\(nestedScan.report.unreadableCount)")
        }
        try fm.moveItem(at:nested,to:fixture.appendingPathComponent("retained-nested"))
        try fm.createSymbolicLink(at:nested,withDestinationURL:outside)
        do { try nestedScan.deleteConfirmedFile(entryID:nestedEntry.id,snapshotID:nestedScan.report.snapshotID);fatalError("Changed parent escaped grant") }
        catch is FileInventoryError {}
        precondition(fm.fileExists(atPath:secret.path))
        let replaced = root.appendingPathComponent("replaced.bin")
        try Data("same-size".utf8).write(to:replaced)
        let replacementScan = FileInventory(grants:[grant]);let replacementEntry = replacementScan.report.entries.first { $0.relativePath == "replaced.bin" }!
        let attributes = try fm.attributesOfItem(atPath:replaced.path)
        let replacement = root.appendingPathComponent("replacement-temp")
        try Data("different".utf8).write(to:replacement)
        try fm.setAttributes([.modificationDate:attributes[.modificationDate]!, .creationDate:attributes[.creationDate]!],ofItemAtPath:replacement.path)
        try fm.removeItem(at:replaced);try fm.moveItem(at:replacement,to:replaced)
        do { try replacementScan.deleteConfirmedFile(entryID:replacementEntry.id,snapshotID:replacementScan.report.snapshotID);fatalError("Same-size replacement deleted") }
        catch is FileInventoryError {}
        precondition(fm.fileExists(atPath:replaced.path))
        let folder = root.appendingPathComponent("folder"); try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let folderScan = FileInventory(grants: [grant]);let directory = folderScan.report.entries.first { $0.kind == "folder" }!
        do { try folderScan.deleteConfirmedFile(entryID: directory.id, snapshotID: folderScan.report.snapshotID);fatalError("Recursive directory deletion accepted") }
        catch is FileInventoryError {}
        precondition(fm.fileExists(atPath: folder.path))
        try Data().write(to: root.appendingPathComponent("a"));try Data().write(to: root.appendingPathComponent("b"))
        let bounded = FileInventory(grants: [grant], maximumEntries: 1)
        precondition(bounded.report.entries.count == 1 && bounded.report.partial)
        let oldRootScan = FileInventory(grants:[grant]);let oldRootEntry = oldRootScan.report.entries.first { $0.relativePath == "expired.torrent" }!
        try fm.moveItem(at:root,to:fixture.appendingPathComponent("retained-selected"))
        try fm.createDirectory(at:root,withIntermediateDirectories:true)
        try Data("new root fixture".utf8).write(to:root.appendingPathComponent("expired.torrent"))
        do { try oldRootScan.deleteConfirmedFile(entryID:oldRootEntry.id,snapshotID:oldRootScan.report.snapshotID);fatalError("Replaced root deleted a new file") }
        catch is FileInventoryError {}
        precondition(fm.fileExists(atPath:root.appendingPathComponent("expired.torrent").path))
        print("PASS: selected-folder metadata respects symlinks/bounds; stale/changed/folder deletion refused; exact fixture deletion verified")
    }
}
