import Foundation
import Follow

// followbench <pinyin.txt> <script.txt> <updates.json> [key=value ...]
// updates: [[time, segment, text], ...]. Prints "time position offScript" for each update.
let args = CommandLine.arguments
Pinyin.load(try! String(contentsOfFile: args[1], encoding: .utf8))
let script = try! String(contentsOfFile: args[2], encoding: .utf8)
let updates = try! JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: args[3]))) as! [[Any]]
var tuning = Follower.Tuning()
for a in args.dropFirst(4) {
    let kv = a.split(separator: "="); let v = Float(kv[1])!
    switch kv[0] {
    case "leave": tuning.leave = v
    case "stayAway": tuning.stayAway = v
    case "comeBack": tuning.comeBack = v
    case "wrongWord": tuning.wrongWord = v
    case "skippedWord": tuning.skippedWord = v
    case "maxSkip": tuning.maxSkip = Int(v)
    case "jump": tuning.jump = v
    case "midSentence": tuning.midSentence = v
    case "perDistance": tuning.perDistance = v
    case "backExtra": tuning.backExtra = v
    case "nearLead": tuning.nearLead = v
    case "farLead": tuning.farLead = v
    case "farDistance": tuning.farDistance = Int(v)
    default: fatalError("unknown \(kv[0])")
    }
}
let follower = Follower(script: script, tuning: tuning)
print("tokens", follower.tokens.map { "\($0.range.lowerBound):\($0.range.upperBound)" }.joined(separator: " "))
let start = Date()
var lines: [String] = []
for u in updates {
    follower.hear(u[2] as! String, segment: (u[1] as! NSNumber).intValue)
    lines.append("\((u[0] as! NSNumber).doubleValue) \(follower.position)")
}
let ms = Date().timeIntervalSince(start) * 1000 / Double(max(1, updates.count))
print(lines.joined(separator: "\n"))
print("ms", ms)
