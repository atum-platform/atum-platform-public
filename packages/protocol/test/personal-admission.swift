import Foundation

// Compile with the existing Mobile readers. A phone never decodes a Mac grant.
@main
enum PersonalAdmissionCompatibility {
    static func main() throws {
        func bytes(_ path: String) throws -> Data {
            try Data(contentsOf: URL(fileURLWithPath: "spec/" + path))
        }
        for suffix in ["", ".v25"] {
            let data = try bytes("agent-home/v2.5/fixtures/owner.placement.snapshot\(suffix).json")
            _ = try NativeAPI.decode(AgentHomeSnapshot.self, from: data)
        }
        let me = try bytes("mobile-native-api/v1.6/fixtures/me/native.header-present-enabled-entitled.accept.json")
        let legacy = try MobileWorkNativeMeResponse.decode(me)
        precondition(legacy.capabilities?.account.workRelay?.entitled == true)
        for name in ["native.wrong-contract-version", "native.leaked-company-work"] {
            let data = try bytes("mobile-native-api/v1.6/fixtures/me/\(name).reject.json")
            precondition((try? MobileWorkNativeMeResponse.decode(data)) == nil)
        }
        for name in ["host", "old-host", "unknown-host", "launch", "document", "publish", "admit"] {
            let data = try bytes("personal-admission/v1/fixtures/\(name).json")
            precondition((try? NativeAPI.decode(AgentHomeSnapshot.self, from: data)) == nil)
            precondition((try? NativeAPI.decode(MobileWorkRelayCapability.self, from: data)) == nil)
        }
        print("Mobile placement and Work capability compatibility passed")
    }
}
