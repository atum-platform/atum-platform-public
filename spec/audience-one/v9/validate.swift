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
func placeholders(_ value: String) -> [String]? {
    guard let regex = try? NSRegularExpression(pattern:#"\{([^{}]+)\}"#) else { return nil }
    let range = NSRange(value.startIndex...,in:value), matches = regex.matches(in:value,range:range)
    guard value.filter({$0 == "{"}).count == matches.count, value.filter({$0 == "}"}).count == matches.count else { return nil }
    return matches.compactMap { match in Range(match.range(at:1),in:value).map { String(value[$0]) } }.sorted()
}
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
func parseCanonical(_ data: Data) throws -> Obj { var scanner = StrictJSONScanner(bytes: Array(data)); try scanner.scan(); let parsed = try object(JSONSerialization.jsonObject(with: data)), normalized = try canonical(parsed); try need(Data(normalized.utf8) == data, "canonical"); return parsed }

let uuidPattern = #"\A[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[1-8][0-9A-Fa-f]{3}-[89ABab][0-9A-Fa-f]{3}-[0-9A-Fa-f]{12}\z"#
let timestampPattern = #"\A[0-9]{4}-[0-9]{2}-[0-9]{2}T(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:\.[0-9]+)?(?:Z|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])\z"#
func exact(_ value: Obj, _ fields: Set<String>) -> Bool { Set(value.keys) == fields }
func scalar(_ value: Any?, _ minimum: Int, _ maximum: Int) -> Bool { guard let text = value as? String else { return false }; return (minimum...maximum).contains(text.unicodeScalars.count) }
func safeName(_ value: Any?) -> Bool { guard let text = value as? String, scalar(text,1,80), !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { return false }; return text.unicodeScalars.allSatisfy { ![.control,.format,.surrogate].contains($0.properties.generalCategory) } }
func uuid(_ value: Any?) -> Bool { guard let text = value as? String else { return false }; return matches(uuidPattern, text) }
func timestamp(_ value: Any?) -> Bool { guard let text = value as? String, matches(timestampPattern, text) else { return false }; let base = ISO8601DateFormatter(); base.formatOptions = [.withInternetDateTime]; let fractional = ISO8601DateFormatter(); fractional.formatOptions = [.withInternetDateTime,.withFractionalSeconds]; return base.date(from: text) != nil || fractional.date(from: text) != nil }
func releaseAtLeast(_ current: Any?, _ frozen: Any?) -> Bool { guard let current = current as? String, let frozen = frozen as? String else { return false }; let left=current.split(separator:".").compactMap{Int($0)}, right=frozen.split(separator:".").compactMap{Int($0)}; guard left.count==3&&right.count==3&&left.allSatisfy({$0>=0})&&right.allSatisfy({$0>=0}) else { return false }; for index in 0..<3 { if left[index] != right[index] { return left[index] > right[index] } }; return true }
func validOwner(_ value: Obj) -> Bool {
    guard exact(value, ["content","provenance"]), let content = value["content"] as? String,
          scalar(content,1,2000), content == content.trimmingCharacters(in:.whitespacesAndNewlines),
          let provenance = value["provenance"] as? Obj else { return false }
    let base = Set(["source","source_id","selected_at"]), full = base.union(["source_app_id","recorded_at","source_app_name"])
    guard [base,full].contains(Set(provenance.keys)), provenance["source"] as? String == "owner_memory",
          uuid(provenance["source_id"]), timestamp(provenance["selected_at"]) else { return false }
    return Set(provenance.keys) == base || (uuid(provenance["source_app_id"]) && provenance["source_app_id"] as? String != "00000000-0000-0000-0000-000000000000" && timestamp(provenance["recorded_at"]) && safeName(provenance["source_app_name"]))
}
func validApprovalSource(_ value: Any?) -> Bool {
    guard let source = value as? Obj else { return false }
    let base = Set(["source_app_id","recorded_at"]), named = base.union(["source_app_name"])
    guard [base,named].contains(Set(source.keys)), uuid(source["source_app_id"]), source["source_app_id"] as? String != "00000000-0000-0000-0000-000000000000", timestamp(source["recorded_at"]) else { return false }
    return Set(source.keys) == base || safeName(source["source_app_name"])
}
func validApproval(_ value: Obj) -> Bool {
    let fields = Set(["profile","version","job_id","summary","command","context_sources","locale"])
    guard exact(value, fields), value["profile"] as? String == "atum.approval-surface/2", integer(value["version"]) == 1,
          scalar(value["job_id"],1,256), scalar(value["summary"],0,500), let command = value["command"] as? String,
          (1...65536).contains(command.lengthOfBytes(using:.utf8)), ["vi-VN","en-US"].contains(value["locale"] as? String ?? ""),
          let sources = value["context_sources"] as? [Any], sources.count <= 16 else { return false }
    return sources.allSatisfy(validApprovalSource)
}
func valid(_ schema: String, _ value: Any?) -> Bool { guard let object = value as? Obj else { return false }; if schema == "owner_memory_selection" { return validOwner(object) }; if schema == "local_approval_request" { return validApproval(object) }; return false }

let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent()
let raw = try Data(contentsOf:root.appendingPathComponent("memory-origin-contract.json"))
let contract = try object(JSONSerialization.jsonObject(with:raw))
let positives = try array(contract["positive_vectors"]), negatives = try array(contract["negative_vectors"])
func vector(_ name: String) throws -> Obj { for raw in positives { let value = try object(raw); if value["name"] as? String == name { return value } }; throw Failure.invalid("vector") }
func clone(_ value: Any) throws -> Any { try JSONSerialization.jsonObject(with:JSONSerialization.data(withJSONObject:value)) }
func mutated(_ fixture: Obj) throws -> (String,Any) {
    let schema = fixture["schema"] as? String ?? "", name = schema == "owner_memory_selection" ? "owner_memory_named_origin" : "approval_named_origin"
    var value = try object(try clone(try vector(name)["value"]!)), mutation = fixture["mutation"] as? String ?? ""
    if mutation == "fractional_version" { return ("raw",Data(try canonical(value).replacingOccurrences(of:"\"version\":1",with:"\"version\":1.0").utf8)) }
    if schema == "owner_memory_selection" {
        var provenance = value["provenance"] as! Obj
        if mutation == "delete_origin" { provenance.removeValue(forKey:fixture["field"] as! String) }
        else if mutation == "add_source_date" { provenance["source_date"] = "2026-08-09" }
        else if mutation == "set_origin" { provenance[fixture["field"] as! String] = fixture["value"] }
        else if mutation == "name_scalars" { provenance["source_app_name"] = String(repeating:"🌙",count:Int(integer(fixture["count"])!)) }
        value["provenance"] = provenance
    } else {
        var sources = value["context_sources"] as! [Obj], source = sources[0]
        if mutation == "set_approval_name" { source["source_app_name"] = fixture["value"] }
        else if mutation == "approval_name_scalars" { source["source_app_name"] = String(repeating:"🌙",count:Int(integer(fixture["count"])!)) }
        else if mutation == "set_approval_id" { source["source_app_id"] = fixture["value"] }
        else if mutation == "add_approval_source_date" { source["source_date"] = "2026-08-09" }
        else if mutation == "set_profile" { value["profile"] = fixture["value"] }
        sources[0] = source; value["context_sources"] = sources
    }
    return (schema,value)
}
func validCopy(_ raw: Any?) -> Bool {
    guard let copy = raw as? [Any], copy.count == 4 else { return false }
    let expected: [String:[String]] = ["approval.origin_owner":[],"approval.origin_named":["app","recorded_at"],"approval.origin_unknown":["recorded_at"],"approval.origin_scope_note":[]]
    var seen = Set<String>()
    for raw in copy { guard let item = raw as? Obj, exact(item,["key","vi","en","parameters"]), let key = item["key"] as? String,
        let required = expected[key], seen.insert(key).inserted, scalar(item["vi"],1,500), scalar(item["en"],1,500),
        let parameters = item["parameters"] as? [String], parameters == required,
        let vi = item["vi"] as? String, let en = item["en"] as? String else { return false }
        if placeholders(vi) != required.sorted() || placeholders(en) != required.sorted() { return false }
    }
    return seen == Set(expected.keys)
}

do {
    if CommandLine.arguments.contains("--message-stdin") {
        let data = FileHandle.standardInput.readDataToEndOfFile(), value = try parseCanonical(data)
        let schema = value["content"] != nil ? "owner_memory_selection" : "local_approval_request"
        try need(valid(schema,value),"message schema"); print("PASS message \(sha(data))")
    } else if let index = CommandLine.arguments.firstIndex(of:"--emit-vector") {
        let value = try vector(CommandLine.arguments[index+1]); FileHandle.standardOutput.write(Data(try canonical(value["value"]!).utf8))
    } else {
        let pin = try String(contentsOf:root.appendingPathComponent("PINNED-SHA256"),encoding:.utf8).trimmingCharacters(in:.whitespacesAndNewlines)
        let predecessor = try String(contentsOf:root.appendingPathComponent("../v8/PINNED-SHA256"),encoding:.utf8).trimmingCharacters(in:.whitespacesAndNewlines)
        let device = try String(contentsOf:root.appendingPathComponent("../v2/PINNED-SHA256"),encoding:.utf8).trimmingCharacters(in:.whitespacesAndNewlines)
        let approval = try String(contentsOf:root.appendingPathComponent("../v5/PINNED-SHA256"),encoding:.utf8).trimmingCharacters(in:.whitespacesAndNewlines)
        let package = try object(JSONSerialization.jsonObject(with:Data(contentsOf:root.appendingPathComponent("../../../packages/protocol/package.json"))))
        let reused = try object(contract["reuses"]), deviceReuse = try object(reused["device_claim"]), approvalReuse = try object(reused["approval_surface"]), predecessorObject = try object(contract["predecessor"])
        try need(sha(raw)==pin,"pin"); try need(predecessorObject["sha256"] as? String==predecessor&&deviceReuse["sha256"] as? String==device&&approvalReuse["sha256"] as? String==approval,"cross pins")
        let wire = try object(contract["wire"]), supersedes = try object(contract["supersedes"]), oldApproval = try object(supersedes["approval_surface"])
        try need(contract["profile"] as? String=="atum.audience-one.memory-origin/1"&&contract["stage"] as? String=="S1f"&&contract["protocol_release"] as? String=="0.7.9"&&releaseAtLeast(package["version"],contract["protocol_release"]),"metadata")
        try need((wire["profiles"] as? [String])==["atum.audience-one/1","atum.approval-surface/2"]&&oldApproval["profile"] as? String=="atum.approval-surface/1","wire metadata")
        try need(positives.count==4&&negatives.count==18&&validCopy(contract["copy"]),"counts or copy")
        for raw in positives { let item = try object(raw); try need(valid(item["schema"] as? String ?? "",item["value"]),"positive"); print("PASS \(item["name"] ?? "unknown")") }
        for raw in negatives { let item = try object(raw), (kind,value) = try mutated(item); let rejected:Bool; if kind=="raw" { do { _ = try parseCanonical(value as! Data); rejected=false } catch { rejected=true } } else { rejected = !valid(kind,value) }; try need(rejected,"negative"); print("PASS rejects \(item["name"] ?? "unknown")") }
        print("PASS copy vi=4 en=4 shared=4")
        print("MEMORY_ORIGIN_CONTRACT_SWIFT_OK positive=4 negative=18 sha256=\(sha(raw))")
    }
} catch { FileHandle.standardError.write(Data("FAIL \(error)\n".utf8)); exit(1) }
