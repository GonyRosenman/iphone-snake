import SwiftUI
import EventKit
import AppIntents

struct ReminderConnection {
    let address: String
    let secret: String
    static func saved() throws -> ReminderConnection {
        let address = UserDefaults.standard.string(forKey: "homevoice.address") ?? ""
        _ = try HomeAddress.validate(address)
        let secret = PairingSecret.read()
        guard secret.count >= 32 else { throw ReminderActionError.message("שמור חיבור לבית לפני שימוש בפעולות.") }
        return ReminderConnection(address: address, secret: secret)
    }
    var isCurrent: Bool {
        address == UserDefaults.standard.string(forKey: "homevoice.address") && secret == PairingSecret.read()
    }
}
struct ReminderReview: Identifiable {
    let proposal: ReminderProposal
    let connection: ReminderConnection
    var id: String { proposal.id }
}
struct NextReminder: Decodable { let proposal: ReminderProposal? }
struct ClaimedReminder: Decodable { let proposal: ReminderProposal; let claim: String }

/// Shared by app UI and App Intent. No audio, polling loop, silent push or remote code.
@MainActor
final class PhoneActions: ObservableObject {
    static let shared = PhoneActions()
    @Published var review: ReminderReview?
    @Published var message = "הסוכן מכין תזכורת, ואתה מאשר את התוכן לפני שמירה."
    @Published var busy = false
    @Published var permitted = false
    private let store = EKEventStore()
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: NoActionRedirect(), delegateQueue: nil)
    }()
    private var demo: Bool { ProcessInfo.processInfo.arguments.contains("--demo") }
    private var enabled: Bool { UserDefaults.standard.bool(forKey: "homevoice.reminders-enabled") }
    private var journal: ReminderJournal {
        ReminderJournal(directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HomeVoice-reminder-receipts", isDirectory: true))
    }
    private static var authorized: Bool {
        if #available(iOS 17.0, *) { return EKEventStore.authorizationStatus(for: .reminder) == .fullAccess }
        return EKEventStore.authorizationStatus(for: .reminder) == .authorized
    }
    private func checkPermission() throws {
        guard !demo, enabled, Self.authorized else {
            throw ReminderActionError.message("פתח HomeVoice > פעולות ואפשר תזכורות תחילה.")
        }
    }
    func enable() async {
        guard !busy, !demo else { return }
        busy = true; defer { busy = false }
        do {
            let allowed: Bool
            if #available(iOS 17.0, *) { allowed = try await store.requestFullAccessToReminders() }
            else { allowed = try await store.requestAccess(to: .reminder) }
            UserDefaults.standard.set(allowed, forKey: "homevoice.reminders-enabled")
            permitted = allowed
            message = allowed ? "אפשר לקבל בקשות מהבית. כל תזכורת דורשת אישור שלך." : "לא ניתנה הרשאה לתזכורות."
        } catch { message = "לא ניתן לקבל הרשאה לתזכורות כרגע." }
    }
    func disable() {
        UserDefaults.standard.set(false, forKey: "homevoice.reminders-enabled")
        permitted = false; review = nil
        message = "הפעולות הושבתו ב־HomeVoice. הרשאת iOS ניתנת לשינוי בהגדרות."
    }
    private func request(_ path: String, connection: ReminderConnection, body: [String: Any]? = nil) throws -> URLRequest {
        guard connection.isCurrent else { throw ReminderActionError.message("החיבור לבית השתנה. בדוק את הבקשה מחדש.") }
        var req = URLRequest(url: try HomeAddress.validate(connection.address).appendingPathComponent(path))
        req.timeoutInterval = 12
        req.setValue("Bearer \(connection.secret)", forHTTPHeaderField: "Authorization")
        if let body = body {
            req.httpMethod = "POST"; req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return req
    }
    private func data(_ path: String, connection: ReminderConnection, body: [String: Any]? = nil) async throws -> Data {
        let (data, response) = try await session.data(for: request(path, connection: connection, body: body))
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw ReminderActionError.message("הפעולה אינה זמינה או כבר נצרכה. בדוק בבית; אין ניסיון חוזר אוטומטי.")
        }
        guard data.count <= 8192 else { throw ReminderActionError.message("תשובת המחשב אינה תקינה.") }
        return data
    }
    func pending() async throws -> ReminderReview? {
        try checkPermission()
        let connection = try ReminderConnection.saved()
        let result = try JSONDecoder().decode(NextReminder.self, from: await data("v1/actions/reminders/next", connection: connection))
        try result.proposal?.validate()
        return result.proposal.map { ReminderReview(proposal: $0, connection: connection) }
    }
    func refresh() async {
        guard !busy else { return }
        if demo {
            let proposal = ReminderProposal(id: "00000000-0000-4000-8000-000000000117", title: "לבדוק את הקבצים שהורדתי", dueAt: nil, expiresAt: Date().timeIntervalSince1970 + 600)
            review = ReminderReview(proposal: proposal, connection: ReminderConnection(address: "", secret: ""))
            message = "תצוגה מקדימה · בקשה לדוגמה בלבד"; return
        }
        busy = true; defer { busy = false }
        permitted = enabled && Self.authorized
        do { review = try await pending(); message = review == nil ? "אין בקשות ממתינות בבית." : "בדוק את התוכן לפני האישור." }
        catch { review = nil; message = error.localizedDescription }
    }
    func saveConfirmed(_ review: ReminderReview) async throws -> String {
        guard !busy else { throw ReminderActionError.message("פעולה אחרת עדיין בביצוע.") }
        busy = true; defer { busy = false }
        let exact = review.proposal
        let connection = review.connection
        try checkPermission(); try exact.validate(); try Task.checkCancellation()
        // Capture actual paired endpoint before any await. Never send credentials to a redirect.
        let claim = try JSONDecoder().decode(ClaimedReminder.self, from:
            await data("v1/actions/reminders/\(exact.id)/claim", connection: connection, body: ["confirmed": true]))
        guard claim.proposal == exact, UUID(uuidString: claim.claim) != nil else {
            throw ReminderActionError.message("הבקשה השתנתה. לא נשמרה תזכורת.")
        }
        do {
            guard connection.isCurrent else {
                throw ReminderActionError.message("החיבור לבית השתנה. הפעולה נעצרה.")
            }
            try checkPermission(); try exact.validate(); try Task.checkCancellation()
            guard let calendar = store.defaultCalendarForNewReminders(), calendar.allowsContentModifications else {
                throw ReminderActionError.message("אין רשימת תזכורות זמינה לשמירה.")
            }
            _ = try journal.begin(exact)
            let reminder = EKReminder(eventStore: store)
            reminder.calendar = calendar; reminder.title = exact.title
            if let due = exact.dueAt {
                let date = Date(timeIntervalSince1970: due)
                reminder.dueDateComponents = Calendar.current.dateComponents([.calendar, .timeZone, .year, .month, .day, .hour, .minute], from: date)
                reminder.addAlarm(EKAlarm(absoluteDate: date))
            }
            // Synchronous commit after durable local spend; no suspension or retry between these.
            try store.save(reminder, commit: true)
        } catch {
            if connection.isCurrent {
                _ = try? await data("v1/actions/reminders/\(exact.id)/receipt", connection: connection, body: ["claim": claim.claim, "state": "uncertain"])
            }
            throw ReminderActionError.message("השמירה לא אושרה. בדוק בתזכורות לפני יצירת בקשה חדשה; לא ננסה שוב אוטומטית.")
        }
        self.review = nil
        var reported = false
        if connection.isCurrent {
            reported = (try? await data("v1/actions/reminders/\(exact.id)/receipt", connection: connection, body: ["claim": claim.claim, "state": "saved"])) != nil
        }
        let result = reported ? "התזכורת נשמרה באייפון והסוכן קיבל דיווח." : "התזכורת נשמרה באייפון. הדיווח לבית לא התקבל; אל תיצור אותה שוב."
        message = result; return result
    }
}

final class NoActionRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

struct ReviewHomeReminderIntent: AppIntent {
    static var title: LocalizedStringResource = "אישור תזכורת מהבית"
    static var description = IntentDescription("בודק בקשה מהסוכן בבית ומבקש אישור לפני יצירת תזכורת. יש לאפשר תזכורות ב־HomeVoice תחילה.")
    static var openAppWhenRun: Bool = false
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let exact = try await PhoneActions.shared.pending() else { return .result(dialog: "אין בקשות ממתינות בבית.") }
        // The fetched immutable proposal survives the Siri confirmation suspension.
        try await requestConfirmation(result: .result(dialog: IntentDialog(stringLiteral: "לשמור בתזכורות: \(exact.proposal.summary)?")))
        let result = try await PhoneActions.shared.saveConfirmed(exact)
        return .result(dialog: IntentDialog(stringLiteral: result))
    }
}

struct HomeVoiceShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: ReviewHomeReminderIntent(), phrases: ["Review home reminder in \(.applicationName)"],
                    shortTitle: "תזכורת מהבית", systemImageName: "checklist")
    }
}

struct PhoneActionsView: View {
    @ObservedObject var actions = PhoneActions.shared
    @State private var confirming: ReminderReview?
    var body: some View {
        NavigationStack {
            List {
                Section("פעולות בלי לפתוח את האפליקציה האחרת") {
                    Label("תזכורות", systemImage: "checklist").font(.title2.bold())
                    Text("הסוכן בבית מכין בקשה. לאחר אישור שלך, HomeVoice שומרת אותה ישירות בתזכורות של האייפון.")
                    Text("אפשר להפעיל דרך Siri או Shortcuts בזמן שימוש באפליקציה אחרת. זו פעולה לפי בקשתך, ולא סוכן שרץ תמיד ברקע.").font(.caption).foregroundStyle(.secondary)
                }
                Section("הרשאה ובקרה") {
                    if actions.permitted {
                        Button("השבת פעולות בתזכורות", role: .destructive) { actions.disable() }
                    } else { Button("אפשר תזכורות באייפון") { Task { await actions.enable() } } }
                    Text("iOS מבקשת הרשאת קריאה וכתיבה לתזכורות. HomeVoice יוצרת רק פריטים שאישרת; אינה סורקת או שולחת את התזכורות הקיימות לבית.").font(.caption)
                    Button("בדוק בקשה מהבית") { Task { await actions.refresh() } }
                    Text(actions.message).font(.callout)
                }
                if let review = actions.review {
                    Section("בקשה ממתינה") {
                        Text(review.proposal.summary).font(.headline)
                        Button("בדוק ואשר שמירה") { confirming = review }
                    }
                }
                Section("הפעלה מ־Shortcuts") {
                    Text("חפש HomeVoice ובחר ׳אישור תזכורת מהבית׳. אפשר להוסיף את הפעולה לקיצור דרך ולהפעיל אותו באמצעות Siri.")
                    Text("נדרשים חיבור הבית השמור, רשת זמינה ואייפון מאומת. הבקשות פגות לאחר 10 דקות. אין הפעלה מרחוק או חידוש אוטומטי אחרי סגירה.").font(.caption).foregroundStyle(.secondary)
                }
            }.navigationTitle("פעולות")
            .disabled(actions.busy)
            .sheet(item: $confirming) { exact in
                VStack(spacing: 24) {
                    Text("לשמור בתזכורות?").font(.title2.bold())
                    Text(exact.proposal.summary).font(.headline)
                    Text("תישמר ברשימת ברירת המחדל באייפון.").foregroundStyle(.secondary)
                    Button("אשר שמירה") { confirming = nil; Task {
                        do { _ = try await actions.saveConfirmed(exact) }
                        catch { actions.message = error.localizedDescription }
                    } }.buttonStyle(.borderedProminent)
                    Button("חזור ללא שמירה", role: .cancel) { confirming = nil }
                }.padding(30).presentationDetents([.medium]).environment(\.layoutDirection, .rightToLeft)
            }
        }.environment(\.layoutDirection, .rightToLeft).task { await actions.refresh() }
    }
}
