import Foundation
import Darwin

struct FolderGrant {
    let id: String
    let url: URL
    let name: String?
    init(id: String, url: URL, name: String? = nil) { self.id = id; self.url = url; self.name = name }
}
struct FileRoot: Codable { let id: String; let name: String }
struct FileEntry: Codable, Identifiable {
    let id: String
    let rootID: String
    let relativePath: String
    let kind: String
    let byteCount: Int64
    let modifiedAt: Double
    let createdAt: Double
}
struct FileReport: Codable {
    let snapshotID: String
    let roots: [FileRoot]
    let entries: [FileEntry]
    let partial: Bool
    let unreadableCount: Int
}
private struct FileIdentity: Equatable {
    let resourceID: NSObject?
    let size: Int
    let modified: Date?
    let created: Date?
    init(_ values: URLResourceValues) {
        resourceID = values.fileResourceIdentifier as? NSObject
        size = values.fileSize ?? 0; modified = values.contentModificationDate; created = values.creationDate
    }
}
private struct FileRecord {
    let root: URL
    let rootIdentity: FileIdentity
    let url: URL
    let identity: FileIdentity
}

enum FileInventoryError: LocalizedError {
    case changed, inaccessible, directory
    var errorDescription: String? {
        switch self {
        case .changed: return "הקובץ או ההרשאה השתנו. רענן את הרשימה לפני מחיקה."
        case .inaccessible: return "לא ניתן לאמת גישה לקובץ הזה. לא בוצעה מחיקה."
        case .directory: return "מחיקת תיקיות שלמות אינה זמינה כאן."
        }
    }
}

// This core only reads metadata within explicit grants. It never opens content.
// Opaque entry IDs are scoped to one scan, not caller-supplied filesystem paths.
final class FileInventory {
    let report: FileReport
    private let records: [String: FileRecord]
    private static let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
        .fileSizeKey, .contentModificationDateKey, .creationDateKey, .fileResourceIdentifierKey]

    init(grants: [FolderGrant], maximumEntries: Int = 1000, maximumVisited: Int = 10000, maximumSeconds: TimeInterval = 12) {
        var roots = [FileRoot](), entries = [FileEntry](), records = [String: FileRecord]()
        var partial = grants.count > 16, unreadable = 0, visited = 0
        let deadline = ProcessInfo.processInfo.systemUptime+maximumSeconds
        for grant in grants.prefix(16) {
            roots.append(FileRoot(id: grant.id, name: grant.name ?? grant.url.lastPathComponent))
            do {
                let rootValues = try grant.url.resourceValues(forKeys: Self.keys)
                guard rootValues.isDirectory == true, rootValues.isSymbolicLink != true else { throw FileInventoryError.inaccessible }
                let root = grant.url.resolvingSymlinksInPath().standardizedFileURL
                let rootIdentity = FileIdentity(rootValues)
                guard let enumerator = FileManager.default.enumerator(at: root,
                    includingPropertiesForKeys: Array(Self.keys), options: [.skipsHiddenFiles, .skipsPackageDescendants],
                    errorHandler: { _, _ in unreadable += 1; partial = true; return true })
                else { throw FileInventoryError.inaccessible }
                for case let url as URL in enumerator {
                    visited += 1
                    if visited > maximumVisited || ProcessInfo.processInfo.systemUptime >= deadline { partial = true; break }
                    do {
                        let values = try url.resourceValues(forKeys: Self.keys)
                        if values.isSymbolicLink == true {
                            if values.isDirectory == true { enumerator.skipDescendants() }
                            continue
                        }
                        let child = url.resolvingSymlinksInPath().standardizedFileURL
                        guard Self.within(child, root: root), child.pathComponents.count > root.pathComponents.count else {
                            if values.isDirectory == true { enumerator.skipDescendants() }; partial = true; continue
                        }
                        let path = child.pathComponents.dropFirst(root.pathComponents.count).joined(separator: "/")
                        guard !path.isEmpty, path.utf8.count <= 1024, !path.unicodeScalars.contains(where: { $0.value < 32 }) else {
                            if values.isDirectory == true { enumerator.skipDescendants() }; partial = true; continue
                        }
                        guard values.isDirectory == true || values.isRegularFile == true else { continue }
                        let id = UUID().uuidString
                        let entry = FileEntry(id: id, rootID: grant.id, relativePath: path,
                            kind: values.isDirectory == true ? "folder" : "file", byteCount: Int64(max(0, values.fileSize ?? 0)),
                            modifiedAt: max(0, values.contentModificationDate?.timeIntervalSince1970 ?? 0),
                            createdAt: max(0,values.creationDate?.timeIntervalSince1970 ?? 0))
                        entries.append(entry)
                        records[id] = FileRecord(root: root, rootIdentity: rootIdentity, url: child,
                            identity: FileIdentity(values))
                    } catch { unreadable += 1; partial = true; if url.hasDirectoryPath { enumerator.skipDescendants() } }
                }
            } catch { unreadable += 1; partial = true }
            if visited > maximumVisited || ProcessInfo.processInfo.systemUptime >= deadline { partial = true; break }
        }
        entries.sort { max($0.createdAt,$0.modifiedAt) > max($1.createdAt,$1.modifiedAt) }
        if entries.count > maximumEntries { entries = Array(entries.prefix(maximumEntries)); partial = true }
        let retained = Set(entries.map(\.id))
        self.records = records.filter { retained.contains($0.key) }
        report = FileReport(snapshotID: UUID().uuidString, roots: roots, entries: entries, partial: partial,
                            unreadableCount: unreadable)
    }

    private static func within(_ url: URL, root: URL) -> Bool {
        let components = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let rootComponents = root.pathComponents
        return components.count > rootComponents.count && Array(components.prefix(rootComponents.count)) == rootComponents
    }

    func entry(_ id: String) -> FileEntry? { report.entries.first { $0.id == id } }

    // Caller must obtain named-file confirmation locally. There is no direct
    // remote-delete command. Recheck identity under file coordination as well.
    func deleteConfirmedFile(entryID: String, snapshotID: String, expiresAt: TimeInterval = .greatestFiniteMagnitude) throws {
        guard report.snapshotID == snapshotID, let record = records[entryID], let entry = entry(entryID)
        else { throw FileInventoryError.changed }
        guard entry.kind == "file" else { throw FileInventoryError.directory }
        func validate(_ url: URL) throws {
            guard ProcessInfo.processInfo.systemUptime < expiresAt else { throw FileInventoryError.changed }
            var freshRoot = record.root, freshFile = url
            freshRoot.removeAllCachedResourceValues(); freshFile.removeAllCachedResourceValues()
            let rootValues = try freshRoot.resourceValues(forKeys: Self.keys)
            let values = try freshFile.resourceValues(forKeys: Self.keys)
            guard record.rootIdentity.resourceID != nil, record.identity.resourceID != nil,
                  rootValues.isSymbolicLink != true, values.isSymbolicLink != true,
                  values.isRegularFile == true, Self.within(url, root: record.root),
                  FileIdentity(rootValues).resourceID == record.rootIdentity.resourceID,
                  FileIdentity(values) == record.identity else { throw FileInventoryError.changed }
        }
        try validate(record.url)
        var coordinationError: NSError?, deletionError: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: record.url, options: .forDeleting, error: &coordinationError) { url in
            do {
                try validate(url)
                // Kernel unlink is nonrecursive even if a path is replaced by a
                // directory after validation; never fall back to recursive remove.
                guard Darwin.unlink(url.path) == 0 else { throw NSError(domain:NSPOSIXErrorDomain,code:Int(errno)) }
            }
            catch { deletionError = error }
        }
        if let error = coordinationError { throw error }
        if let error = deletionError { throw error }
    }
}
