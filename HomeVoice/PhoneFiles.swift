import SwiftUI
import UniformTypeIdentifiers

private struct SavedFolder: Codable, Identifiable { let id: String; let name: String; let bookmark: Data }
struct DeletionProposal: Identifiable {
    let id: String
    let snapshotID: String
    let entry: FileEntry
    let deadline: TimeInterval
    let remote: Bool
    let connectionEpoch: UUID
}

@MainActor
final class PhoneFiles: ObservableObject {
    @Published private(set) var folderNames: [String] = []
    @Published private(set) var report: FileReport?
    @Published private(set) var message = "חבר מקום אחסון כדי שהסוכן יוכל לאתר קבצים."
    @Published private(set) var busy = false
    @Published private(set) var connected = false
    @Published var pendingDeletion: DeletionProposal?
    @Published var query = ""
    private var saved: [SavedFolder] = []
    private var inventory: FileInventory?
    private var socket: URLSessionWebSocketTask?
    private var reader: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var connectionEpoch = UUID()
    private var seen = Set<String>()
    private var consent = FileConsent()
    private var address = "", secret = ""
    private let session = URLSession(configuration: .ephemeral)
    private var demo: Bool { ProcessInfo.processInfo.arguments.contains("--demo") }
    var visibleEntries: [FileEntry] {
        (report?.entries ?? []).filter { query.isEmpty || $0.relativePath.localizedCaseInsensitiveContains(query) }
            .sorted { max($0.createdAt,$0.modifiedAt) > max($1.createdAt,$1.modifiedAt) }
    }
    init() {
        if let data = UserDefaults.standard.data(forKey: "homevoice.file-folders"),
           let folders = try? JSONDecoder().decode([SavedFolder].self, from: data) {
            saved = Array(folders.prefix(16)); folderNames = saved.map(\.name)
        }
        if demo && ProcessInfo.processInfo.arguments.contains("--demo-files") {
            let root = UUID().uuidString
            report = FileReport(snapshotID: UUID().uuidString, roots: [FileRoot(id: root, name: "הורדות לדוגמה")],
                entries: [FileEntry(id: UUID().uuidString, rootID: root, relativePath: "sample-download.torrent",
                    kind: "file", byteCount: 4200, modifiedAt: Date().timeIntervalSince1970, createdAt:Date().timeIntervalSince1970)], partial: false, unreadableCount: 0)
            folderNames = ["הורדות לדוגמה"]; message = "תצוגה מקדימה · ללא גישה לקבצים או חיבור"
        }
    }
    private func persist() {
        if let data = try? JSONEncoder().encode(saved) { UserDefaults.standard.set(data, forKey: "homevoice.file-folders") }
        folderNames = saved.map(\.name)
    }
    func add(_ urls: [URL]) async {
        guard !demo, !busy, pendingDeletion == nil else { return }
        for url in urls.prefix(max(0,16-saved.count)) {
            guard url.startAccessingSecurityScopedResource() else { message = "לא התקבלה הרשאה למקום שבחרת."; continue }
            defer { url.stopAccessingSecurityScopedResource() }
            do {
                let data = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
                saved.append(SavedFolder(id: UUID().uuidString, name: "\(url.lastPathComponent) · מקום \(saved.count+1)", bookmark: data))
            } catch { message = "לא ניתן לשמור גישה למקום שבחרת." }
        }
        persist(); await scan(); await connectIfPossible()
    }
    func revokeAll() {
        guard !busy else { return }
        disconnect(); saved = []; persist(); report = nil; inventory = nil
        message = "הגישה נותקה. הקבצים עצמם לא שונו."
    }
    private func grants() -> [FolderGrant] {
        saved.compactMap { folder in
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: folder.bookmark, options: .withoutUI,
                relativeTo: nil, bookmarkDataIsStale: &stale), !stale else { return nil }
            return FolderGrant(id: folder.id, url: url, name:folder.name)
        }
    }
    func pair(address: String, secret: String) async {
        guard !demo else { return }
        if self.address != address || self.secret != secret { disconnect() }
        self.address = address; self.secret = secret
        await connectIfPossible()
    }
    func scan(requestID: String? = nil) async {
        guard !demo else { return }
        guard !busy, pendingDeletion == nil else {
            if let id = requestID { await send(["type":"files.refreshFailed","requestID":id,"code":"busy"]) }
            return
        }
        let locations = grants()
        guard !locations.isEmpty else {
            inventory = nil; report = nil
            message = "בחר מקום אחסון במסך הקבצים כדי לתת גישה."
            if let id = requestID { await send(["type":"files.refreshFailed","requestID":id,"code":"access"]) }
            disconnect(); return
        }
        let generation = connectionEpoch
        busy = true; message = "מאתר קבצים…"
        let result = await Task.detached(priority: .utility) { () -> FileInventory in
            var opened = [FolderGrant]()
            for grant in locations where grant.url.startAccessingSecurityScopedResource() { opened.append(grant) }
            defer { opened.forEach { $0.url.stopAccessingSecurityScopedResource() } }
            return FileInventory(grants: opened)
        }.value
        inventory = result; busy = false
        let missing = max(0,saved.count-result.report.roots.count)
        report = FileReport(snapshotID:result.report.snapshotID, roots:result.report.roots, entries:result.report.entries,
            partial:result.report.partial || missing > 0, unreadableCount:result.report.unreadableCount+missing)
        if result.report.roots.isEmpty { disconnect(); message = "יש לחבר מחדש מקום אחסון כדי לחדש את ההרשאה."; return }
        message = "נמצאו \(result.report.entries.count) פריטים" + (result.report.partial ? " · הרשימה חלקית" : "")
        if result.report.roots.count < saved.count { message += " · לחלק מהמקומות דרוש חיבור מחדש" }
        await publish(requestID: generation == connectionEpoch ? requestID : nil)
    }
    private func connectIfPossible() async {
        guard !demo, socket == nil, !saved.isEmpty, !address.isEmpty, secret.count >= 32 else { return }
        do {
            let base = try HomeAddress.validate(address)
            var components = URLComponents(url: base.appendingPathComponent("v1/files/events"), resolvingAgainstBaseURL: false)!
            components.scheme = base.scheme == "https" ? "wss" : "ws"
            var request = URLRequest(url: components.url!); request.timeoutInterval = 15
            request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
            let ws = session.webSocketTask(with: request), generation = UUID()
            connectionEpoch = generation; socket = ws; ws.resume()
            reader = Task { [weak self] in
                do {
                    while !Task.isCancelled {
                        let frame = try await ws.receive()
                        guard let self = self, self.connectionEpoch == generation, !Task.isCancelled else { return }
                        let data: Data
                        switch frame { case .string(let text): data = Data(text.utf8); case .data(let bytes): data = bytes; @unknown default: continue }
                        guard let event = try JSONSerialization.jsonObject(with: data) as? [String:Any], let type = event["type"] as? String else { continue }
                        if type == "files.connected" {
                            self.connected = true
                            await self.scan()
                        } else if type == "files.refresh", let id = event["requestID"] as? String {
                            await self.scan(requestID: id)
                        } else if type == "files.proposeDeletion" {
                            await self.propose(event)
                        }
                    }
                } catch {
                    guard let self = self, self.connectionEpoch == generation, !Task.isCancelled else { return }
                    self.disconnect(); self.message = "רשימת הקבצים לא מחוברת לסוכן. אפשר לחבר מחדש כשהאפליקציה פתוחה."
                }
            }
        } catch { message = "יש לחבר תחילה את האפליקציה למחשב בבית." }
    }
    func reconnect() async { disconnect(); await connectIfPossible() }
    private func disconnect() {
        connectionEpoch = UUID(); reader?.cancel(); reader = nil
        socket?.cancel(with: .goingAway, reason: nil); socket = nil; connected = false
        expiry?.cancel(); expiry = nil; pendingDeletion = nil; consent.reset()
    }
    private func send(_ value: [String:Any]) async {
        guard let ws = socket else { return }
        do {
            let data = try JSONSerialization.data(withJSONObject: value)
            guard data.count < 2*1024*1024 else { return }
            try await ws.send(.string(String(decoding: data, as: UTF8.self)))
        } catch { disconnect(); message = "החיבור לרשימת הקבצים נותק." }
    }
    private func publish(requestID: String?) async {
        guard connected, let report = report, !report.roots.isEmpty,
              let value = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(report)) else { return }
        await send(["type":"files.snapshot","snapshot":value,"requestID":requestID.map { $0 as Any } ?? NSNull()])
    }
    private func propose(_ event: [String:Any]) async {
        guard let request = event["requestID"] as? String, UUID(uuidString: request) != nil,
              let snapshot = event["snapshotID"] as? String, let entryID = event["entryID"] as? String,
              let expires = event["expiresAt"] as? Double, !seen.contains(request), seen.count < 1000 else { return }
        seen.insert(request)
        guard !busy, pendingDeletion == nil, snapshot == inventory?.report.snapshotID,
              let entry = inventory?.entry(entryID), entry.kind == "file", expires > Date().timeIntervalSince1970 else {
            await send(["type":"files.decision","requestID":request,"state":"changed"]); return
        }
        let lifetime = min(60,expires-Date().timeIntervalSince1970)
        let deadline = ProcessInfo.processInfo.systemUptime+lifetime
        guard consent.issue(id:request,epoch:connectionEpoch,deadline:deadline) else { return }
        pendingDeletion = DeletionProposal(id:request, snapshotID:snapshot, entry:entry,
            deadline:deadline, remote:true, connectionEpoch:connectionEpoch)
        scheduleExpiry(lifetime, proposalID:request)
    }
    func proposeLocally(_ entry: FileEntry) {
        guard !demo, !busy, pendingDeletion == nil, entry.kind == "file", let report = inventory?.report else { return }
        let id = UUID().uuidString, deadline = ProcessInfo.processInfo.systemUptime+60
        guard consent.issue(id:id,epoch:connectionEpoch,deadline:deadline) else { return }
        pendingDeletion = DeletionProposal(id:id, snapshotID:report.snapshotID, entry:entry,
            deadline:deadline, remote:false, connectionEpoch:connectionEpoch)
        scheduleExpiry(60, proposalID:id)
    }
    private func scheduleExpiry(_ seconds: Double, proposalID: String) {
        expiry?.cancel()
        expiry = Task { [weak self] in
            try? await Task.sleep(nanoseconds:UInt64(max(0,seconds)*1_000_000_000))
            if !Task.isCancelled { await self?.decide(proposalID:proposalID, confirmed:false) }
        }
    }
    func decide(proposalID: String, confirmed: Bool) async {
        guard let proposal = pendingDeletion, proposal.id == proposalID else { return }
        let verdict = consent.take(id:proposalID,epoch:connectionEpoch,
            now:ProcessInfo.processInfo.systemUptime,confirmed:confirmed)
        guard verdict != .foreign else { return }
        pendingDeletion = nil; expiry?.cancel(); expiry = nil
        var state = verdict == .expired ? "expired" : "cancelled"
        if verdict == .confirmed {
            guard !busy, let current = inventory, current.report.snapshotID == proposal.snapshotID,
                  ProcessInfo.processInfo.systemUptime < proposal.deadline,
                  !proposal.remote || (connected && proposal.connectionEpoch == connectionEpoch) else { await decision(proposal, state:"changed"); return }
            let locations = grants(); busy = true
            state = await Task.detached(priority:.utility) { () -> String in
                guard let grant = locations.first(where: { $0.id == proposal.entry.rootID }), grant.url.startAccessingSecurityScopedResource()
                else { return "failed" }
                defer { grant.url.stopAccessingSecurityScopedResource() }
                do {
                    try current.deleteConfirmedFile(entryID:proposal.entry.id, snapshotID:proposal.snapshotID, expiresAt:proposal.deadline)
                    return "deleted"
                } catch is FileInventoryError { return "changed" }
                catch { return "failed" }
            }.value
            busy = false
        }
        await decision(proposal, state:state)
        if state == "deleted" { await scan(); message = "הקובץ שבחרת נמחק." }
        else if state == "changed" || state == "failed" { message = "לא בוצעה מחיקה. יש לרענן את הרשימה ולבדוק את הקובץ." }
    }
    private func decision(_ proposal: DeletionProposal, state: String) async {
        if proposal.remote && proposal.connectionEpoch == connectionEpoch { await send(["type":"files.decision","requestID":proposal.id,"state":state]) }
    }
}

struct PhoneFilesView: View {
    @ObservedObject var files: PhoneFiles
    @State private var picker = false
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("הסוכן יכול לחפש שמות, גדלים ותאריכים במקומות שתחבר. תוכן הקבצים אינו נשלח למחשב.")
                        .font(.subheadline)
                    Button("חבר קבצים") { picker = true }
                    Text("מסך הקבצים מציג את מקומות האחסון הזמינים. אין צורך לדעת מראש שמות תיקיות.").font(.caption).foregroundStyle(.secondary)
                }
                Section("מקומות מחוברים") {
                    ForEach(Array(files.folderNames.enumerated()), id:\.offset) { _, name in Text(name) }
                    if !files.folderNames.isEmpty {
                        Button("סרוק מחדש") { Task { await files.scan() } }.disabled(files.busy)
                        Button(files.connected ? "מחובר לסוכן" : "חבר רשימה לסוכן") { Task { await files.reconnect() } }.disabled(files.connected || files.busy)
                        Button("נתק גישה לקבצים", role:.destructive) { files.revokeAll() }.disabled(files.busy)
                    }
                    Text(files.message).font(.caption)
                }
                Section("קבצים ותיקיות · עד 100 תוצאות אחרונות") {
                    TextField("חיפוש בשם, למשל torrent", text:$files.query).textInputAutocapitalization(.never).autocorrectionDisabled()
                    ForEach(Array(files.visibleEntries.prefix(100))) { entry in
                        HStack {
                            VStack(alignment:.leading, spacing:4) {
                                Text(entry.relativePath).lineLimit(3)
                                Text(entry.kind == "folder" ? "תיקייה" : ByteCountFormatter.string(fromByteCount:entry.byteCount, countStyle:.file)).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if entry.kind == "file" {
                                Button(role:.destructive) { files.proposeLocally(entry) } label: { Image(systemName:"trash") }
                                    .buttonStyle(.borderless).accessibilityLabel("מחק \(entry.relativePath)").disabled(files.busy)
                            }
                        }
                    }
                }
            }.navigationTitle("קבצים לסוכן")
                .fileImporter(isPresented:$picker, allowedContentTypes:[.folder], allowsMultipleSelection:true) { result in
                    if case .success(let urls) = result { Task { await files.add(urls) } }
                }
        }.environment(\.layoutDirection,.rightToLeft)
    }
}

struct FileDeletionView: View {
    let proposal: DeletionProposal
    @ObservedObject var files: PhoneFiles
    var body: some View {
        VStack(spacing:24) {
            Image(systemName:"trash").font(.largeTitle).foregroundStyle(.red)
            Text(proposal.remote ? "הסוכן מציע למחוק קובץ" : "מחיקת קובץ").font(.title2.bold())
            if let root = files.report?.roots.first(where: { $0.id == proposal.entry.rootID }) {
                Text(root.name).font(.subheadline).foregroundStyle(.secondary)
            }
            Text(proposal.entry.relativePath).font(.headline).multilineTextAlignment(.center)
            Text(ByteCountFormatter.string(fromByteCount:proposal.entry.byteCount,countStyle:.file))
            Text(Date(timeIntervalSince1970:proposal.entry.modifiedAt),style:.date).font(.caption).foregroundStyle(.secondary)
            Text("המחיקה עשויה להיות בלתי הפיכה. יימחק רק הקובץ המוצג, לא תיקייה שלמה.").multilineTextAlignment(.center)
            Button("מחק את הקובץ",role:.destructive) { Task { await files.decide(proposalID:proposal.id, confirmed:true) } }.buttonStyle(.borderedProminent)
            Button("השאר את הקובץ") { Task { await files.decide(proposalID:proposal.id, confirmed:false) } }
        }.padding(28).environment(\.layoutDirection,.rightToLeft).interactiveDismissDisabled()
    }
}
