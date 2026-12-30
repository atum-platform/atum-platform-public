#!/usr/bin/env swift
import Foundation

typealias JSONObject = [String: Any]

enum ValidationError: Error, CustomStringConvertible {
    case invalid(String)
    var description: String { if case .invalid(let message) = self { return message }; return "invalid" }
}

func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw ValidationError.invalid(message) }
}
func object(_ value: Any?, _ label: String) throws -> JSONObject {
    guard let result = value as? JSONObject else { throw ValidationError.invalid("\(label) must be an object") }
    return result
}
func strings(_ value: Any?, _ label: String) throws -> [String] {
    guard let result = value as? [String] else { throw ValidationError.invalid("\(label) must contain strings") }
    return result
}
func integer(_ value: Any?) -> Int? { (value as? NSNumber)?.intValue }
func sha256File(_ path: String) throws -> String {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
    process.arguments = ["-a", "256", path]
    process.standardOutput = pipe
    process.standardError = FileHandle.standardError
    try process.run()
    process.waitUntilExit()
    try require(process.terminationStatus == 0, "shasum failed")
    let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    guard let digest = output.split(whereSeparator: { $0 == " " || $0 == "\t" }).first else {
        throw ValidationError.invalid("shasum returned no digest")
    }
    return String(digest)
}
func isSHA256(_ value: Any?) -> Bool {
    guard let string = value as? String, string.count == 64 else { return false }
    return string.allSatisfy { $0.isNumber || ("a"..."f").contains(String($0)) }
}
func instant(_ value: Any?) -> TimeInterval? {
    guard let string = value as? String else { return nil }
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.date(from: string)?.timeIntervalSince1970
}
func expand(_ value: JSONObject, _ field: String) throws -> String {
    if let string = value[field] as? String { return string }
    let repeatValue = try object(value["\(field)_repeat"], "\(field)_repeat")
    guard let text = repeatValue["text"] as? String, let count = integer(repeatValue["count"]), count >= 0 else {
        throw ValidationError.invalid("\(field)_repeat is invalid")
    }
    return String(repeating: text, count: count)
}
func scalarCount(_ value: String) -> Int { value.unicodeScalars.count }
func byteCount(_ value: String) -> Int { value.lengthOfBytes(using: .utf8) }

do {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    let contractURL = root.appendingPathComponent("contract-amendment.json")
    let pinURL = root.appendingPathComponent("PINNED-SHA256")
    let data = try Data(contentsOf: contractURL)
    let expectedHash = try String(contentsOf: pinURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    let actualHash = try sha256File(contractURL.path)
    try require(actualHash == expectedHash, "contract hash mismatch: \(actualHash)")
    let contract = try object(JSONSerialization.jsonObject(with: data), "contract")
    try require(contract["profile"] as? String == "atum.audience-one/2", "unexpected profile")
    let amends = try object(contract["amends"], "amends")
    try require(amends["profile"] as? String == "atum.audience-one/1", "v2 must amend v1")
    try require(amends["sha256"] as? String == "1ad14c470aa6946db95cb324d012e56ecaba7066518086d8fa46f96dff47f6b9",
                "v1 base pin changed")

    let milestones = try object(contract["milestones"], "milestones")
    let personal = try object(milestones["personal_mac_functional"], "personal_mac_functional")
    let distribution = try object(milestones["distribution_ready_future"], "distribution_ready_future")
    try require(personal["owner"] as? String == "Minh", "personal Mac milestone owner changed")
    let personalNotRequired = try strings(personal["not_required"], "personal.not_required")
    try require(personalNotRequired.contains("Apple notarization or stapling"), "notarization must remain deferred")
    try require(distribution["blocks_personal_mac_functional"] as? Bool == false
                && distribution["blocks_general_distribution"] as? Bool == true, "distribution gate boundary changed")

    let ownership = try object(contract["ownership"], "ownership")
    for lane in ["F1", "R1", "R2", "R3", "P5R", "O1", "I1"] {
        let laneOwnership = try strings(ownership[lane], "ownership.\(lane)")
        try require(!laneOwnership.isEmpty, "missing \(lane) ownership")
    }
    let authority = try object(contract["execution_authority"], "execution_authority")
    let executorKinds = try strings(authority["executor_kinds"], "executor_kinds")
    try require(executorKinds == ["provider", "device"], "executor kinds or server ordering changed")
    let forbiddenClientFields = try strings(authority["forbidden_client_fields"], "forbidden_client_fields")
    for field in ["owner_id", "executor_kind", "app_version_id", "installation_id", "scope_fingerprint"] {
        try require(forbiddenClientFields.contains(field), "missing forbidden client field \(field)")
    }

    let provider = try object(contract["provider_transport"], "provider_transport")
    try require(provider["method"] as? String == "POST" && provider["path"] as? String == "/api/atum/actions/execute",
                "provider endpoint changed")
    let providerHeaders = try object(provider["headers"], "provider headers")
    try require(providerHeaders["Idempotency-Key"] as? String == "immutable execution_id",
                "provider idempotency authority changed")
    let device = try object(contract["device_transport"], "device_transport")
    let claimedExecutionRequired = try strings(device["claimed_execution_required"], "claimed_execution_required")
    try require(claimedExecutionRequired.contains("execution_request"), "device claim must carry full execution request")
    try require(claimedExecutionRequired.contains("scope_fingerprint"),
                "device claim must carry approved scope fingerprint")
    for field in ["execution_request_key_id", "execution_request_signature"] {
        try require(claimedExecutionRequired.contains(field), "device claim must carry \(field)")
    }

    let bounds = try object(contract["bounds"], "bounds")
    let requestBounds = try object(bounds["request_text"], "request_text bounds")
    let localeBounds = try object(bounds["locale"], "locale bounds")
    let contextBounds = try object(bounds["bounded_turn_context"], "context bounds")
    let memoryBounds = try object(bounds["owner_memory"], "memory bounds")
    try require(integer(requestBounds["unicode_scalars_max"]) == 20_000
                && integer(requestBounds["utf8_bytes_max"]) == 80_000, "request bounds changed")
    try require(integer(localeBounds["unicode_scalars_max"]) == 35
                && integer(localeBounds["utf8_bytes_max"]) == 140, "locale bounds changed")
    try require(integer(contextBounds["items_max"]) == 20 && integer(memoryBounds["items_max"]) == 50,
                "collection bounds changed")

    let projection = try object(contract["browser_projection"], "browser_projection")
    let browserRoutes = try object(projection["routes"], "browser routes")
    try require(browserRoutes["discovery"] as? String == "GET /api/conversations/{conversation_id}/actions",
                "discovery route changed")
    try require(browserRoutes["detail"] as? String == "GET /api/actions/{proposal_id}"
                && browserRoutes["decision"] as? String == "POST /api/actions/{proposal_id}/decision"
                && browserRoutes["completions"] as? String == "GET /api/actions/completions"
                && browserRoutes["completion_viewed"] as? String == "POST /api/actions/{execution_id}/viewed"
                && browserRoutes["devices"] as? String == "GET /api/devices", "browser route set changed")
    let projectionRequired = try strings(projection["action_projection_required"], "action_projection_required")
    let additionalProjectionRequired = try strings(projection["additional_action_projection_required"],
                                                   "additional_action_projection_required")
    for field in ["proposal_id", "source_message_id", "app_name", "confirmation_tier", "progress",
                  "failure_message_id", "reconciliation_deadline"] {
        try require(projectionRequired.contains(field), "projection field missing: \(field)")
    }
    let replay = try object(contract["replay_and_versioning"], "replay_and_versioning")
    let journalIdentity = try strings(replay["journal_identity"], "journal_identity")
    try require(journalIdentity == ["execution_id", "proposal_id", "request_fingerprint", "scope_fingerprint"],
                "journal identity changed")
    try require((replay["no_wedge_rule"] as? String ?? "").contains("cannot leave a queued execution"),
                "version wedge rule missing")

    func vectorIssues(kind: String, value: JSONObject) throws -> Set<String> {
        var issues = Set<String>()
        if kind == "forbidden_client_field" {
            if !Set(value.keys).isDisjoint(with: Set(forbiddenClientFields)) { issues.insert("forbidden_client_field") }
            return issues
        }
        if kind == "authority" {
            let approved = instant(value["approved_at"])
            let scopeExpiry = instant(value["scope_expires_at"])
            let proposalExpiry = instant(value["proposal_expires_at"])
            let policyExpiry = instant(value["policy_expires_at"])
            let validTimes = approved != nil && scopeExpiry != nil && proposalExpiry != nil && policyExpiry != nil
            let validWindow = validTimes && approved! < scopeExpiry! && scopeExpiry! - approved! <= 86_400
                && scopeExpiry! <= proposalExpiry! && scopeExpiry! <= policyExpiry!
            if !executorKinds.contains(value["executor_kind"] as? String ?? "")
                || integer(value["max_executions"]) != 1 || !isSHA256(value["request_fingerprint"])
                || !isSHA256(value["scope_fingerprint"]) || !validWindow { issues.insert("scope_authority") }
            return issues
        }
        if kind == "bounds" {
            let requestText = try expand(value, "request_text")
            let locale = try expand(value, "locale")
            let context = try strings(value["bounded_turn_context"], "bounded_turn_context")
            let memory = try strings(value["owner_memory"], "owner_memory")
            let invalidContext = context.contains { scalarCount($0) < 1
                || scalarCount($0) > integer(contextBounds["item_unicode_scalars_max"])!
                || byteCount($0) > integer(contextBounds["item_utf8_bytes_max"])! }
            let invalidMemory = memory.contains { scalarCount($0) < 1
                || scalarCount($0) > integer(memoryBounds["content_unicode_scalars_max"])!
                || byteCount($0) > integer(memoryBounds["content_utf8_bytes_max"])! }
            if scalarCount(requestText) < 1 || scalarCount(requestText) > integer(requestBounds["unicode_scalars_max"])!
                || byteCount(requestText) > integer(requestBounds["utf8_bytes_max"])!
                || scalarCount(locale) < integer(localeBounds["unicode_scalars_min"])!
                || scalarCount(locale) > integer(localeBounds["unicode_scalars_max"])!
                || byteCount(locale) > integer(localeBounds["utf8_bytes_max"])!
                || context.count > integer(contextBounds["items_max"])! || invalidContext
                || memory.count > integer(memoryBounds["items_max"])! || invalidMemory { issues.insert("bounds") }
            return issues
        }
        if kind == "replay" {
            let stored = try strings(value["stored"], "stored replay identity")
            let offered = try strings(value["offered"], "offered replay identity")
            if stored.count != 4 || offered.count != 4 || stored != offered { issues.insert("idempotency_conflict") }
            return issues
        }
        if kind == "projection" {
            if (projectionRequired + additionalProjectionRequired).contains(where: { value[$0] == nil }) {
                issues.insert("missing_projection_field")
            }
            return issues
        }
        issues.insert("unknown_vector_kind")
        return issues
    }

    guard let vectorValues = contract["vectors"] as? [Any] else { throw ValidationError.invalid("vectors must be an array") }
    let vectors = try vectorValues.map { try object($0, "vector") }
    try require(vectors.count == 5, "fixture count must remain 5")
    for vector in vectors {
        let issues = try vectorIssues(kind: vector["kind"] as? String ?? "", value: try object(vector["value"], "vector value"))
        try require(issues.isEmpty, "\(vector["name"] ?? "unknown") failed: \(issues.sorted())")
        print("PASS \(vector["name"] ?? "unknown")")
    }
    guard let negativeValues = contract["negative_vectors"] as? [Any] else {
        throw ValidationError.invalid("negative_vectors must be an array")
    }
    let negatives = try negativeValues.map { try object($0, "negative vector") }
    try require(negatives.count == 7, "rejection fixture count must remain 7")
    for vector in negatives {
        let issues = try vectorIssues(kind: vector["kind"] as? String ?? "", value: try object(vector["value"], "negative value"))
        let rejection = vector["rejection"] as? String ?? ""
        try require(issues.contains(rejection), "\(vector["name"] ?? "unknown") did not produce \(rejection)")
        print("PASS rejects \(vector["name"] ?? "unknown")")
    }
    print("PASS amendment sha256 \(actualHash)")
    print("PASS \(vectors.count) shared vectors and \(negatives.count) rejections (Swift)")
} catch {
    FileHandle.standardError.write(Data("FAIL \(error)\n".utf8))
    exit(1)
}
