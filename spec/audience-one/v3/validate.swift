#!/usr/bin/env swift
import Foundation
import CoreFoundation

typealias JSONObject = [String: Any]

enum ValidationError: Error, CustomStringConvertible {
    case invalid(String)
    var description: String {
        if case .invalid(let message) = self { return message }
        return "invalid"
    }
}

func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw ValidationError.invalid(message) }
}

func object(_ value: Any?, _ label: String) throws -> JSONObject {
    guard let result = value as? JSONObject else {
        throw ValidationError.invalid("\(label) must be an object")
    }
    return result
}

func array(_ value: Any?, _ label: String) throws -> [Any] {
    guard let result = value as? [Any] else {
        throw ValidationError.invalid("\(label) must be an array")
    }
    return result
}

func strings(_ value: Any?, _ label: String) throws -> [String] {
    let result = try array(value, label)
    guard result.allSatisfy({ $0 is String }) else {
        throw ValidationError.invalid("\(label) must contain strings")
    }
    return result as! [String]
}

func boolean(_ value: Any?) -> Bool? {
    guard let number = value as? NSNumber,
          CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
    return number.boolValue
}

let maximumSafeInteger = 9_007_199_254_740_991.0

func integer(_ value: Any?) -> Int64? {
    guard let number = value as? NSNumber,
          CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
    let candidate = number.doubleValue
    guard candidate.isFinite, candidate.rounded(.towardZero) == candidate,
          abs(candidate) <= maximumSafeInteger else { return nil }
    return Int64(candidate)
}

func matchesWhole(_ pattern: String, _ value: String) -> Bool {
    guard let regex = try? NSRegularExpression(pattern: pattern),
          let match = regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) else {
        return false
    }
    return match.range == NSRange(value.startIndex..., in: value)
}

func sha256(_ data: Data) throws -> String {
    let process = Process()
    let input = Pipe()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
    process.arguments = ["-a", "256"]
    process.standardInput = input
    process.standardOutput = output
    process.standardError = FileHandle.standardError
    try process.run()
    input.fileHandleForWriting.write(data)
    try input.fileHandleForWriting.close()
    process.waitUntilExit()
    try require(process.terminationStatus == 0, "shasum failed")
    let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    guard let digest = text.split(whereSeparator: { $0 == " " || $0 == "\t" }).first else {
        throw ValidationError.invalid("shasum returned no digest")
    }
    return String(digest)
}

// JSONSerialization silently chooses one value for duplicate keys. Scan the raw
// frame first so escaped spellings of the same key are rejected as duplicates too.
struct StrictJSONScanner {
    let bytes: [UInt8]
    var offset = 0

    mutating func scan() throws {
        try require(!bytes.starts(with: [0xef, 0xbb, 0xbf]), "UTF-8 BOM is forbidden")
        skipWhitespace()
        try scanValue()
        skipWhitespace()
        try require(offset == bytes.count, "trailing data after JSON value")
    }

    mutating func scanValue() throws {
        skipWhitespace()
        guard offset < bytes.count else { throw ValidationError.invalid("truncated JSON") }
        switch bytes[offset] {
        case 0x7b: try scanObject()
        case 0x5b: try scanArray()
        case 0x22: _ = try scanString()
        case 0x74: try scanLiteral("true")
        case 0x66: try scanLiteral("false")
        case 0x6e: try scanLiteral("null")
        case 0x2d, 0x30...0x39: try scanInteger()
        default: throw ValidationError.invalid("invalid JSON token")
        }
    }

    mutating func scanObject() throws {
        offset += 1
        skipWhitespace()
        if consume(0x7d) { return }
        var keys = Set<String>()
        while true {
            let key = try scanString()
            try require(keys.insert(key).inserted, "duplicate JSON key: \(key)")
            skipWhitespace()
            try require(consume(0x3a), "object key missing colon")
            skipWhitespace()
            try scanValue()
            skipWhitespace()
            if consume(0x7d) { return }
            try require(consume(0x2c), "object entries missing comma")
            skipWhitespace()
        }
    }

    mutating func scanArray() throws {
        offset += 1
        skipWhitespace()
        if consume(0x5d) { return }
        while true {
            try scanValue()
            skipWhitespace()
            if consume(0x5d) { return }
            try require(consume(0x2c), "array entries missing comma")
            skipWhitespace()
        }
    }

    mutating func scanString() throws -> String {
        try require(consume(0x22), "expected JSON string")
        let start = offset - 1
        var escaped = false
        while offset < bytes.count {
            let byte = bytes[offset]
            offset += 1
            if escaped {
                if byte == 0x75 {
                    try require(offset + 4 <= bytes.count, "truncated Unicode escape")
                    for digit in bytes[offset..<(offset + 4)] {
                        try require((0x30...0x39).contains(digit) || (0x41...0x46).contains(digit)
                                    || (0x61...0x66).contains(digit), "invalid Unicode escape")
                    }
                    offset += 4
                } else {
                    try require([0x22, 0x5c, 0x2f, 0x62, 0x66, 0x6e, 0x72, 0x74].contains(byte),
                                "invalid JSON escape")
                }
                escaped = false
            } else if byte == 0x5c {
                escaped = true
            } else if byte == 0x22 {
                let token = Data(bytes[start..<offset])
                guard let decoded = try? JSONSerialization.jsonObject(with: token, options: [.fragmentsAllowed]),
                      let string = decoded as? String else {
                    throw ValidationError.invalid("invalid UTF-8 JSON string")
                }
                return string
            } else {
                try require(byte >= 0x20, "unescaped control in JSON string")
            }
        }
        throw ValidationError.invalid("unterminated JSON string")
    }

    mutating func scanInteger() throws {
        if consume(0x2d) { try require(offset < bytes.count, "truncated JSON number") }
        if consume(0x30) {
            if offset < bytes.count { try require(!(0x30...0x39).contains(bytes[offset]), "leading zero in JSON number") }
        } else {
            try require(offset < bytes.count && (0x31...0x39).contains(bytes[offset]), "invalid JSON integer")
            offset += 1
            while offset < bytes.count && (0x30...0x39).contains(bytes[offset]) { offset += 1 }
        }
        if offset < bytes.count {
            try require(bytes[offset] != 0x2e && bytes[offset] != 0x65 && bytes[offset] != 0x45,
                        "only fixed-decimal JSON integers are allowed")
        }
    }

    mutating func scanLiteral(_ literal: String) throws {
        let expected = Array(literal.utf8)
        try require(offset + expected.count <= bytes.count
                    && Array(bytes[offset..<(offset + expected.count)]) == expected, "invalid JSON literal")
        offset += expected.count
    }

    mutating func skipWhitespace() {
        while offset < bytes.count && [0x20, 0x09, 0x0a, 0x0d].contains(bytes[offset]) { offset += 1 }
    }

    mutating func consume(_ byte: UInt8) -> Bool {
        guard offset < bytes.count && bytes[offset] == byte else { return false }
        offset += 1
        return true
    }
}

func parseStrictJSON(_ data: Data) throws -> Any {
    var scanner = StrictJSONScanner(bytes: Array(data))
    try scanner.scan()
    do {
        return try JSONSerialization.jsonObject(with: data)
    } catch {
        throw ValidationError.invalid("invalid UTF-8 JSON")
    }
}

func parseCanonicalFrame(_ data: Data) throws -> Any {
    let parsed = try parseStrictJSON(data)
    let canonical = Data(try canonicalJSON(parsed).utf8)
    try require(canonical == data, "frame is not canonical JSON")
    return parsed
}

func canonicalJSONString(_ value: String) -> String {
    var result = "\""
    for scalar in value.precomposedStringWithCanonicalMapping.unicodeScalars {
        switch scalar.value {
        case 0x08: result += "\\b"
        case 0x09: result += "\\t"
        case 0x0a: result += "\\n"
        case 0x0c: result += "\\f"
        case 0x0d: result += "\\r"
        case 0x22: result += "\\\""
        case 0x5c: result += "\\\\"
        case 0x00...0x1f: result += String(format: "\\u%04x", scalar.value)
        default: result.unicodeScalars.append(scalar)
        }
    }
    return result + "\""
}

func canonicalJSON(_ value: Any) throws -> String {
    if value is NSNull { return "null" }
    if let bool = boolean(value) { return bool ? "true" : "false" }
    if let string = value as? String { return canonicalJSONString(string) }
    if let number = integer(value) { return String(number) }
    if let values = value as? [Any] {
        return "[" + (try values.map(canonicalJSON)).joined(separator: ",") + "]"
    }
    if let values = value as? JSONObject {
        var normalized: [String: Any] = [:]
        for (key, nested) in values {
            let canonicalKey = key.precomposedStringWithCanonicalMapping
            try require(normalized[canonicalKey] == nil, "object keys collide after NFC normalization")
            normalized[canonicalKey] = nested
        }
        return "{" + (try normalized.keys.sorted().map {
            canonicalJSONString($0) + ":" + (try canonicalJSON(normalized[$0]!))
        }).joined(separator: ",") + "}"
    }
    throw ValidationError.invalid("canonical JSON supports only integers and JSON values")
}

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let contractURL = root.appendingPathComponent("host-fs-contract.json")
let pinURL = root.appendingPathComponent("PINNED-SHA256")
let rawContract = try Data(contentsOf: contractURL)
let contract = try object(JSONSerialization.jsonObject(with: rawContract), "contract")
let wire = try object(contract["wire"], "wire")
let typeSpecs: [String: (direction: String, payload: [String])] = [
    "host.fs.enumerate": ("web_to_native", ["parent_handle", "cursor"]),
    "host.fs.enumerated": ("native_to_web", ["request_id", "parent_handle", "revision", "entries", "next_cursor"]),
    "host.fs.read": ("web_to_native", ["file_handle", "offset_bytes", "length_bytes"]),
    "host.fs.content": ("native_to_web", ["request_id", "file_handle", "offset_bytes", "content_base64", "eof", "revision", "mime_type"]),
    "host.fs.watch": ("web_to_native", ["root_handle", "since_revision"]),
    "host.fs.watching": ("native_to_web", ["request_id", "subscription_id", "revision"]),
    "host.fs.changed": ("native_to_web", ["subscription_id", "revision", "change", "entry", "removed_handle"]),
    "host.fs.unwatch": ("web_to_native", ["subscription_id"]),
    "host.fs.unwatched": ("native_to_web", ["request_id", "subscription_id"]),
    "host.fs.select": ("web_to_native", ["handles"]),
    "host.fs.selected": ("native_to_web", ["request_id", "selection_ref", "entries"]),
    "host.fs.error": ("native_to_web", ["request_id", "code", "retryable"]),
]

let tokenPattern = #"\A[A-Za-z0-9_-]{8,256}\z"#
let handlePattern = #"\Ah_[A-Za-z0-9_-]{8,254}\z"#
let uuidPattern = #"\A[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z"#
let base64Pattern = #"\A(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?\z"#
let timestampPattern = #"\A[0-9]{4}-[0-9]{2}-[0-9]{2}T(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:\.[0-9]+)?(?:Z|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])\z"#
let messageTypePattern = #"\A[a-z][a-z0-9]*(?:\.[a-z][a-z0-9]*)+\z"#
let errorCodes = Set(["invalid_handle", "not_found", "not_readable", "not_directory", "not_file", "tcc_denied",
                      "device_offline", "stale_revision", "payload_too_large", "internal_error"])

func validateToken(_ value: Any?, nullable: Bool = false) throws {
    if nullable && value is NSNull { return }
    guard let token = value as? String, matchesWhole(tokenPattern, token) else {
        throw ValidationError.invalid("invalid opaque token")
    }
}

func validateUUID(_ value: Any?) throws {
    guard let uuid = value as? String, matchesWhole(uuidPattern, uuid) else {
        throw ValidationError.invalid("invalid lowercase non-nil UUID")
    }
}

func validateHandle(_ value: Any?, nullable: Bool = false) throws {
    if nullable && value is NSNull { return }
    guard let handle = value as? String, matchesWhole(handlePattern, handle) else {
        throw ValidationError.invalid("invalid_handle")
    }
}

func validateTimestamp(_ value: Any?) throws {
    guard let timestamp = value as? String, matchesWhole(timestampPattern, timestamp) else {
        throw ValidationError.invalid("invalid RFC 3339 timestamp")
    }
    let dateParts = timestamp.prefix(10).split(separator: "-").compactMap { Int($0) }
    try require(dateParts.count == 3, "invalid RFC 3339 calendar date")
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let components = DateComponents(calendar: calendar, timeZone: calendar.timeZone,
                                    year: dateParts[0], month: dateParts[1], day: dateParts[2])
    guard let calendarDate = calendar.date(from: components) else {
        throw ValidationError.invalid("invalid RFC 3339 calendar date")
    }
    let roundTrip = calendar.dateComponents([.year, .month, .day], from: calendarDate)
    try require(roundTrip.year == dateParts[0] && roundTrip.month == dateParts[1]
                && roundTrip.day == dateParts[2], "invalid RFC 3339 calendar date")
    let base = ISO8601DateFormatter()
    base.formatOptions = [.withInternetDateTime]
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    try require(base.date(from: timestamp) != nil || fractional.date(from: timestamp) != nil,
                "invalid RFC 3339 timestamp")
}

func validateEntry(_ raw: Any?) throws {
    let entry = try object(raw, "entry")
    try require(Set(entry.keys) == Set(["handle", "parent_handle", "name", "kind", "size_bytes", "modified_at", "readable"]),
                "entry fields changed")
    try validateHandle(entry["handle"])
    try validateHandle(entry["parent_handle"], nullable: true)
    guard let name = entry["name"] as? String else { throw ValidationError.invalid("invalid entry name") }
    let forbiddenNameScalar = name.unicodeScalars.contains {
        $0.value <= 0x1f || $0.value == 0x7f || $0.value == 0x2f || $0.value == 0x5c
    }
    try require((1...255).contains(name.unicodeScalars.count) && name != "." && name != ".."
                && !forbiddenNameScalar, "invalid entry name")
    try require(["directory", "file", "symlink"].contains(entry["kind"] as? String ?? ""), "invalid entry kind")
    if !(entry["size_bytes"] is NSNull) {
        guard let size = integer(entry["size_bytes"]), size >= 0 else { throw ValidationError.invalid("invalid entry size") }
    }
    try validateTimestamp(entry["modified_at"])
    try require(boolean(entry["readable"]) != nil, "invalid readable flag")
}

@discardableResult
func validateHostMessage(_ raw: Any?) throws -> JSONObject {
    let message = try object(raw, "message")
    try require(Set(message.keys) == Set(["profile", "message_id", "direction", "type", "payload"]), "message fields changed")
    try require(message["profile"] as? String == "atum.host-fs/1", "unexpected wire profile")
    try validateUUID(message["message_id"])
    guard let type = message["type"] as? String, let spec = typeSpecs[type] else {
        throw ValidationError.invalid("unknown message type")
    }
    try require(message["direction"] as? String == spec.direction, "wrong message direction")
    let payload = try object(message["payload"], "payload")
    try require(Set(payload.keys) == Set(spec.payload), "\(type) payload fields changed")

    switch type {
    case "host.fs.enumerate":
        try validateHandle(payload["parent_handle"], nullable: true)
        try validateToken(payload["cursor"], nullable: true)
    case "host.fs.enumerated":
        try validateUUID(payload["request_id"])
        try validateHandle(payload["parent_handle"], nullable: true)
        try validateToken(payload["revision"])
        let entries = try array(payload["entries"], "entries")
        try require(entries.count <= 1_000, "too many entries")
        for entry in entries { try validateEntry(entry) }
        try validateToken(payload["next_cursor"], nullable: true)
    case "host.fs.read":
        try validateHandle(payload["file_handle"])
        guard let offset = integer(payload["offset_bytes"]), offset >= 0 else { throw ValidationError.invalid("invalid offset") }
        guard let length = integer(payload["length_bytes"]), (1...1_048_576).contains(length) else {
            throw ValidationError.invalid("invalid length")
        }
    case "host.fs.content":
        try validateUUID(payload["request_id"])
        try validateHandle(payload["file_handle"])
        guard let offset = integer(payload["offset_bytes"]), offset >= 0 else { throw ValidationError.invalid("invalid offset") }
        guard let encoded = payload["content_base64"] as? String,
              encoded.utf8.count <= 1_398_104, matchesWhole(base64Pattern, encoded),
              Data(base64Encoded: encoded) != nil else { throw ValidationError.invalid("invalid base64 content") }
        try require(boolean(payload["eof"]) != nil, "invalid eof flag")
        try validateToken(payload["revision"])
        guard let mime = payload["mime_type"] as? String else { throw ValidationError.invalid("invalid MIME type") }
        try require((1...255).contains(mime.unicodeScalars.count), "invalid MIME type")
    case "host.fs.watch":
        try validateHandle(payload["root_handle"], nullable: true)
        try validateToken(payload["since_revision"], nullable: true)
    case "host.fs.watching":
        try validateUUID(payload["request_id"])
        try validateToken(payload["subscription_id"])
        try validateToken(payload["revision"])
    case "host.fs.changed":
        try validateToken(payload["subscription_id"])
        try validateToken(payload["revision"])
        let change = payload["change"] as? String ?? ""
        try require(["created", "updated", "removed", "resync_required"].contains(change), "invalid change")
        if !(payload["entry"] is NSNull) { try validateEntry(payload["entry"]) }
        try validateHandle(payload["removed_handle"], nullable: true)
        if change == "removed" {
            try require(payload["entry"] is NSNull && !(payload["removed_handle"] is NSNull), "invalid removed change")
        } else if change == "created" || change == "updated" {
            try require(!(payload["entry"] is NSNull) && payload["removed_handle"] is NSNull, "invalid entry change")
        } else {
            try require(payload["entry"] is NSNull && payload["removed_handle"] is NSNull, "resync carries authority")
        }
    case "host.fs.unwatch":
        try validateToken(payload["subscription_id"])
    case "host.fs.unwatched":
        try validateUUID(payload["request_id"])
        try validateToken(payload["subscription_id"])
    case "host.fs.select":
        let handles = try strings(payload["handles"], "handles")
        try require(handles.count <= 256 && Set(handles).count == handles.count, "invalid selection")
        for handle in handles { try validateHandle(handle) }
    case "host.fs.selected":
        try validateUUID(payload["request_id"])
        try validateToken(payload["selection_ref"])
        let entries = try array(payload["entries"], "entries")
        try require(entries.count <= 256, "too many entries")
        for entry in entries { try validateEntry(entry) }
    case "host.fs.error":
        try validateUUID(payload["request_id"])
        try require(errorCodes.contains(payload["code"] as? String ?? ""), "invalid error code")
        try require(boolean(payload["retryable"]) != nil, "invalid retryable flag")
    default:
        throw ValidationError.invalid("unknown message type")
    }
    return message
}

// This is intentionally closed. New iframe messages must add an exact schema;
// arbitrary recursively-inspected payloads are not a security boundary.
@discardableResult
func validateAppMessage(_ raw: Any?) throws -> JSONObject {
    let message = try object(raw, "app message")
    try require(Set(message.keys) == Set(["profile", "message_id", "direction", "type", "payload"]), "app message fields changed")
    try require(message["profile"] as? String == "atum.app-iframe/1", "invalid app profile")
    try validateUUID(message["message_id"])
    guard let direction = message["direction"] as? String,
          ["app_to_host", "host_to_app"].contains(direction),
          let type = message["type"] as? String,
          type.unicodeScalars.count <= 100, matchesWhole(messageTypePattern, type) else {
        throw ValidationError.invalid("invalid app envelope")
    }
    let payload = try object(message["payload"], "app payload")
    switch (direction, type) {
    case ("app_to_host", "app.ready"):
        try require(Set(payload.keys) == Set(["height"]), "app.ready payload fields changed")
        guard let height = integer(payload["height"]), (0...10_000).contains(height) else {
            throw ValidationError.invalid("invalid app height")
        }
    case ("host_to_app", "host.appearance"):
        try require(Set(payload.keys) == Set(["theme", "locale"]), "host.appearance payload fields changed")
        try require(["light", "dark"].contains(payload["theme"] as? String ?? ""), "invalid app theme")
        try require(["vi", "en"].contains(payload["locale"] as? String ?? ""), "invalid app locale")
    default:
        throw ValidationError.invalid("unregistered app iframe message")
    }
    return message
}

func workspaceTools(appClaims: [String], pairingState: String) -> [String] {
    var seen = Set<String>()
    var result = appClaims.filter { ($0 == "viewer" || $0 == "files") && seen.insert($0).inserted }
    if pairingState == "paired_online" || pairingState == "paired_offline" { result.append("local_files") }
    return result
}

func nativeResponse() throws -> JSONObject {
    for raw in try array(contract["positive_vectors"], "positive_vectors") {
        let vector = try object(raw, "positive vector")
        if vector["name"] as? String == "enumerated_unicode_native_to_web" {
            return try validateHostMessage(vector["value"])
        }
    }
    throw ValidationError.invalid("native seam response missing")
}

func scalarString(unit: String, count: Int) throws -> String {
    let scalars = Array(unit.unicodeScalars)
    try require(!scalars.isEmpty, "Unicode fixture unit must not be empty")
    var output: [Unicode.Scalar] = []
    output.reserveCapacity(count)
    while output.count < count { output.append(scalars[output.count % scalars.count]) }
    return String(String.UnicodeScalarView(output))
}

func validateUnicodeScalarFixtures() throws {
    let fixtures = try array(contract["unicode_scalar_fixtures"], "unicode_scalar_fixtures")
    let forms = try fixtures.map { try object($0, "Unicode fixture")["form"] as? String ?? "" }
    try require(Set(forms) == Set(["NFC", "NFD", "astral"]), "Unicode fixture forms changed")
    for raw in fixtures {
        let fixture = try object(raw, "Unicode fixture")
        guard let unit = fixture["unit"] as? String,
              let unitScalars = integer(fixture["unit_scalars"]),
              let acceptedLength = integer(fixture["accepted_length"]),
              let rejectedLength = integer(fixture["rejected_length"]) else {
            throw ValidationError.invalid("invalid Unicode fixture")
        }
        try require(unit.unicodeScalars.count == unitScalars && acceptedLength == 255 && rejectedLength == 256,
                    "Unicode scalar fixture lengths changed")
        let base: JSONObject = [
            "handle": "h_RmlsZUhhbmRsZTAx", "parent_handle": NSNull(), "kind": "file", "size_bytes": 0,
            "modified_at": "2026-08-08T12:01:00Z", "readable": true,
        ]
        var accepted = base
        accepted["name"] = try scalarString(unit: unit, count: Int(acceptedLength))
        try validateEntry(accepted)
        var rejected = base
        rejected["name"] = try scalarString(unit: unit, count: Int(rejectedLength))
        var didReject = false
        do { try validateEntry(rejected) } catch { didReject = true }
        try require(didReject, "\(fixture["form"] ?? "unknown") 256-scalar name was accepted")
    }
}

func validateContract() throws {
    let actualHash = try sha256(rawContract)
    let expectedHash = try String(contentsOf: pinURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    try require(actualHash == expectedHash, "contract hash mismatch: \(actualHash)")
    try require(contract["profile"] as? String == "atum.audience-one.host-fs/1"
                && contract["stage"] as? String == "S1a"
                && contract["protocol_release"] as? String == "0.7.4", "unexpected S1a profile or release")
    let canonical = try object(contract["canonical_json"], "canonical_json")
    try require(boolean(canonical["bom_allowed"]) == false
                && boolean(canonical["duplicate_keys_allowed"]) == false
                && canonical["strings"] as? String == "NFC"
                && canonical["unicode_strings"] as? String == "valid Unicode scalar sequences only; unpaired UTF-16 surrogates are forbidden"
                && boolean(canonical["insignificant_whitespace_allowed"]) == false,
                "canonical JSON rules changed")
    let tools = try object(contract["workspace_tools"], "workspace_tools")
    let appTools = try strings(tools["app"], "app tools")
    let hostTools = try strings(tools["host"], "host tools")
    try require(appTools == ["viewer", "files"] && hostTools == ["local_files"], "workspace tool categories changed")
    try require(tools["host_presence_source"] as? String == "device_pairing_state_only"
                && boolean(tools["app_capability_input_can_change_host_tools"]) == false, "HT-1 authority changed")
    let iframe = try object(contract["app_iframe_boundary"], "app_iframe_boundary")
    let allowedHostMessages = try array(iframe["host_fs_message_types_allowed"], "host FS allowed")
    let allowedPathFields = try array(iframe["local_path_fields_allowed"], "path fields allowed")
    try require(allowedHostMessages.isEmpty && allowedPathFields.isEmpty
                && boolean(iframe["host_handles_allowed"]) == false
                && boolean(iframe["drag_transfer_allowed"]) == false, "HT-2 bridge fence changed")
    let expectedTypes = ["host.fs.enumerate", "host.fs.enumerated", "host.fs.read", "host.fs.content", "host.fs.watch",
                         "host.fs.watching", "host.fs.changed", "host.fs.unwatch", "host.fs.unwatched", "host.fs.select",
                         "host.fs.selected", "host.fs.error"]
    let payloadSchemas = try object(wire["payload_schemas"], "payload_schemas")
    let declaredSpecs = try array(wire["message_types"], "message_types").map { try object($0, "message type") }
    let declaredTypes = declaredSpecs.compactMap { $0["type"] as? String }
    try require(declaredTypes == expectedTypes && Set(payloadSchemas.keys) == Set(expectedTypes), "message or payload schema set changed")
    for declared in declaredSpecs {
        guard let type = declared["type"] as? String, let expected = typeSpecs[type] else {
            throw ValidationError.invalid("unknown declared message type")
        }
        let fields = try strings(declared["payload"], "declared payload")
        try require(declared["direction"] as? String == expected.direction && fields == expected.payload,
                    "\(type) declaration changed")
    }
    let declaredErrorCodes = try strings(wire["error_codes"], "error_codes")
    try require(Set(declaredErrorCodes) == errorCodes, "error code set changed")
    try validateUnicodeScalarFixtures()

    let positives = try array(contract["positive_vectors"], "positive_vectors")
    try require(positives.count == 12, "positive fixture count must remain 12")
    for raw in positives {
        let vector = try object(raw, "positive vector")
        if vector["channel"] as? String == "host_fs" { try validateHostMessage(vector["value"]) }
        else { try validateAppMessage(vector["value"]) }
        print("PASS \(vector["name"] ?? "unknown")")
    }
    let ht1Vectors = try array(contract["ht1_vectors"], "ht1_vectors")
    try require(ht1Vectors.count == 4, "HT-1 fixture count must remain 4")
    for raw in ht1Vectors {
        let vector = try object(raw, "HT-1 vector")
        try require(Set(vector.keys) == Set(["name", "app_tools", "pairing_state", "expected_tools"]),
                    "invalid HT-1 vector")
        let claims = try strings(vector["app_tools"], "app_tools")
        let state = vector["pairing_state"] as? String ?? ""
        try require(["unpaired", "paired_online", "paired_offline", "revoked"].contains(state),
                    "invalid HT-1 pairing state")
        let expected = try strings(vector["expected_tools"], "expected_tools")
        let actual = workspaceTools(appClaims: claims, pairingState: state)
        try require(actual == expected, "\(vector["name"] ?? "unknown") derived \(actual) instead of \(expected)")
        print("PASS HT-1 \(vector["name"] ?? "unknown")")
    }
    let negatives = try array(contract["negative_vectors"], "negative_vectors")
    try require(negatives.count == 39, "adversarial fixture count must remain 39")
    for raw in negatives {
        let vector = try object(raw, "negative vector")
        var rejected = false
        do {
            if let rawFrame = vector["raw_utf8"] as? String {
                let value = try object(parseCanonicalFrame(Data(rawFrame.utf8)), "raw negative frame")
                if value["profile"] as? String == "atum.app-iframe/1" { try validateAppMessage(value) }
                else { try validateHostMessage(value) }
            } else if let rawFrame = vector["raw_base64"] as? String,
                      let bytes = Data(base64Encoded: rawFrame) {
                let value = try object(parseCanonicalFrame(bytes), "raw negative frame")
                if value["profile"] as? String == "atum.app-iframe/1" { try validateAppMessage(value) }
                else { try validateHostMessage(value) }
            } else {
                let value = try object(vector["value"], "negative value")
                if value["profile"] as? String == "atum.app-iframe/1" { try validateAppMessage(value) }
                else { try validateHostMessage(value) }
            }
        } catch { rejected = true }
        try require(rejected, "\(vector["name"] ?? "unknown") was accepted")
        print("PASS rejects \(vector["name"] ?? "unknown")")
    }
    print("HOST_FS_CONTRACT_SWIFT_OK positive=\(positives.count) ht1=\(ht1Vectors.count) negative=\(negatives.count) sha256=\(actualHash)")
}

do {
    if CommandLine.arguments.contains("--message-stdin") {
        let data = FileHandle.standardInput.readDataToEndOfFile()
        let parsed = try parseCanonicalFrame(data)
        let message = try object(parsed, "message")
        if message["profile"] as? String == "atum.app-iframe/1" { try validateAppMessage(message) }
        else { try validateHostMessage(message) }
        print("PASS message \(try sha256(data))")
    } else if let flag = CommandLine.arguments.firstIndex(of: "--emit-vector") {
        try require(flag + 1 < CommandLine.arguments.count, "--emit-vector requires a vector name")
        let name = CommandLine.arguments[flag + 1]
        let vectors = try array(contract["positive_vectors"], "positive_vectors")
        guard let vector = try vectors.map({ try object($0, "positive vector") }).first(where: { $0["name"] as? String == name }) else {
            throw ValidationError.invalid("unknown positive vector: \(name)")
        }
        let value: JSONObject
        if vector["channel"] as? String == "host_fs" { value = try validateHostMessage(vector["value"]) }
        else { value = try validateAppMessage(vector["value"]) }
        FileHandle.standardOutput.write(Data(try canonicalJSON(value).utf8))
    } else if CommandLine.arguments.contains("--emit-native-response") {
        let data = Data(try canonicalJSON(nativeResponse()).utf8)
        FileHandle.standardOutput.write(data)
    } else {
        try validateContract()
    }
} catch {
    FileHandle.standardError.write(Data("FAIL \(error)\n".utf8))
    exit(1)
}
