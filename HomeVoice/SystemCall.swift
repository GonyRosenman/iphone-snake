import AVFoundation
import CallKit
import Combine
import UIKit
import WebRTC

struct AudioRoute: Identifiable {
    let id: String
    let name: String
}

// One outgoing call. CallKit owns activation; WebRTC owns the audio unit.
// App backgrounding/locking is deliberately not a hang-up event.
@MainActor
final class SystemCall: NSObject, CXProviderDelegate, RTCAudioSessionDelegate, ObservableObject {
    @Published private(set) var outputName = "רמקול"
    @Published private(set) var speaker = true
    @Published private(set) var routes: [AudioRoute] = []
    @Published private(set) var interrupted = false
    var onEnd: (() -> Void)?
    var onMute: ((Bool) -> Void)?
    var onFailure: (() -> Void)?
    private let provider: CXProvider
    private let controller = CXCallController()
    private var lifecycle = CallLifecycle()
    private var pending: CheckedContinuation<Void, Error>?
    private var startupTimeout: Task<Void, Never>?
    private var routeObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?
    private var activationForwarded = false
    private var connected = false
    private var preferSpeaker = true
    private var endRequested = false

    override init() {
        let config = CXProviderConfiguration(localizedName: "HomeVoice")
        config.supportsVideo = false
        config.maximumCallGroups = 1; config.maximumCallsPerCallGroup = 1
        config.supportedHandleTypes = [.generic]
        // A task-oriented private agent is not a contact to redial from Recents.
        config.includesCallsInRecents = false
        provider = CXProvider(configuration: config)
        super.init()
        provider.setDelegate(self, queue: .main)
        let rtc = RTCAudioSession.sharedInstance()
        rtc.useManualAudio = true; rtc.isAudioEnabled = false
        rtc.add(self)
        routeObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification,
            object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refreshRoute() }
            }
        interruptionObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification,
            object: nil, queue: .main) { [weak self] notification in
                let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                Task { @MainActor in
                    guard let self = self, self.lifecycle.id != nil else { return }
                    self.interrupted = type == AVAudioSession.InterruptionType.began.rawValue
                    // WebRTC handles the interruption notification itself. CallKit's
                    // reactivation resumes the same audio unit/session, never a new call.
                }
            }
    }

    func begin(_ id: UUID) async throws {
        guard lifecycle.begin(id) else { throw VoiceError.message("כבר קיימת שיחה באייפון.") }
        connected = false; preferSpeaker = true; endRequested = false
        try await withCheckedThrowingContinuation { continuation in
            pending = continuation
            startupTimeout = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard !Task.isCancelled, let self = self, self.lifecycle.owns(id), self.pending != nil else { return }
                self.finish(reason: .failed)
            }
            let action = CXStartCallAction(call: id, handle: CXHandle(type: .generic, value: "הסוכן בבית"))
            action.isVideo = false
            controller.request(CXTransaction(action: action)) { [weak self] error in
                guard error != nil else { return }
                Task { @MainActor in
                    guard let self = self, self.lifecycle.owns(id) else { return }
                    self.finish(reason: .failed)
                }
            }
        }
    }

    private func configureAudio() throws {
        let config = RTCAudioSessionConfiguration.webRTC()
        config.category = AVAudioSession.Category.playAndRecord.rawValue
        config.mode = AVAudioSession.Mode.voiceChat.rawValue
        config.categoryOptions = [.allowBluetooth]
        // Prevent WebRTC from resetting the category/options behind our route UI.
        RTCAudioSessionConfiguration.setWebRTC(config)
        let rtc = RTCAudioSession.sharedInstance()
        rtc.lockForConfiguration(); defer { rtc.unlockForConfiguration() }
        try rtc.setConfiguration(config)
        // No setActive(true): CallKit activates the session after fulfilling Start.
    }

    private func releaseSignaling() {
        guard lifecycle.takeSignalingStart() else { return }
        startupTimeout?.cancel(); startupTimeout = nil
        let continuation = pending; pending = nil
        continuation?.resume()
    }

    func didConnect(_ id: UUID) {
        guard lifecycle.owns(id), !connected else { return }
        connected = true
        provider.reportOutgoingCall(with: id, connectedAt: Date())
    }

    func requestMute(_ value: Bool) {
        guard let id = lifecycle.id else { return }
        controller.request(CXTransaction(action: CXSetMutedCallAction(call: id, muted: value))) { [weak self] error in
            if error != nil { Task { @MainActor in self?.onFailure?() } }
        }
    }

    func requestEnd() {
        guard let id = lifecycle.id, !endRequested else { return }
        endRequested = true
        controller.request(CXTransaction(action: CXEndCallAction(call: id))) { [weak self] error in
            guard error != nil else { return }
            Task { @MainActor in
                guard let self = self, self.lifecycle.owns(id) else { return }
                self.finish(reason: .failed); self.onEnd?()
            }
        }
    }

    func finish(reason: CXCallEndedReason = .remoteEnded, reportEnd: Bool = true) {
        guard let id = lifecycle.id else { return }
        lifecycle.end(); startupTimeout?.cancel(); startupTimeout = nil
        let continuation = pending; pending = nil
        continuation?.resume(throwing: VoiceError.message("השיחה לא אושרה על ידי האייפון או הסתיימה לפני החיבור."))
        RTCAudioSession.sharedInstance().isAudioEnabled = false
        if reportEnd { provider.reportCall(with: id, endedAt: Date(), reason: reason) }
        interrupted = false; connected = false
        UIDevice.current.isProximityMonitoringEnabled = false
    }

    func selectRoute(_ id: String) throws {
        guard lifecycle.id != nil else { return }
        let rtc = RTCAudioSession.sharedInstance()
        rtc.lockForConfiguration(); defer { rtc.unlockForConfiguration() }
        preferSpeaker = id == "speaker"
        if id == "speaker" {
            if let mic = rtc.session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
                try rtc.setPreferredInput(mic)
            }
            try rtc.overrideOutputAudioPort(.speaker)
        } else {
            try rtc.overrideOutputAudioPort(.none)
            let input = rtc.session.availableInputs?.first { id == "receiver" ? $0.portType == .builtInMic : $0.uid == id }
            guard let input = input else { throw VoiceError.message("התקן השמע אינו זמין כרגע.") }
            try rtc.setPreferredInput(input)
        }
        refreshRoute()
    }

    private func refreshRoute() {
        let audio = AVAudioSession.sharedInstance()
        let outputs = audio.currentRoute.outputs
        speaker = outputs.contains { $0.portType == .builtInSpeaker }
        let receiver = outputs.contains { $0.portType == .builtInReceiver }
        outputName = speaker ? "רמקול" : receiver ? "אוזניית הטלפון" : outputs.first?.portName ?? "שמע"
        routes = (audio.availableInputs ?? []).filter { $0.portType != .builtInMic }.map { AudioRoute(id: $0.uid, name: $0.portName) }
        UIDevice.current.isProximityMonitoringEnabled = lifecycle.id != nil && receiver
    }

    func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        guard lifecycle.accept(action.callUUID) else { action.fail(); return }
        do {
            try configureAudio()
            let update = CXCallUpdate()
            update.localizedCallerName = "הסוכן בבית"; update.hasVideo = false
            update.supportsHolding = false; update.supportsGrouping = false
            update.supportsUngrouping = false; update.supportsDTMF = false
            provider.reportCall(with: action.callUUID, updated: update)
            provider.reportOutgoingCall(with: action.callUUID, startedConnectingAt: Date())
            action.fulfill(); releaseSignaling()
        } catch { action.fail(); finish(reason: .failed) }
    }
    private func restoreBuiltInRoute() {
        guard lifecycle.id != nil, lifecycle.audioActive else { return }
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        guard !outputs.isEmpty, outputs.allSatisfy({ [.builtInReceiver, .builtInSpeaker].contains($0.portType) }) else { return }
        do { try selectRoute(preferSpeaker ? "speaker" : "receiver") }
        catch { onFailure?() }
    }

    nonisolated func audioSessionDidStartPlayOrRecord(_ session: RTCAudioSession) {
        // The audio unit may finish configuring AFTER didActivate. Reapply the
        // user's built-in route then, so its initialization cannot undo Speaker.
        Task { @MainActor [weak self] in self?.restoreBuiltInRoute() }
    }

    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        let rtc = RTCAudioSession.sharedInstance()
        if !activationForwarded { rtc.audioSessionDidActivate(audioSession); activationForwarded = true }
        guard lifecycle.id != nil else { rtc.isAudioEnabled = false; return }
        lifecycle.activate(); interrupted = false; rtc.isAudioEnabled = true
        // Default to speaker only for a built-in route; preserve an attached headset.
        restoreBuiltInRoute()
        refreshRoute(); releaseSignaling()
    }
    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        let rtc = RTCAudioSession.sharedInstance()
        rtc.isAudioEnabled = false
        if activationForwarded { rtc.audioSessionDidDeactivate(audioSession); activationForwarded = false }
        lifecycle.deactivate()
        if lifecycle.id != nil { interrupted = true }
    }
    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        guard lifecycle.owns(action.callUUID) else { action.fail(); return }
        // Invalidate pending Start before the model's async exact-call reconciliation.
        finish(reportEnd: false); action.fulfill(); onEnd?()
    }
    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        guard lifecycle.owns(action.callUUID) else { action.fail(); return }
        onMute?(action.isMuted); action.fulfill()
    }
    func providerDidReset(_ provider: CXProvider) {
        guard lifecycle.id != nil else { return }
        finish(reason: .failed); onEnd?()
    }
    func provider(_ provider: CXProvider, timedOutPerforming action: CXAction) {
        guard let callAction = action as? CXCallAction, lifecycle.owns(callAction.callUUID) else { return }
        finish(reason: .failed); onEnd?()
    }
}
