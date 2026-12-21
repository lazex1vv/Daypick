import Foundation
import CryptoKit

@main struct ReadNative {
  static func main() throws {
    let password = ProcessInfo.processInfo.environment["DAYPICK_TEST_PASSPHRASE"]!
    let raw = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
    let key = try Curve25519.Signing.PublicKey(rawRepresentation:
      Data(base64Encoded: ProcessInfo.processInfo.environment["DAYPICK_TEST_PUBLIC"]!)!)
    let signature = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1] + ".sig"))
    precondition(signature.count == 64 && key.isValidSignature(signature, for: raw))
    print("PASS Swift verified the Windows release signature")
    let json = try Vault.open(raw, password: password)
    try WorkspaceValidation.validate(OrderedJSON(json))
    let lines = try JSONDecoder().decode([Space].self, from: Data(json.utf8))
    precondition(!lines.isEmpty)
    let rows = try JSONSerialization.jsonObject(with: Data(json.utf8)) as! [[String: Any]]
    let branches = rows[0]["branches"] as! [[String: Any]]
    let tasks = branches.flatMap { $0["tasks"] as! [[String: Any]] }
    precondition(tasks.contains { $0["notes"] as? String == "Native Windows" })
    let native = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1] + ".new"))
    let created = try Vault.open(native, password: password)
    let validated = try WorkspaceValidation.validate(OrderedJSON(created))
    _ = try JSONDecoder().decode([Space].self, from: Data(created.utf8))
    precondition(validated.count == 2 && validated[1]["lineArchivedAt"].integer != nil)
    print("PASS Mac validated native task snapshots, custom columns, branches and archive")
    print("PASS Mac Vault and Swift Space decoded the native Windows backup")
  }
}
