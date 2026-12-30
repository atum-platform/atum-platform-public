#!/usr/bin/env swift
import Foundation
import CoreFoundation
import CryptoKit

typealias Obj = [String: Any]
enum Failure: Error { case invalid(String) }
func need(_ value: @autoclosure () -> Bool, _ message: String) throws { if !value() { throw Failure.invalid(message) } }
func object(_ value: Any?) throws -> Obj { guard let result = value as? Obj else { throw Failure.invalid("object") }; return result }
func array(_ value: Any?) throws -> [Any] { guard let result = value as? [Any] else { throw Failure.invalid("array") }; return result }
func boolean(_ value: Any?) -> Bool? { guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }; return number.boolValue }
func integer(_ value: Any?) -> Int64? { guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }; let candidate = number.doubleValue; guard candidate.isFinite, candidate.rounded() == candidate, abs(candidate) <= 9_007_199_254_740_991 else { return nil }; return Int64(candidate) }
func matches(_ pattern: String, _ value: String) -> Bool { guard let regex = try? NSRegularExpression(pattern: pattern), let match = regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) else { return false }; return match.range == NSRange(value.startIndex..., in: value) }
func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

struct StrictJSONScanner {
    let bytes: [UInt8]; var offset = 0
    mutating func scan() throws { try need(!bytes.starts(with: [0xef,0xbb,0xbf]), "BOM"); whitespace(); try value(); whitespace(); try need(offset == bytes.count, "trailing") }
    mutating func value() throws { whitespace(); guard offset < bytes.count else { throw Failure.invalid("truncated") }; switch bytes[offset] { case 0x7b: try objectValue(); case 0x5b: try arrayValue(); case 0x22: _ = try string(); case 0x74: try literal("true"); case 0x66: try literal("false"); case 0x6e: try literal("null"); case 0x2d,0x30...0x39: try number(); default: throw Failure.invalid("token") } }
    mutating func objectValue() throws { offset += 1; whitespace(); if consume(0x7d) { return }; var keys = Set<String>(); while true { let key = try string(); try need(keys.insert(key).inserted, "duplicate key"); whitespace(); try need(consume(0x3a), "colon"); try value(); whitespace(); if consume(0x7d) { return }; try need(consume(0x2c), "comma"); whitespace() } }
    mutating func arrayValue() throws { offset += 1; whitespace(); if consume(0x5d) { return }; while true { try value(); whitespace(); if consume(0x5d) { return }; try need(consume(0x2c), "comma"); whitespace() } }
    mutating func string() throws -> String { try need(consume(0x22), "string"); let start = offset - 1; var escaped = false; while offset < bytes.count { let byte = bytes[offset]; offset += 1; if escaped { if byte == 0x75 { try need(offset + 4 <= bytes.count, "escape"); for digit in bytes[offset..<(offset+4)] { try need((0x30...0x39).contains(digit) || (0x41...0x46).contains(digit) || (0x61...0x66).contains(digit), "escape") }; offset += 4 } else { try need([0x22,0x5c,0x2f,0x62,0x66,0x6e,0x72,0x74].contains(byte), "escape") }; escaped = false } else if byte == 0x5c { escaped = true } else if byte == 0x22 { let token = Data(bytes[start..<offset]); guard let decoded = try? JSONSerialization.jsonObject(with: token, options: [.fragmentsAllowed]), let result = decoded as? String else { throw Failure.invalid("utf8") }; return result } else { try need(byte >= 0x20, "control") } }; throw Failure.invalid("string") }
    mutating func number() throws { if consume(0x2d) { try need(offset < bytes.count, "number") }; if consume(0x30) { if offset < bytes.count { try need(!(0x30...0x39).contains(bytes[offset]), "zero") } } else { try need(offset < bytes.count && (0x31...0x39).contains(bytes[offset]), "number"); offset += 1; while offset < bytes.count && (0x30...0x39).contains(bytes[offset]) { offset += 1 } }; if offset < bytes.count { try need(![0x2e,0x65,0x45].contains(bytes[offset]), "integer only") } }
    mutating func literal(_ text: String) throws { let expected = Array(text.utf8); try need(offset + expected.count <= bytes.count && Array(bytes[offset..<(offset+expected.count)]) == expected, "literal"); offset += expected.count }
    mutating func whitespace() { while offset < bytes.count && [0x20,0x09,0x0a,0x0d].contains(bytes[offset]) { offset += 1 } }
    mutating func consume(_ byte: UInt8) -> Bool { guard offset < bytes.count && bytes[offset] == byte else { return false }; offset += 1; return true }
}

func quote(_ value: String) -> String { var result = "\""; for scalar in value.precomposedStringWithCanonicalMapping.unicodeScalars { switch scalar.value { case 8: result += "\\b"; case 9: result += "\\t"; case 10: result += "\\n"; case 12: result += "\\f"; case 13: result += "\\r"; case 34: result += "\\\""; case 92: result += "\\\\"; case 0...31: result += String(format: "\\u%04x", scalar.value); default: result.unicodeScalars.append(scalar) } }; return result + "\"" }
func canonical(_ value: Any) throws -> String { if value is NSNull { return "null" }; if let flag = boolean(value) { return flag ? "true":"false" }; if let string = value as? String { return quote(string) }; if let number = integer(value) { return String(number) }; if let values = value as? [Any] { return "[" + (try values.map(canonical)).joined(separator: ",") + "]" }; if let values = value as? Obj { var normalized: Obj = [:]; for (key,nested) in values { let normalizedKey = key.precomposedStringWithCanonicalMapping; try need(normalized[normalizedKey] == nil, "NFC key"); normalized[normalizedKey] = nested }; return "{" + (try normalized.keys.sorted().map { quote($0) + ":" + (try canonical(normalized[$0]!)) }).joined(separator: ",") + "}" }; throw Failure.invalid("JSON") }
func parseCanonical(_ data: Data) throws -> Obj { try need(data.count <= 1024, "frame bound"); var scanner = StrictJSONScanner(bytes: Array(data)); try scanner.scan(); let parsed = try object(JSONSerialization.jsonObject(with: data)), normalized = try canonical(parsed); try need(Data(normalized.utf8) == data, "canonical"); return parsed }

let uuidPattern = #"\A(?!00000000-0000-0000-0000-000000000000\z)[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z"#
let tokenPattern = #"\A[A-Za-z0-9_-]{8,256}\z"#
func exact(_ value: Obj, _ fields: Set<String>) -> Bool { Set(value.keys) == fields }
func uuid(_ value: Any?) -> Bool { guard let text = value as? String else { return false }; return matches(uuidPattern, text) }
func token(_ value: Any?) -> Bool { guard let text = value as? String else { return false }; return matches(tokenPattern, text) }
func validSnapshot(_ value: Obj) -> Bool {
    guard exact(value,["pairing","availability","status_revision"]), let pairing=value["pairing"] as? String,
          let availability=value["availability"] as? String, ["unpaired","paired","revoked"].contains(pairing),
          ["online","offline"].contains(availability), token(value["status_revision"]) else { return false }
    return pairing == "paired" || availability == "offline"
}
func validHostStatus(_ value: Obj) -> Bool {
    guard exact(value,["profile","message_id","direction","type","payload"]), value["profile"] as? String == "atum.host-status/1",
          uuid(value["message_id"]), let direction=value["direction"] as? String, let type=value["type"] as? String,
          let payload=value["payload"] as? Obj else { return false }
    if type == "host.status.query" { return direction == "web_to_native" && payload.isEmpty }
    if type == "host.status.changed" { return direction == "native_to_web" && validSnapshot(payload) }
    if type == "host.status" {
        guard direction == "native_to_web", exact(payload,["request_id","pairing","availability","status_revision"]), uuid(payload["request_id"]) else { return false }
        return validSnapshot(["pairing":payload["pairing"]!,"availability":payload["availability"]!,"status_revision":payload["status_revision"]!])
    }
    return false
}
func validAppIframe(_ value: Obj) -> Bool {
    guard exact(value,["profile","message_id","direction","type","payload"]), value["profile"] as? String == "atum.app-iframe/1", uuid(value["message_id"]),
          let direction=value["direction"] as? String, let type=value["type"] as? String, let payload=value["payload"] as? Obj else { return false }
    if type == "app.ready" { return direction == "app_to_host" && exact(payload,["height"]) && (integer(payload["height"]).map { (0...10000).contains($0) } ?? false) }
    if type == "host.appearance" { return direction == "host_to_app" && exact(payload,["theme","locale"]) && ["light","dark"].contains(payload["theme"] as? String ?? "") && ["vi","en"].contains(payload["locale"] as? String ?? "") }
    return false
}
func parseAppIframe(_ data: Data) throws -> Obj { let value=try parseCanonical(data); try need(validAppIframe(value),"app iframe schema"); return value }
func releaseAtLeast(_ current: Any?, _ frozen: Any?) -> Bool { guard let current=current as? String, let frozen=frozen as? String else { return false }; let left=current.split(separator:".").compactMap{Int($0)}, right=frozen.split(separator:".").compactMap{Int($0)}; guard left.count==3&&right.count==3&&left.allSatisfy({$0>=0})&&right.allSatisfy({$0>=0}) else { return false }; for index in 0..<3 { if left[index] != right[index] { return left[index] > right[index] } }; return true }

let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent()
let raw = try Data(contentsOf:root.appendingPathComponent("host-status-contract.json"))
let contract = try object(JSONSerialization.jsonObject(with:raw))
let positives = try array(contract["positive_vectors"]), negatives = try array(contract["negative_vectors"])
func vector(_ name: String) throws -> Obj { for raw in positives { let value=try object(raw); if value["name"] as? String == name { return value } }; throw Failure.invalid("vector") }
func clone(_ value: Any) throws -> Any { try JSONSerialization.jsonObject(with:JSONSerialization.data(withJSONObject:value)) }
func mutated(_ fixture: Obj) throws -> Obj {
    let mutation=fixture["mutation"] as? String ?? "", prefix=mutation.split(separator:"_").first.map(String.init) ?? ""
    let source = prefix == "query" ? "status_query_web_to_native" : prefix == "changed" ? "revoked_status_changed_native_to_web" : "paired_offline_status_native_to_web"
    var value = try object(try clone(try vector(source)["value"]!)); var payload = try object(value["payload"])
    if ["query_add_payload","status_add_payload","changed_add_payload"].contains(mutation) { payload[fixture["field"] as! String] = fixture["value"]; value["payload"] = payload }
    else if ["query_set_envelope","status_set_envelope","changed_set_envelope"].contains(mutation) { value[fixture["field"] as! String] = fixture["value"] }
    else if mutation == "status_set_payload" { payload[fixture["field"] as! String] = fixture["value"]; value["payload"] = payload }
    else if mutation == "revision_length" { payload["status_revision"] = String(repeating:"r",count:Int(integer(fixture["count"])!)); value["payload"] = payload }
    else if ["status_pairing_availability","changed_pairing_availability"].contains(mutation) { payload["pairing"] = fixture["pairing"]; payload["availability"] = fixture["availability"]; value["payload"] = payload }
    else { throw Failure.invalid("mutation") }
    return value
}
func rawFixture(_ fixture: Obj) throws -> Data? { if let text=fixture["raw_utf8"] as? String { return Data(text.utf8) }; if let text=fixture["raw_base64"] as? String { guard let data=Data(base64Encoded:text) else { throw Failure.invalid("base64") }; return data }; return nil }

do {
    if CommandLine.arguments.contains("--app-iframe-stdin") {
        let data=FileHandle.standardInput.readDataToEndOfFile(); _=try parseAppIframe(data); print("PASS app message \(sha(data))")
    } else if CommandLine.arguments.contains("--message-stdin") {
        let data=FileHandle.standardInput.readDataToEndOfFile(), value=try parseCanonical(data); try need(validHostStatus(value),"message schema"); print("PASS message \(sha(data))")
    } else if let index=CommandLine.arguments.firstIndex(of:"--emit-vector") {
        let item=try vector(CommandLine.arguments[index+1]), value=try object(item["value"]), data=Data(try canonical(value).utf8); try need(data.count<=1024,"frame bound"); FileHandle.standardOutput.write(data)
    } else {
        let pin=try String(contentsOf:root.appendingPathComponent("PINNED-SHA256"),encoding:.utf8).trimmingCharacters(in:.whitespacesAndNewlines)
        let predecessor=try String(contentsOf:root.appendingPathComponent("../v9/PINNED-SHA256"),encoding:.utf8).trimmingCharacters(in:.whitespacesAndNewlines)
        let hostFs=try String(contentsOf:root.appendingPathComponent("../v3/PINNED-SHA256"),encoding:.utf8).trimmingCharacters(in:.whitespacesAndNewlines)
        let package=try object(JSONSerialization.jsonObject(with:Data(contentsOf:root.appendingPathComponent("../../../packages/protocol/package.json"))))
        let predecessorObject=try object(contract["predecessor"]), reuses=try object(contract["reuses"]), hostReuse=try object(reuses["host_fs_vocabulary"]), wire=try object(contract["wire"])
        try need(sha(raw)==pin,"pin"); try need(predecessorObject["version"] as? String=="v9"&&predecessorObject["sha256"] as? String==predecessor&&hostReuse["version"] as? String=="v3"&&hostReuse["profile"] as? String=="atum.audience-one.host-fs/1"&&hostReuse["sha256"] as? String==hostFs&&(hostReuse["rules"] as? [String])==["canonical_json","uuid","opaque_token","app_iframe_boundary"],"cross pins")
        try need(contract["profile"] as? String=="atum.audience-one.host-status/1"&&contract["stage"] as? String=="S1g"&&contract["protocol_release"] as? String=="0.7.10"&&releaseAtLeast(package["version"],contract["protocol_release"]),"metadata")
        let transport=try object(wire["transport"]); try need(wire["profile"] as? String=="atum.host-status/1"&&integer(wire["maximum_frame_bytes"])==1024&&transport["request_prefix"] as? String=="atum.host-status.request:"&&transport["response_prefix"] as? String=="atum.host-status.response:"&&(transport["fences"] as? [String])==["trusted_main_frame","same_origin","dedicated_content_world","per_launch_nonce"]&&(wire["envelope_fields"] as? [String])==["profile","message_id","direction","type","payload"]&&(wire["forbidden_authority_fields"] as? [String])==["path","handle","display_name","installation_id","timestamp","free_text"]&&(wire["app_iframe_host_status_types_allowed"] as? [Any])?.isEmpty==true,"wire")
        let messageTypes=try array(wire["message_types"]).map { try object($0)["type"] as? String ?? "" }; try need(messageTypes==["host.status.query","host.status","host.status.changed"],"types"); try need(positives.count==4&&negatives.count==32,"counts")
        for raw in positives { let item=try object(raw), value=try object(item["value"]); try need(validHostStatus(value),"positive"); let frame=Data(try canonical(value).utf8), parsed=try parseCanonical(frame); try need(frame.count<=1024&&validHostStatus(parsed),"round trip"); print("PASS \(item["name"] ?? "unknown")") }
        for raw in negatives { let item=try object(raw), rejected:Bool; if item["channel"] as? String=="app_iframe" { let source=try vector(item["source_vector"] as! String), value=try object(source["value"]), frame=Data(try canonical(value).utf8); do { _=try parseAppIframe(frame); rejected=false } catch { rejected=true } } else if let frame=try rawFixture(item) { do { rejected = !validHostStatus(try parseCanonical(frame)) } catch { rejected=true } } else { rejected = !validHostStatus(try mutated(item)) }; try need(rejected,"negative"); print("PASS rejects \(item["name"] ?? "unknown")") }
        print("HOST_STATUS_CONTRACT_SWIFT_OK positive=4 negative=32 sha256=\(sha(raw))")
    }
} catch { FileHandle.standardError.write(Data("FAIL \(error)\n".utf8)); exit(1) }
