// Mutations caught: allowing plain HTTP to remote hosts, URL credentials or queries.
import Foundation
@main
struct HomeVoiceChecks {
    static func main() throws {
        for address in ["https://home.example", "https://home.example:8443", "http://127.0.0.1:8765"] {
            _ = try HomeAddress.validate(address)
        }
        for address in ["http://home.example", "https://user:secret@home.example", "https://home.example?token=secret", "https://home.example/path", "file:///etc/passwd"] {
            do { _ = try HomeAddress.validate(address); fatalError("Unsafe address accepted") }
            catch is VoiceError {}
        }
        // Mutation: dispatching before CallKit acceptance/activation, or again
        // after an interruption, causes an unauthorized/duplicate native call.
        var call = CallLifecycle()
        let id = UUID(), foreign = UUID()
        precondition(call.begin(id))
        precondition(!call.begin(foreign))
        precondition(!call.takeSignalingStart())
        precondition(!call.accept(foreign))
        call.activate()
        precondition(!call.takeSignalingStart())
        precondition(call.accept(id))
        precondition(call.takeSignalingStart())
        call.deactivate(); call.activate()
        precondition(!call.takeSignalingStart(), "Audio reactivation must not redial")
        call.end(); call.activate()
        precondition(!call.takeSignalingStart(), "Late activation must not resurrect End")
        precondition(call.begin(foreign))
        precondition(call.accept(foreign))
        precondition(!call.takeSignalingStart(), "A new call requires a fresh audio activation")
        call.activate()
        precondition(call.takeSignalingStart(), "Accepted Start may proceed after fresh activation")
        call.end()
        precondition(!call.accept(foreign), "A late Start action after End must be refused")
        print("PASS: CallKit acceptance/audio activation fence signaling; interruption never redials")
        print("PASS: home connection accepts HTTPS and rejects remote cleartext/embedded credentials")
    }
}
