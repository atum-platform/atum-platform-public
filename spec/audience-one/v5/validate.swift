#!/usr/bin/env swift
import Foundation
import CoreFoundation
import CryptoKit
typealias Obj=[String:Any]
enum F:Error{case invalid(String)}
func need(_ b:@autoclosure()->Bool,_ m:String)throws{if !b(){throw F.invalid(m)}}
func obj(_ v:Any?)throws->Obj{guard let o=v as? Obj else{throw F.invalid("object")};return o}
func arr(_ v:Any?)throws->[Any]{guard let a=v as? [Any] else{throw F.invalid("array")};return a}
func boolean(_ v:Any)->Bool?{CFGetTypeID(v as CFTypeRef)==CFBooleanGetTypeID() ? v as? Bool:nil}
func integer(_ v:Any)->Int64?{guard let n=v as? NSNumber,CFGetTypeID(n) != CFBooleanGetTypeID(),n.doubleValue.rounded()==n.doubleValue else{return nil};return n.int64Value}
func q(_ s:String)->String{var r="\"";for u in s.precomposedStringWithCanonicalMapping.unicodeScalars{switch u.value{case 8:r+="\\b";case 9:r+="\\t";case 10:r+="\\n";case 12:r+="\\f";case 13:r+="\\r";case 34:r+="\\\"";case 92:r+="\\\\";case 0...31:r+=String(format:"\\u%04x",u.value);default:r.unicodeScalars.append(u)}};return r+"\""}
func canon(_ v:Any)throws->String{if v is NSNull{return"null"};if let b=boolean(v){return b ? "true":"false"};if let s=v as? String{return q(s)};if let n=integer(v){return String(n)};if let a=v as? [Any]{return"["+(try a.map(canon)).joined(separator:",")+"]"};if let o=v as? Obj{return"{"+(try o.keys.sorted().map{q($0)+":"+(try canon(o[$0]!))}).joined(separator:",")+"}"};throw F.invalid("json")}
func sha(_ d:Data)->String{SHA256.hash(data:d).map{String(format:"%02x",$0)}.joined()}
let root=URL(fileURLWithPath:#filePath).deletingLastPathComponent(),raw=try Data(contentsOf:root.appendingPathComponent("approval-surface-contract.json")),c=try obj(JSONSerialization.jsonObject(with:raw)),positives=try arr(c["positive_vectors"]),negatives=try arr(c["negative_vectors"])
func exact(_ o:Obj,_ keys:Set<String>)->Bool{Set(o.keys)==keys}
func scalar(_ v:Any?,_ minimum:Int=1,_ maximum:Int)->Bool{guard let s=v as? String else{return false};return (minimum...maximum).contains(s.unicodeScalars.count)}
let timestampPattern=#"\A[0-9]{4}-[0-9]{2}-[0-9]{2}T(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:\.[0-9]+)?(?:Z|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])\z"#
let uuidPattern=#"\A(?:[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[1-8][0-9A-Fa-f]{3}-[89ABab][0-9A-Fa-f]{3}-[0-9A-Fa-f]{12}|00000000-0000-0000-0000-000000000000|ffffffff-ffff-ffff-ffff-ffffffffffff)\z"#
func whole(_ pattern:String,_ value:String)->Bool{value.range(of:pattern,options:.regularExpression)?.lowerBound==value.startIndex && value.range(of:pattern,options:.regularExpression)?.upperBound==value.endIndex}
func timestamp(_ raw:Any?)->Bool{guard let value=raw as? String,whole(timestampPattern,value)else{return false};let parts=value.prefix(10).split(separator:"-").compactMap{Int($0)};guard parts.count==3 else{return false};var calendar=Calendar(identifier:.gregorian);calendar.timeZone=TimeZone(secondsFromGMT:0)!;let components=DateComponents(calendar:calendar,timeZone:calendar.timeZone,year:parts[0],month:parts[1],day:parts[2]);guard let date=calendar.date(from:components)else{return false};let back=calendar.dateComponents([.year,.month,.day],from:date);guard back.year==parts[0]&&back.month==parts[1]&&back.day==parts[2]else{return false};let base=ISO8601DateFormatter();base.formatOptions=[.withInternetDateTime];let fractional=ISO8601DateFormatter();fractional.formatOptions=[.withInternetDateTime,.withFractionalSeconds];return base.date(from:value) != nil || fractional.date(from:value) != nil}
func primary(_ v:Obj)->String{if let effect=v["effect"] as? Obj,((effect["items"] as? [Any])?.count ?? 0)+((effect["paths"] as? [Any])?.count ?? 0)>0{return"computed_effect"};if !(v["command"] as? String ?? "").isEmpty{return"command"};return"unverifiable"}
func validRequest(_ v:Obj)->Bool{guard exact(v,["profile","version","job_id","summary","command","context_sources","locale"]),v["profile"] as? String=="atum.approval-surface/1",integer(v["version"] as Any)==1,scalar(v["job_id"],1,256),scalar(v["summary"],0,500),let command=v["command"] as? String,(1...65536).contains(command.lengthOfBytes(using:.utf8)),let sources=v["context_sources"] as? [Any],sources.count<=16,["vi-VN","en-US"].contains(v["locale"] as? String ?? "") else{return false};for raw in sources{guard let s=raw as? Obj,exact(s,["source_app_id","recorded_at"]),let id=s["source_app_id"] as? String,whole(uuidPattern,id),timestamp(s["recorded_at"]) else{return false}};return true}
func valid(_ channel:String,_ raw:Any?)->Bool{guard let v=raw as? Obj else{return false};if channel=="local_approval_request"{return validRequest(v)};if channel=="local_approval_response"{return exact(v,["decision","command_sha256"]) && ["approve_once","deny"].contains(v["decision"] as? String ?? "") && (v["command_sha256"] as? String ?? "").range(of:"^[0-9a-f]{64}$",options:.regularExpression) != nil};if channel=="grant_approval"{return exact(v,["primary","command","effect","signed_by"]) && v["signed_by"] as? String=="v4.grant_request" && v["primary"] as? String==primary(v)};if channel=="proposal_approval"{return exact(v,["primary","approval_available","reason_key"]) && v["primary"] as? String=="unverifiable" && v["approval_available"] as? Bool==false};return false}
func validCopy(_ raw:Any?)->Bool{guard let copy=raw as? [Any],copy.count>=10 else{return false};var seen=Set<String>();for raw in copy{guard let e=raw as? Obj,exact(e,["key","vi","en","surface","announcement","parameters"]),let key=e["key"] as? String,seen.insert(key).inserted,!(e["vi"] as? String ?? "").isEmpty,!(e["en"] as? String ?? "").isEmpty,e["surface"] as? String=="shared" else{return false}};return true}
func vector(_ name:String)throws->Obj{for raw in positives{let v=try obj(raw);if v["name"] as? String==name{return v}};throw F.invalid("vector")}
func clone(_ v:Any)throws->Any{try JSONSerialization.jsonObject(with:JSONSerialization.data(withJSONObject:v))}
func mutated(_ fixture:Obj)throws->(String,Any){var base=try obj(try clone(try vector("local_approval_unicode")["value"]!));let m=fixture["mutation"] as? String ?? "";if m=="response_digest_mismatch"{return("digest",[base,["decision":"approve_once","command_sha256":String(repeating:"0",count:64)]])};if m=="primary_mislabelled"{var grant=try obj(try clone(try vector("grant_approval_evidence")["value"]!));grant["primary"]="command";return("grant_approval",grant)};if m=="fractional_version"{return("raw",Data(try canon(base).replacingOccurrences(of:"\"version\":1",with:"\"version\":1.0").utf8))};if m=="command_bytes"{base["command"]=String(repeating:"x",count:Int(integer(fixture["count"] as Any) ?? 0))}else if m=="context_add"{var a=base["context_sources"] as! [Obj];a[0][fixture["field"] as! String]="2026-08-08";base["context_sources"]=a}else if m=="bad_source_app_id"{var a=base["context_sources"] as! [Obj];a[0]["source_app_id"]="Moon";base["context_sources"]=a}else if m=="invalid_timestamp"{var a=base["context_sources"] as! [Obj];a[0]["recorded_at"]="2026-08-09TNOPE";base["context_sources"]=a}else if m=="add"{base[fixture["field"] as! String]="forbidden"}else if m=="empty_copy_en"{var copy=try arr(try clone(c["copy"]!)) as! [Obj];copy[0]["en"]="";return("copy",copy)};return("local_approval_request",base)}
do {
    if CommandLine.arguments.contains("--message-stdin") {
        let data = FileHandle.standardInput.readDataToEndOfFile()
        try need(!data.starts(with: [0xef, 0xbb, 0xbf]), "BOM")
        let value = try obj(JSONSerialization.jsonObject(with: data))
        let normalized = try canon(value)
        try need(Data(normalized.utf8) == data, "canonical")
        try need(valid(value["profile"] != nil ? "local_approval_request" : "local_approval_response", value), "schema")
        print("PASS message \(sha(data))")
    } else if let i = CommandLine.arguments.firstIndex(of: "--emit-vector") {
        let v = try vector(CommandLine.arguments[i + 1])
        FileHandle.standardOutput.write(Data(try canon(v["value"]!).utf8))
    } else if let i = CommandLine.arguments.firstIndex(of: "--emit-command-sha256") {
        let v = try vector(CommandLine.arguments[i + 1]), value = try obj(v["value"]), command = value["command"] as! String
        print("PASS command_sha256 \(sha(Data(command.utf8)))")
    } else {
        let pin = try String(contentsOf: root.appendingPathComponent("PINNED-SHA256"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        try need(sha(raw) == pin, "pin")
        let derives = try obj(c["derives_from"])
        let v4 = try String(contentsOf: root.appendingPathComponent("../v4/PINNED-SHA256"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        try need(derives["sha256"] as? String == v4, "cross-pin")
        try need(positives.count == 4 && negatives.count == 11, "counts")
        try need(validCopy(c["copy"]), "copy")
        for raw in positives {
            let v = try obj(raw)
            try need(valid(v["channel"] as? String ?? "", v["value"]), "positive")
            print("PASS \(v["name"] ?? "unknown")")
        }
        for raw in negatives {
            let v = try obj(raw), (kind, value) = try mutated(v)
            let rejected: Bool
            if kind == "copy" { rejected = !validCopy(value) }
            else if kind == "raw" {
                let data = value as! Data
                do {
                    let parsed = try obj(JSONSerialization.jsonObject(with: data))
                    rejected = Data(try canon(parsed).utf8) != data
                } catch { rejected = true }
            }
            else if kind == "digest" {
                let pair = value as! [Obj], command = pair[0]["command"] as! String
                rejected = sha(Data(command.utf8)) != pair[1]["command_sha256"] as? String
            } else { rejected = !valid(kind, value) }
            try need(rejected, "negative")
            print("PASS rejects \(v["name"] ?? "unknown")")
        }
        let copy = c["copy"] as! [Obj]
        let vi = copy.filter { !($0["vi"] as? String ?? "").isEmpty }.count
        let en = copy.filter { !($0["en"] as? String ?? "").isEmpty }.count
        let shared = copy.filter { $0["surface"] as? String == "shared" }.count
        print("PASS copy vi=\(vi) en=\(en) shared=\(shared)")
        print("APPROVAL_SURFACE_CONTRACT_SWIFT_OK positive=4 negative=11 sha256=\(sha(raw))")
    }
} catch {
    FileHandle.standardError.write(Data("FAIL \(error)\n".utf8))
    exit(1)
}
