import SwiftUI
import AVFoundation
import Security
import UIKit
import WebRTC

@main
struct HomeVoiceApp: App {
    @StateObject private var model = VoiceModel()
    @StateObject private var files = PhoneFiles()
    var body: some Scene { WindowGroup { HomeView(model:model, files:files) } }
}

enum PairingSecret {
    private static let service = "org.homevoicedemo.pairing"
    static func read() -> String {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecReturnData as String: true]
        var value: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }
    static func save(_ value: String) throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service]
        let attributes: [String: Any] = [kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var result = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if result == errSecItemNotFound {
            result = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard result == errSecSuccess else { throw VoiceError.message("לא ניתן לשמור את קוד החיבור באופן מאובטח.") }
    }
}

final class VoicePeer: NSObject, RTCPeerConnectionDelegate, RTCDataChannelDelegate {
    private static let initialized: Void = { RTCInitializeSSL() }()
    private let factory: RTCPeerConnectionFactory
    private var peer: RTCPeerConnection?
    private var channel: RTCDataChannel?
    private var track: RTCAudioTrack?
    private var wantsMute = false
    var onEvent: (([String: Any]) -> Void)?
    var onFailure: (() -> Void)?
    var onConnected: ((Bool) -> Void)?
    override init() {
        _ = Self.initialized
        factory = RTCPeerConnectionFactory()
        super.init()
    }
    func offer() async throws -> String {
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let connection = factory.peerConnection(with: config, constraints: constraints, delegate: self)
        else { throw VoiceError.message("לא ניתן להכין חיבור קולי.") }
        peer = connection
        let source = factory.audioSource(with: RTCMediaConstraints(mandatoryConstraints: nil,
            optionalConstraints: ["googEchoCancellation": "true", "googNoiseSuppression": "true"]))
        let audio = factory.audioTrack(with: source, trackId: "voice")
        audio.isEnabled = !wantsMute
        track = audio
        connection.add(audio, streamIds: ["homevoice"])
        channel = connection.dataChannel(forLabel: "oai-events", configuration: RTCDataChannelConfiguration())
        channel?.delegate = self
        let offer: RTCSessionDescription = try await withCheckedThrowingContinuation { continuation in
            connection.offer(for: RTCMediaConstraints(mandatoryConstraints: ["OfferToReceiveAudio": "true"], optionalConstraints: nil)) { description, error in
                if let error = error { continuation.resume(throwing: error) }
                else if let description = description { continuation.resume(returning: description) }
                else { continuation.resume(throwing: VoiceError.message("לא התקבלה הצעת חיבור.")) }
            }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.setLocalDescription(offer) { error in
                if let error = error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
        let deadline = Date().addingTimeInterval(8)
        while connection.iceGatheringState != .complete && Date() < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        guard connection.iceGatheringState == .complete, let sdp = connection.localDescription?.sdp
        else { throw VoiceError.message("הכנת החיבור התארכה. נסה שוב לאחר בדיקת הרשת.") }
        return sdp
    }
    func answer(_ sdp: String) async throws {
        guard let peer = peer else { throw VoiceError.message("חיבור קולי חסר.") }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            peer.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: sdp)) { error in
                if let error = error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
    }
    func mute(_ value: Bool) { wantsMute = value; track?.isEnabled = !value }
    func close() {
        track?.isEnabled = false
        channel?.close(); peer?.close()
        channel = nil; peer = nil; track = nil
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        if newState == .failed { onFailure?() }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        onConnected?(newState == .connected)
        if newState == .failed { onFailure?() }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        // The locally-created oai-events channel owns application events.
    }
    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {}
    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        guard let event = try? JSONSerialization.jsonObject(with: buffer.data) as? [String: Any] else { return }
        onEvent?(event)
    }
}

@MainActor
final class VoiceModel: ObservableObject {
    @Published var home = UserDefaults.standard.string(forKey: "homevoice.address") ?? ""
    @Published var secret = PairingSecret.read()
    @Published var message = "חבר את האפליקציה למחשב בבית"
    @Published var homeConnected = false
    private(set) var pairedAddress = ""
    private(set) var pairedSecret = ""
    @Published var ready = false
    @Published var active = false
    @Published var mediaConnected = false
    @Published var busy = false
    @Published var muted = false
    @Published var finishing = false
    @Published var userCaption = ""
    @Published var agentCaption = ""
    @Published var agentWorking = false
    @Published var showSettings = false
    let systemCall = SystemCall()
    @Published var startedAt: Date?
    private var endingBackgroundTask = UIBackgroundTaskIdentifier.invalid
    private var peer: VoicePeer?
    private var callID: String?
    private var controlID: String?
    private var controlEpoch = UUID()
    private var remoteAnswerApplied = false
    private var greetingReported = false
    private var socket: URLSessionWebSocketTask?
    private var socketReader: Task<Void, Never>?
    private var maxDuration: Task<Void, Never>?
    private var epoch = UUID()
    private let session = URLSession(configuration: .ephemeral)
    var demo: Bool { ProcessInfo.processInfo.arguments.contains("--demo") }

    init() {
        systemCall.onEnd = { [weak self] in Task { await self?.stop() } }
        systemCall.onMute = { [weak self] value in
            self?.muted = value; self?.peer?.mute(value)
        }
        systemCall.onFailure = { [weak self] in self?.message = "לא ניתן לשנות את מצב השמע כרגע." }
        if demo {
            message = "תצוגה מקדימה · ללא חיבור או הקלטה"
            userCaption = "בדוק בבקשה את מצב העבודה בבית"
            agentCaption = "הסוכן בבית יקבל את הבקשה ויחזיר תשובה לשיחה."
            if ProcessInfo.processInfo.arguments.contains("--demo-call") {
                active = true; mediaConnected = true; startedAt = Date()
            }
        }
    }
    private func request(_ path: String, body: [String: Any]? = nil) throws -> URLRequest {
        let draft = path == "v1/status" || path == "v1/events"
        let address = draft ? home : pairedAddress
        let code = draft ? secret : pairedSecret
        let base = try HomeAddress.validate(address)
        guard code.count >= 32 else { throw VoiceError.message("נדרש קוד חיבור אישי מהמחשב.") }
        var req = URLRequest(url: base.appendingPathComponent(path))
        req.timeoutInterval = 45
        req.setValue("Bearer \(code)", forHTTPHeaderField: "Authorization")
        if let body = body {
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return req
    }
    private func fetch<T: Decodable>(_ path: String, body: [String: Any]? = nil) async throws -> T {
        let (data, response) = try await session.data(for: request(path, body: body))
        guard let http = response as? HTTPURLResponse else { throw VoiceError.message("המחשב לא החזיר תשובה.") }
        guard (200..<300).contains(http.statusCode) else {
            switch http.statusCode {
            case 401: throw VoiceError.message("קוד החיבור אינו תקף.")
            case 409: throw VoiceError.message("השיחה בבית כבר בשימוש. לא נפתחה שיחה מתחרה.")
            case 503: throw VoiceError.message("המחשב מחובר, אך השירות הקולי עדיין אינו זמין.")
            default: throw VoiceError.message("החיבור לא הושלם. יש לבדוק את מצבו במחשב.")
            }
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
    func connectHome() async {
        guard !busy, !active, !demo else { return }
        busy = true
        let address = home, code = secret
        defer { busy = false }
        do {
            let status: HomeStatus = try await fetch("v1/status")
            guard address == home, code == secret else { throw VoiceError.message("פרטי החיבור השתנו. בדוק ושמור שוב.") }
            try PairingSecret.save(code)
            pairedAddress = address; pairedSecret = code
            UserDefaults.standard.set(home, forKey: "homevoice.address")
            homeConnected = false; controlID = nil; ready = status.ready; message = status.message
            try openControl()
            showSettings = false
        } catch { homeConnected = false; ready = false; message = error.localizedDescription }
    }
    private func openControl() throws {
        let connectionAttempt = UUID(); controlEpoch = connectionAttempt
        socketReader?.cancel(); socket?.cancel(with: .goingAway, reason: nil)
        var req = try request("v1/events")
        var components = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)!
        components.scheme = components.scheme == "https" ? "wss" : "ws"
        req.url = components.url
        let ws = session.webSocketTask(with: req)
        socket = ws; ws.resume()
        socketReader = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    let frame = try await ws.receive()
                    let data: Data
                    switch frame { case .string(let text): data = Data(text.utf8); case .data(let bytes): data = bytes; @unknown default: continue }
                    guard !Task.isCancelled, self?.controlEpoch == connectionAttempt else { return }
                    if let event = try? JSONDecoder().decode(HomeEvent.self, from: data) { self?.control(event) }
                }
            } catch {
                guard !Task.isCancelled, self?.controlEpoch == connectionAttempt else { return }
                self?.homeConnected = false; self?.ready = false; self?.controlID = nil
                if self?.active == true { await self?.stop() }
                self?.message = "החיבור לבית נותק. חבר מחדש כדי להמשיך."
            }
        }
    }
    private func control(_ event: HomeEvent) {
        if event.type == "home.connected" {
            guard let identifier = event.connectionID else { return }
            controlID = identifier; homeConnected = true
            if ready { message = "המחשב מוכן לשיחה" }; return
        }
        guard event.callID == nil || event.callID == callID else { return }
        if event.type == "call.closed" { cleanup(); message = "השיחה הסתיימה" }
        if event.type == "call.error" { cleanup(); ready = false; message = event.text ?? "השיחה נעצרה במחשב." }
        if event.type == "agent.working" { agentWorking = true }
        if event.type == "agent.done" { agentWorking = false }
        if event.type == "greeting.unavailable" { message = "השיחה מחוברת, אך פתיחת הקול לא אושרה במחשב." }
    }
    private func reportPeerConnected(_ attempt: UUID) async {
        guard epoch == attempt, active, remoteAnswerApplied, mediaConnected,
              !greetingReported, let id = callID, let ws = socket else { return }
        systemCall.didConnect(attempt)
        greetingReported = true
        do {
            let data = try JSONSerialization.data(withJSONObject: ["type":"peer.connected", "callID":id])
            try await ws.send(.string(String(decoding: data, as: UTF8.self)))
        } catch {
            guard epoch == attempt else { return }
            await stop(); message = "החיבור לבית נותק לפני תחילת השיחה."
        }
    }
    func start() async {
        guard homeConnected, ready, let controlID = controlID, !busy, !active, !demo else { return }
        busy = true; let attempt = UUID(); epoch = attempt
        remoteAnswerApplied = false; greetingReported = false
        message = "מכין שיחה…"
        defer { busy = false }
        do {
            let allowed = await AVCaptureDevice.requestAccess(for: .audio)
            guard allowed else { throw VoiceError.message("כדי לדבר, אפשר גישה למיקרופון בהגדרות האייפון.") }
            guard epoch == attempt else { return }
            try await systemCall.begin(attempt)
            guard epoch == attempt else { return }
            let rtc = VoicePeer(); peer = rtc
            rtc.mute(muted)
            rtc.onEvent = { [weak self] event in Task { @MainActor in
                guard let self = self, self.epoch == attempt else { return }; self.liveEvent(event)
            } }
            rtc.onFailure = { [weak self] in Task { @MainActor in
                guard let self = self, self.epoch == attempt else { return }; await self.stop(); self.message = "החיבור הקולי נותק."
            } }
            rtc.onConnected = { [weak self] connected in Task { @MainActor in
                guard let self = self, self.epoch == attempt else { return }
                self.mediaConnected = connected
                if connected { self.message = "אפשר לדבר"; await self.reportPeerConnected(attempt) }
            } }
            let sdp = try await rtc.offer()
            guard epoch == attempt else { rtc.close(); return }
            callID = attempt.uuidString
            let answer: CallAnswer = try await fetch("v1/calls", body: ["callID": attempt.uuidString, "sdp": sdp, "controlID": controlID])
            guard epoch == attempt else { return }
            guard answer.callID == attempt.uuidString, answer.model == "gpt-live-1.1-codex" else {
                throw VoiceError.message("המחשב החזיר חיבור קולי לא צפוי.")
            }
            try await rtc.answer(answer.sdp)
            guard epoch == attempt else { rtc.close(); return }
            remoteAnswerApplied = true
            active = true; finishing = false; userCaption = ""; agentCaption = ""
            rtc.mute(muted)
            startedAt = Date()
            message = "מתחבר לשיחה…"
            await reportPeerConnected(attempt)
            guard epoch == attempt else { return }
            maxDuration = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 300_000_000_000)
                if !Task.isCancelled { await self?.stop() }
            }
        } catch {
            // A failed HTTP exchange may still have admitted native voice. Reconcile this exact call.
            if callID != nil { await stop() } else { cleanup() }
            message = error.localizedDescription
        }
    }
    private func liveEvent(_ event: [String: Any]) {
        let type = event["type"] as? String ?? ""
        if type == "session.started" { message = "אפשר לדבר" }
        if type == "session.input_transcript.delta", let text = event["delta"] as? String {
            userCaption = String((userCaption + text).suffix(4000))
        }
        if type == "session.output_transcript.delta", let text = event["delta"] as? String {
            agentCaption = String((agentCaption + text).suffix(4000))
        }
        // Native Codex owns handoffs and their return path. Never dispatch a second backend task here.
    }
    func toggleMute() { systemCall.requestMute(!muted) }
    func endByUser() { systemCall.requestEnd() }
    func selectRoute(_ id: String) {
        do { try systemCall.selectRoute(id) }
        catch { message = error.localizedDescription }
    }
    func becameActive() async {
        // Refresh an idle/suspended control socket, never redial a voice call.
        if !active && !busy && !home.isEmpty && !secret.isEmpty && !demo { await connectHome() }
    }
    func stop() async {
        guard !finishing else { return }
        finishing = true; peer?.mute(true); message = "מסיים שיחה…"
        // A lock-screen End may remove audio background eligibility immediately.
        // Keep only the bounded HTTP close reconciliation alive, not the call.
        endingBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Close HomeVoice call") { [weak self] in
            Task { @MainActor in self?.endCleanupBackgroundTask() }
        }
        defer { endCleanupBackgroundTask() }
        if let id = callID {
            struct Result: Decodable { let closed: Bool }
            do {
                let result: Result = try await fetch("v1/calls/close", body: ["callID": id])
                cleanup()
                message = result.closed ? "השיחה הסתיימה" : "סגירת השיחה עדיין לא אושרה במחשב."
            } catch { cleanup(); ready = false; message = "לא התקבל אישור סגירה. בדוק במחשב לפני שיחה נוספת." }
        } else { cleanup() }
    }
    private func endCleanupBackgroundTask() {
        if endingBackgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(endingBackgroundTask); endingBackgroundTask = .invalid
        }
    }
    private func cleanup() {
        epoch = UUID(); maxDuration?.cancel(); maxDuration = nil
        peer?.close(); peer = nil; callID = nil
        active = false; mediaConnected = false; muted = false; finishing = false; agentWorking = false
        remoteAnswerApplied = false; greetingReported = false
        startedAt = nil
        systemCall.finish()
    }
}

struct VoiceView: View {
    @ObservedObject var model: VoiceModel
    @Environment(\.scenePhase) private var phase
    var body: some View {
        VStack(spacing: 24) {
            HStack {
                Label("בבית", systemImage: "house.fill").font(.title2.bold())
                Spacer()
                Button { model.showSettings = true } label: { Image(systemName: "gearshape") }
                    .accessibilityLabel("הגדרות חיבור").disabled(model.active || model.busy)
            }
            HStack(spacing: 8) {
                Circle().fill(model.homeConnected ? Color.green : Color.secondary).frame(width: 8, height: 8)
                Text(model.homeConnected ? "מחובר למחשב בבית" : "המחשב עדיין לא מחובר").font(.subheadline)
                Spacer()
            }
            Spacer(minLength: 0)
            ZStack {
                Circle().fill(Color.cyan.opacity(0.10)).frame(width: 220, height: 220)
                Circle().stroke(Color.cyan.opacity(0.3), lineWidth: 1).frame(width: 190, height: 190)
                Image(systemName: model.muted ? "mic.slash.fill" : "waveform")
                    .font(.system(size: 68, weight: .light)).foregroundStyle(.cyan)
            }
            Text(model.active ? (model.mediaConnected ? "אני מקשיב" : "מתחבר לשיחה") : "הסוכן שלך, בקול").font(.title.bold())
            Text(model.message).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if !model.userCaption.isEmpty || !model.agentCaption.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if !model.userCaption.isEmpty { Text(model.userCaption).foregroundStyle(.secondary) }
                        if !model.agentCaption.isEmpty { Text(model.agentCaption) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 170)
            }
            if model.agentWorking { Label("הסוכן בבית עובד על הבקשה", systemImage: "desktopcomputer").font(.caption) }
            Spacer(minLength: 0)
            if model.active {
                CallControls(model: model, audio: model.systemCall)
                HStack(spacing: 24) {
                    Button { model.toggleMute() } label: { Label(model.muted ? "בטל השתקה" : "השתק", systemImage: model.muted ? "mic.slash" : "mic") }
                        .buttonStyle(.bordered)
                    Button(role: .destructive) { model.endByUser() } label: { Label("סיים", systemImage: "phone.down.fill") }
                        .buttonStyle(.borderedProminent).disabled(model.finishing)
                }
            } else {
                Button {
                    if !model.homeConnected { model.showSettings = true }
                    else { Task { await model.start() } }
                } label: {
                    Label(model.homeConnected ? "התחל שיחה" : "חבר למחשב בבית", systemImage: model.homeConnected ? "mic.fill" : "link")
                        .frame(maxWidth: .infinity).padding(.vertical, 12)
                }
                .buttonStyle(.borderedProminent).tint(.cyan).foregroundStyle(.black)
                .disabled(model.busy || (model.homeConnected && !model.ready) || model.demo)
            }
            Text("האודיו ישירות ל־OpenAI · הביצוע אצל הסוכן בבית")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(28).background(Color(white: 0.045)).preferredColorScheme(.dark)
        .environment(\.layoutDirection, .rightToLeft)
        .sheet(isPresented: $model.showSettings) {
            NavigationStack {
                Form {
                    Section("המחשב הביתי") {
                        TextField("https://home.example", text: $model.home)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                        SecureField("קוד החיבור האישי", text: $model.secret).textInputAutocapitalization(.never)
                        Text("קוד אישי מהשירות בבית. אין צורך במפתח OpenAI באייפון.").font(.caption)
                    }
                    Button("בדוק ושמור חיבור") { Task { await model.connectHome() } }.disabled(model.busy)
                    Text(model.message).font(.caption).foregroundStyle(.secondary)
                }.navigationTitle("חיבור לבית")
                    .toolbar { Button("סגור") { model.showSettings = false } }
            }.environment(\.layoutDirection, .rightToLeft)
        }
        .task {
            await model.becameActive()
            if model.demo && ProcessInfo.processInfo.arguments.contains("--demo-call") {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                precondition(model.active, "Idle CallKit reset unexpectedly ended the offline call preview")
            }
        }
        .onChange(of: phase) { value in
            if value == .active { Task { await model.becameActive() } }
        }
    }
}


struct CallControls: View {
    @ObservedObject var model: VoiceModel
    @ObservedObject var audio: SystemCall
    var body: some View {
        VStack(spacing: 8) {
            if let start = model.startedAt { Text(start, style: .timer).monospacedDigit().font(.callout) }
            Menu {
                Button("רמקול") { model.selectRoute("speaker") }
                Button("אוזניית הטלפון") { model.selectRoute("receiver") }
                ForEach(audio.routes) { route in
                    Button(route.name) { model.selectRoute(route.id) }
                }
            } label: {
                Label(audio.outputName, systemImage: audio.speaker ? "speaker.wave.2.fill" : "ear")
            }.buttonStyle(.bordered).disabled(model.finishing)
            if audio.interrupted { Text("השמע מושהה על ידי האייפון").font(.caption).foregroundStyle(.secondary) }
        }
    }
}


struct HomeView: View {
    @ObservedObject var model: VoiceModel
    @ObservedObject var files: PhoneFiles
    @State private var tab = ProcessInfo.processInfo.arguments.contains("--demo-actions") ? 2 : (ProcessInfo.processInfo.arguments.contains("--demo-files") ? 1 : 0)
    var body: some View {
        TabView(selection:$tab) {
            VoiceView(model:model).tabItem { Label("שיחה",systemImage:"phone.fill") }.tag(0)
            PhoneFilesView(files:files).tabItem { Label("קבצים",systemImage:"folder.fill") }.tag(1)
            PhoneActionsView().tabItem { Label("פעולות", systemImage:"checklist") }.tag(2)
        }
        .preferredColorScheme(.dark)
        .onChange(of:model.homeConnected) { connected in
            if connected { Task { await files.pair(address:model.pairedAddress,secret:model.pairedSecret) } }
        }
        .sheet(item:$files.pendingDeletion) { proposal in FileDeletionView(proposal:proposal,files:files) }
    }
}
