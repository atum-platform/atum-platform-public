#!/usr/bin/env swift
import Foundation

typealias JSONObject = [String: Any]

enum ValidationError: Error, CustomStringConvertible {
    case invalid(String)

    var description: String {
        switch self {
        case .invalid(let message): return message
        }
    }
}

func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw ValidationError.invalid(message) }
}

func object(_ value: Any?, _ label: String) throws -> JSONObject {
    guard let value = value as? JSONObject else { throw ValidationError.invalid("\(label) must be an object") }
    return value
}

func strings(_ value: Any?, _ label: String) throws -> [String] {
    guard let value = value as? [String] else { throw ValidationError.invalid("\(label) must contain strings") }
    return value
}

func unique(_ values: [String], _ label: String) throws {
    try require(Set(values).count == values.count, "\(label) must be unique")
}

func placeholders(_ text: String) throws -> [String] {
    let expression = try NSRegularExpression(pattern: #"\{([a-z_]+)\}"#)
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    let values = expression.matches(in: text, range: range).compactMap { match -> String? in
        guard let capture = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[capture])
    }
    return Array(Set(values)).sorted()
}

func sha256(_ path: String) throws -> String {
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

do {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    let contractURL = root.appendingPathComponent("contract.json")
    let pinURL = root.appendingPathComponent("PINNED-SHA256")
    let data = try Data(contentsOf: contractURL)
    let expectedHash = try String(contentsOf: pinURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    let actualHash = try sha256(contractURL.path)
    try require(actualHash == expectedHash, "contract hash mismatch: \(actualHash)")
    let contract = try object(JSONSerialization.jsonObject(with: data), "contract")
    try require(contract["profile"] as? String == "atum.audience-one/1", "unexpected profile")

    let protocolObject = try object(contract["protocol"], "protocol")
    try require(protocolObject["published_action_release"] as? String == "0.7.1", "published release changed")
    try require(protocolObject["next_release"] as? String == "0.7.2", "next release changed")
    try require(protocolObject["compatibility"] as? String == "strictly-additive", "0.7.2 must remain strictly additive")
    try require(protocolObject["published_action_tag"] as? String == "atum-protocol-v0.7.1", "published tag changed")
    try require(protocolObject["published_action_sha256"] as? String == "f7e4b2037b88abad9f602e02c4e43080414958ce72bbcb16e107d91f2edd7887",
                "published 0.7.1 baseline pin changed")

    guard let allocationValues = contract["migration_allocations"] as? [Any] else {
        throw ValidationError.invalid("migration_allocations must be an array")
    }
    let allocations = try allocationValues.map { try object($0, "migration allocation") }
    try require(allocations.compactMap { $0["number"] as? String } == ["0029", "0030"], "migration allocation order changed")
    try require(allocations.allSatisfy { $0["owner"] as? String == "P1" }, "P1 must own 0029 and 0030")

    let requiredRouteIDs: Set<String> = [
        "pairing.request", "pairing.exchange", "device.heartbeat", "execution.claim",
        "execution.renew", "execution.progress", "execution.settle", "device.revoke",
    ]
    let authContexts = try object(contract["auth_contexts"], "auth_contexts")
    guard let routeValues = contract["routes"] as? [Any] else { throw ValidationError.invalid("routes must be an array") }
    let routes = try routeValues.map { try object($0, "route") }
    let routeIDs = routes.compactMap { $0["id"] as? String }
    try unique(routeIDs, "route ids")
    try require(requiredRouteIDs.isSubset(of: Set(routeIDs)), "required route missing")
    for route in routes {
        let routeID = route["id"] as? String ?? "unknown"
        try require(route["owner"] as? String == "P1", "route \(routeID) must be P1-owned")
        let auth = route["auth"] as? String ?? ""
        try require(authContexts[auth] != nil, "route \(routeID) has unknown auth context")
        try require((route["path"] as? String ?? "").hasPrefix("/api/"), "route \(routeID) must be route-owned")
    }
    try require((authContexts["owner_session_path"] as? String ?? "").contains("validates CSRF"),
                "device revoke auth must validate CSRF")

    let dtos = try object(contract["dtos"], "dtos")
    let requiredDTOs: Set<String> = [
        "PairingRequest", "PairingOffer", "PairingExchange", "PairingGrant", "Heartbeat", "HeartbeatAck",
        "Claim", "ClaimResult", "Renew", "LeaseAck", "Progress", "ProgressAck", "Settle", "SettlementAck",
        "Revoke", "RevocationAck",
    ]
    try require(requiredDTOs.isSubset(of: Set(dtos.keys)), "required DTO missing")
    let revokeShape = try object(dtos["Revoke"], "dto Revoke")
    let revokeForbidden = try strings(revokeShape["forbidden"], "Revoke.forbidden")
    try require(revokeForbidden.contains("installation_id"),
                "Revoke must forbid body-selected installation_id")

    let enums = try object(contract["enums"], "enums")
    let enumBindings: [String: [String: String]] = [
        "Heartbeat": ["presence": "presence"],
        "HeartbeatAck": ["credential_state": "credential_state"],
        "ClaimResult": ["result": "claim_result"],
        "Progress": ["state": "progress_state"],
        "ProgressAck": ["authoritative_state": "execution_state"],
        "Settle": ["outcome": "settlement_outcome"],
        "SettlementAck": ["authoritative_state": "execution_state"],
        "RevocationAck": ["state": "installation_state"],
    ]

    func vectorIssues(dtoName: String, value: JSONObject) throws -> Set<String> {
        let shape = try object(dtos[dtoName], "dto \(dtoName)")
        let required = try strings(shape["required"], "\(dtoName).required")
        let optional = try strings(shape["optional"], "\(dtoName).optional")
        let forbidden = try strings(shape["forbidden"] ?? [], "\(dtoName).forbidden")
        let allowed = Set(required + optional)
        var issues = Set<String>()
        if value["profile"] as? String != contract["profile"] as? String { issues.insert("wrong_profile") }
        if !Set(required).isSubset(of: Set(value.keys)) { issues.insert("missing_required") }
        if !Set(value.keys).isSubset(of: allowed) { issues.insert("undeclared_field") }
        if !Set(forbidden).isDisjoint(with: Set(value.keys)) { issues.insert("forbidden_field") }
        for (field, enumName) in enumBindings[dtoName] ?? [:] where value[field] != nil {
            let allowedValues = try strings(enums[enumName], "enums.\(enumName)")
            if !allowedValues.contains(String(describing: value[field]!)) { issues.insert("invalid_enum") }
        }
        return issues
    }

    guard let vectorValues = contract["vectors"] as? [Any] else { throw ValidationError.invalid("vectors must be an array") }
    let vectors = try vectorValues.map { try object($0, "vector") }
    try require(vectors.count == 18, "fixture count must remain 18")
    let vectorNames = vectors.compactMap { $0["name"] as? String }
    try unique(vectorNames, "vector names")
    for vector in vectors {
        let name = vector["name"] as? String ?? "unknown"
        let dtoName = vector["dto"] as? String ?? ""
        let value = try object(vector["value"], "vector \(name) value")
        let issues = try vectorIssues(dtoName: dtoName, value: value)
        try require(issues.isEmpty, "\(name) failed: \(issues.sorted())")
        print("PASS \(name)")
    }

    guard let negativeValues = contract["negative_vectors"] as? [Any] else {
        throw ValidationError.invalid("negative_vectors must be an array")
    }
    let negativeVectors = try negativeValues.map { try object($0, "negative vector") }
    try require(negativeVectors.count == 8, "rejection fixture count must remain 8")
    try unique(negativeVectors.compactMap { $0["name"] as? String }, "negative vector names")
    for vector in negativeVectors {
        let name = vector["name"] as? String ?? "unknown"
        let issues = try vectorIssues(
            dtoName: vector["dto"] as? String ?? "",
            value: try object(vector["value"], "negative vector value")
        )
        let expected = vector["rejection"] as? String ?? ""
        try require(issues.contains(expected), "\(name) did not produce \(expected): \(issues.sorted())")
        print("PASS rejects \(name)")
    }

    guard let errorValues = contract["errors"] as? [Any] else { throw ValidationError.invalid("errors must be an array") }
    let errors = try errorValues.map { try object($0, "error") }
    try unique(errors.compactMap { $0["code"] as? String }, "error codes")
    for error in errors where error["requires_retry_after"] as? Bool == true {
        try require(error["retryable"] as? Bool == true, "retry guidance is inconsistent")
    }

    guard let copyValues = contract["copy"] as? [Any] else { throw ValidationError.invalid("copy must be an array") }
    let copyEntries = try copyValues.map { try object($0, "copy entry") }
    let copyKeys = copyEntries.compactMap { $0["key"] as? String }
    try unique(copyKeys, "copy keys")
    for key in [
        "routing.machine", "routing.unpaired", "routing.offline", "proposal.expired", "proposal.cancelled",
        "proposal.decision_failed", "execution.revoked", "failure.owner_message", "completion.badge",
        "device.stale", "pairing.browser_code", "companion.transport_offline", "companion.integrity_failure",
        "companion.unpaired",
    ] {
        try require(copyKeys.contains(key), "required copy key missing: \(key)")
    }
    let copyParameters = try object(contract["copy_parameters"], "copy_parameters")
    for entry in copyEntries {
        let vi = (entry["vi"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let en = (entry["en"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        try require(!vi.isEmpty && !en.isEmpty,
                    "copy must be bilingual")
        let declared = try strings(entry["parameters"], "copy parameters").sorted()
        let foundPlaceholders = try placeholders("\(vi) \(en)")
        try require(declared == foundPlaceholders, "copy parameter declaration drift")
        try require(Set(declared).isSubset(of: Set(copyParameters.keys)), "copy uses unknown parameter")
    }

    guard let matrixValues = contract["state_matrix"] as? [Any] else {
        throw ValidationError.invalid("state_matrix must be an array")
    }
    let matrix = try matrixValues.map { try object($0, "state matrix row") }
    try unique(matrix.map { "\($0["surface"] ?? ""):\($0["state"] ?? "")" }, "state matrix rows")
    for row in matrix {
        try require(copyKeys.contains(row["copy_key"] as? String ?? ""), "state matrix has unknown copy key")
        for field in ["placement", "primary_action", "persistence", "timeout", "announcement", "voice"] {
            try require(!(row[field] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                        "state matrix misses \(field)")
        }
    }
    let matrixStates = Set(matrix.compactMap { $0["state"] as? String })
    for requiredState in [
        "proposed", "expired", "cancelled", "decision_failed", "execution_revoked", "device_stale",
        "device_offline", "pairing_success", "pairing_failed", "companion_transport_offline", "companion_unpaired",
    ] {
        try require(matrixStates.contains(requiredState), "required state matrix row missing: \(requiredState)")
    }

    let transitions = try object(contract["transitions"], "transitions")
    for (transitionName, enumName) in [
        "pairing": "pairing_state", "proposal": "proposal_state",
        "installation": "installation_state", "execution": "execution_state",
    ] {
        let allowedStates = Set(try strings(enums[enumName], "enums.\(enumName)"))
        for transition in try strings(transitions[transitionName], "transitions.\(transitionName)") {
            let parts = transition.components(separatedBy: "->")
            try require(parts.count == 2 && parts.allSatisfy { allowedStates.contains($0) },
                        "invalid \(transitionName) transition: \(transition)")
        }
    }
    let executionTransitions = try strings(transitions["execution"], "transitions.execution")
    for terminal in ["partial", "succeeded", "failed", "cancelled", "interrupted", "revoked"] {
        try require(!executionTransitions.contains(where: { $0.hasPrefix("\(terminal)->") }),
                    "terminal execution state has outgoing transition: \(terminal)")
    }
    let stateProjections = try object(contract["state_projections"], "state_projections")
    for projection in ["execution.revoked", "progress.partial", "pairing.exchanged"] {
        try require(!(stateProjections[projection] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    "missing state projection: \(projection)")
    }
    let transportRules = try strings(contract["transport_rules"], "transport_rules")
    try require(transportRules.contains(where: { $0.contains("only Settle.outcome partial") }),
                "partial progress/receipt distinction is missing")

    let viewModels = try object(contract["view_models"], "view_models")
    for surface in ["browser", "companion"] {
        guard let modelValues = viewModels[surface] as? [Any] else {
            throw ValidationError.invalid("view_models.\(surface) must be an array")
        }
        let models = try modelValues.map { try object($0, "\(surface) view model") }
        try unique(models.compactMap { $0["name"] as? String }, "\(surface) view-model names")
    }

    let serialized = String(decoding: data, as: UTF8.self)
    for phrase in ["platform_service_credential", "auth.users.id"] {
        try require(!serialized.contains(phrase), "forbidden authority phrase present: \(phrase)")
    }
    guard let settle = vectors.first(where: { $0["dto"] as? String == "Settle" }),
          let settleValue = settle["value"] as? JSONObject,
          let refs = settleValue["resource_refs"] else {
        throw ValidationError.invalid("settlement vector missing")
    }
    let refsData = try JSONSerialization.data(withJSONObject: refs)
    try require(!String(decoding: refsData, as: UTF8.self).contains("\"url\""), "resource refs must be URL-free")

    print("PASS contract sha256 \(actualHash)")
    print("PASS \(vectors.count) shared vectors and \(negativeVectors.count) rejections (Swift)")
} catch {
    fputs("FAIL \(error)\n", stderr)
    exit(1)
}
