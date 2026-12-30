#!/usr/bin/env swift
import Foundation
import CoreFoundation
import CryptoKit

typealias Obj = [String: Any]
enum Failure: Error, CustomStringConvertible { case invalid(String); var description: String { if case .invalid(let value) = self { return value }; return "invalid" } }
func need(_ condition: @autoclosure () -> Bool, _ message: String) throws { if !condition() { throw Failure.invalid(message) } }
func object(_ value: Any?, _ label: String = "value") throws -> Obj { guard let result = value as? Obj else { throw Failure.invalid("\(label) object") }; return result }
func array(_ value: Any?, _ label: String = "value") throws -> [Any] { guard let result = value as? [Any] else { throw Failure.invalid("\(label) array") }; return result }
func boolean(_ value: Any?) -> Bool? { guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }; return number.boolValue }
func integer(_ value: Any?, _ minimum: Int64 = 0) -> Int64? { guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }; let candidate=number.doubleValue; guard candidate.isFinite, candidate.rounded() == candidate, candidate >= Double(minimum), candidate <= 9_007_199_254_740_991 else { return nil }; return Int64(candidate) }
func matches(_ pattern: String, _ value: String) -> Bool { guard let regex=try? NSRegularExpression(pattern:pattern), let match=regex.firstMatch(in:value,range:NSRange(value.startIndex...,in:value)) else { return false }; return match.range == NSRange(value.startIndex...,in:value) }
func uuid(_ value: Any?) -> Bool { guard let text=value as? String else { return false }; return matches(#"(?:[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[1-8][0-9A-Fa-f]{3}-[89ABab][0-9A-Fa-f]{3}-[0-9A-Fa-f]{12}|00000000-0000-0000-0000-000000000000|ffffffff-ffff-ffff-ffff-ffffffffffff)"#,text) }
func exact(_ value: Obj, _ fields: Set<String>) -> Bool { Set(value.keys) == fields }
func timestamp(_ value: Any?) -> Bool { guard let text=value as? String, matches(#"\d{4}-\d{2}-\d{2}T(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.\d+)?(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)"#,text) else { return false }; let base=ISO8601DateFormatter(); base.formatOptions=[.withInternetDateTime]; let fractional=ISO8601DateFormatter(); fractional.formatOptions=[.withInternetDateTime,.withFractionalSeconds]; return base.date(from:text) != nil || fractional.date(from:text) != nil }
func sha(_ data: Data) -> String { SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined() }
func normalized(_ value: Any) throws -> Any {
    if let text=value as? String { return text.precomposedStringWithCanonicalMapping }
    if let values=value as? [Any] { return try values.map(normalized) }
    if let object=value as? Obj { var result:Obj=[:]; for (key,nested) in object { let normalizedKey=key.precomposedStringWithCanonicalMapping; try need(result[normalizedKey] == nil,"NFC key collision"); result[normalizedKey]=try normalized(nested) }; return result }
    if value is NSNull || boolean(value) != nil || integer(value, -9_007_199_254_740_991) != nil { return value }
    throw Failure.invalid("non-canonical JSON value")
}
func canonical(_ value: Any) throws -> Data { try JSONSerialization.data(withJSONObject:normalized(value),options:[.sortedKeys,.withoutEscapingSlashes]) }
func parseCanonical(_ data: Data) throws -> Any { try need(!data.starts(with:[0xef,0xbb,0xbf]),"BOM"); let value=try JSONSerialization.jsonObject(with:data), normalized=try canonical(value); try need(normalized == data,"not canonical"); return value }

func validEntry(_ raw: Any?) -> Bool {
    guard let value=raw as? Obj, exact(value,["entry_id","content","category","sensitivity","source","grant_version"]), uuid(value["entry_id"]), let content=value["content"] as? String, (1...2000).contains(content.count), let category=value["category"] as? String, ["life_event","relationship","concern","health"].contains(category), let sensitivity=value["sensitivity"] as? String, ["normal","sensitive"].contains(sensitivity), let source=value["source"] as? Obj, exact(source,["specialist","kind","date"]), let specialist=source["specialist"] as? String, (1...63).contains(specialist.count), ["inferred","user_stated"].contains(source["kind"] as? String ?? ""), let date=source["date"] as? String, matches(#"\d{4}-\d{2}-\d{2}"#,date), integer(value["grant_version"],1) != nil else { return false }
    return !["health","concern"].contains(category) || sensitivity == "sensitive"
}
func validMemory(_ raw: Any?) -> Bool {
    guard let value=raw as? Obj, exact(value,["state","context_id","entries"]), uuid(value["context_id"]), let entries=value["entries"] as? [Any] else { return false }
    if value["state"] as? String == "not_supplied" { return entries.isEmpty }
    guard value["state"] as? String == "supplied", (1...8).contains(entries.count), entries.allSatisfy(validEntry) else { return false }
    let ids=entries.compactMap { ($0 as? Obj)?["entry_id"] as? String }; guard Set(ids).count == entries.count else { return false }
    return ((try? canonical(entries).count) ?? 16385) <= 16384
}
func validTurn(_ raw: Any?) -> Bool {
    guard let value=raw as? Obj, exact(value,["profile","turn_id","conversation_id","subject","message","context"]), value["profile"] as? String == "atum.turn-memory/1", uuid(value["turn_id"]), uuid(value["conversation_id"]), let subject=value["subject"] as? Obj, exact(subject,["subject_id","installation_id","locale","display_name"]), let subjectId=subject["subject_id"] as? String, matches(#"ps_[A-Za-z0-9_-]{8,128}"#,subjectId), uuid(subject["installation_id"]), let locale=subject["locale"] as? String, (2...35).contains(locale.count), let display=subject["display_name"] as? String, (1...200).contains(display.count), let message=value["message"] as? Obj, exact(message,["text","attachments"]), let text=message["text"] as? String, (1...20000).contains(text.count), (message["attachments"] as? [Any])?.isEmpty == true, let context=value["context"] as? Obj, exact(context,["channel","client","capabilities","memory","handoff"]), context["channel"] as? String == "atum", ["web","desktop","mobile"].contains(context["client"] as? String ?? ""), context["handoff"] is NSNull, let capabilities=context["capabilities"] as? Obj, exact(capabilities,["version","enabled"]), integer(capabilities["version"],1) == 1, let enabled=capabilities["enabled"] as? [Any], enabled.count <= 32 else { return false }
    return validMemory(context["memory"])
}
func validHost(_ raw: Any?) -> Bool {
    guard let value=raw as? Obj, exact(value,["turn_id","app_id","outcome","attempted","selected_entry_ids","grant_versions","recorded_at"]), uuid(value["turn_id"]), uuid(value["app_id"]), let outcome=value["outcome"] as? String, ["supplied","granted_empty","not_authorized","revoked","changed_during_turn"].contains(outcome), boolean(value["attempted"]) != nil, timestamp(value["recorded_at"]), let ids=value["selected_entry_ids"] as? [Any], let versions=value["grant_versions"] as? [Any], ids.count == versions.count, ids.count <= 8, ids.allSatisfy(uuid), versions.allSatisfy({ integer($0,1) != nil }), Set(ids.compactMap{$0 as? String}).count == ids.count else { return false }
    return ["supplied","changed_during_turn"].contains(outcome) == !ids.isEmpty
}
func valid(_ channel:String,_ value:Any) -> Bool { channel == "turn_request" ? validTurn(value) : channel == "host_decision" && validHost(value) }

let root=URL(fileURLWithPath:#filePath).deletingLastPathComponent(), contractURL=root.appendingPathComponent("turn-memory-contract.json")
let raw=try Data(contentsOf:contractURL), contract=try object(JSONSerialization.jsonObject(with:raw)), positives=try array(contract["positive_vectors"]), privacy=try array(contract["privacy_vectors"]), negatives=try array(contract["negative_vectors"])
func vector(_ name:String) throws -> Obj { for raw in positives { let item=try object(raw); if item["name"] as? String == name { return item } }; throw Failure.invalid("missing vector") }
func clone(_ value:Any) throws -> Any { try JSONSerialization.jsonObject(with:JSONSerialization.data(withJSONObject:value)) }
func mutated(_ fixture:Obj) throws -> (String,Any,Data?) {
    let original=try vector(fixture["base"] as! String); var value=try object(try clone(original["value"]!)); let mutation=fixture["mutation"] as! String
    if mutation == "subject_id" { var subject=value["subject"] as! Obj; subject["subject_id"]=fixture["value"]; value["subject"]=subject }
    else if mutation == "grant_versions_empty" { value["grant_versions"]=[Any]() }
    else if mutation == "recorded_at" { value["recorded_at"]=fixture["value"] }
    else if mutation == "profile" { value["profile"]=fixture["value"] }
    else { var context=value["context"] as! Obj; var memory=context["memory"] as! Obj; var entries=memory["entries"] as! [Obj]
        if mutation == "category" || mutation == "sensitivity" { entries[0][mutation]=fixture["value"]; memory["entries"]=entries }
        else if mutation == "memory_add" { memory[fixture["field"] as! String]=fixture["value"] }
        else if mutation == "copy_entry" { memory["entries"]=[((try vector("turn_supplied_health"))["value"] as! Obj)["context"] as! Obj].map { (($0["memory"] as! Obj)["entries"] as! [Obj])[0] } }
        else if mutation == "entries_empty" { memory["entries"]=[Any]() }
        else if mutation == "entries_repeat" { memory["entries"]=Array(repeating:entries[0],count:Int(integer(fixture["count"])!)) }
        else if mutation == "entries_distinct" || mutation == "large_entries" { let count=Int(integer(fixture["count"]) ?? 8); memory["entries"]=(0..<count).map { index in var item=entries[0]; item["entry_id"]=String(format:"00000000-0000-4000-8000-%012d",index); if mutation == "large_entries" { item["content"]=String(repeating:"x",count:2000) }; return item } }
        else if mutation == "context_add" { context[fixture["field"] as! String]=["outcome":"revoked"] }
        context["memory"]=memory; value["context"]=context
        if mutation == "raw_fractional" { let bytes=try canonical(value), changed=String(data:bytes,encoding:.utf8)!.replacingOccurrences(of:"\"grant_version\":3",with:"\"grant_version\":3.0"); return (original["channel"] as! String,value,Data(changed.utf8)) }
    }
    return (original["channel"] as! String,value,nil)
}

do {
    if CommandLine.arguments.contains("--message-stdin") { let data=FileHandle.standardInput.readDataToEndOfFile(), value=try object(try parseCanonical(data)), channel=value["profile"] as? String == "atum.turn-memory/1" ? "turn_request":"host_decision"; try need(valid(channel,value),"message schema"); print("PASS message \(sha(data))") }
    else if let index=CommandLine.arguments.firstIndex(of:"--emit-vector") { let item=try vector(CommandLine.arguments[index+1]); FileHandle.standardOutput.write(try canonical(item["value"]!)) }
    else { let pin=try String(contentsOf:root.appendingPathComponent("PINNED-SHA256"),encoding:.utf8).trimmingCharacters(in:.whitespacesAndNewlines); try need(sha(raw) == pin,"pin"); try need(positives.count == 4 && privacy.count == 6 && negatives.count == 16,"counts"); for raw in positives { let item=try object(raw); try need(valid(item["channel"] as! String,item["value"]!),"positive"); print("PASS \(item["name"]!)") }; let privacyBytes=try privacy.map { try canonical(try object($0)["value"]!) }; try need(Set(privacyBytes).count == 1 && privacy.allSatisfy { validMemory((try? object($0))?["value"]) },"privacy"); print("PASS privacy_equivalence causes=6 bytes=\(privacyBytes[0].count)"); for raw in negatives { let fixture=try object(raw), (channel,value,rawBytes)=try mutated(fixture); let rejected:Bool; if let rawBytes { do { _=try parseCanonical(rawBytes); rejected=false } catch { rejected=true } } else { rejected = !valid(channel,value) }; try need(rejected,"negative \(fixture["name"]!)"); print("PASS rejects \(fixture["name"]!)") }; print("TURN_MEMORY_CONTRACT_SWIFT_OK positive=4 privacy=6 negative=16 sha256=\(sha(raw))") }
} catch { FileHandle.standardError.write(Data("FAIL \(error)\n".utf8)); exit(1) }
