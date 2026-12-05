import Foundation
@main
struct FileConsentChecks {
    static func main() {
        let epoch = UUID(), replacementEpoch = UUID(), now = ProcessInfo.processInfo.systemUptime
        var consent = FileConsent()
        // Replayed realistic expiry state, with the actual monotonic clock:
        // A's deadline has passed, B replaces it, then A's queued button fires.
        precondition(consent.issue(id:"A",epoch:epoch,deadline:now-1))
        precondition(consent.take(id:"A",epoch:epoch,now:now,confirmed:false) == .expired)
        precondition(consent.issue(id:"B",epoch:epoch,deadline:now+60))
        precondition(consent.take(id:"A",epoch:epoch,now:now,confirmed:true) == .foreign)
        precondition(consent.take(id:"A",epoch:epoch,now:now,confirmed:false) == .foreign)
        precondition(consent.take(id:"B",epoch:replacementEpoch,now:now,confirmed:true) == .foreign)
        precondition(consent.take(id:"B",epoch:epoch,now:now,confirmed:true) == .confirmed)
        precondition(consent.take(id:"B",epoch:epoch,now:now,confirmed:true) == .foreign)
        precondition(consent.issue(id:"C",epoch:epoch,deadline:now+60));consent.reset()
        precondition(consent.take(id:"C",epoch:epoch,now:now,confirmed:true) == .foreign)
        print("PASS: expired A/replaced B/stale A button or timer cannot consume B; epoch change and replay refuse")
    }
}
