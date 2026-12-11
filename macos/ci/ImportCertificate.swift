import Foundation
import Security

// Read the certificate password through stdin. security import -P would put
// the existing Developer ID password in the runner's process arguments.
func main() throws {
    let source = URL(fileURLWithPath: CommandLine.arguments[1])
    let keychainPath = CommandLine.arguments[2]
    let password = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
    var keychain: SecKeychain?
    let opened = SecKeychainOpen(keychainPath, &keychain)
    guard opened == errSecSuccess, let keychain else {
        throw NSError(domain: NSOSStatusErrorDomain, code: Int(opened))
    }
    let options = [kSecImportExportPassphrase as String: password,
                   kSecImportExportKeychain as String: keychain] as CFDictionary
    var imported: CFArray?
    let result = SecPKCS12Import(try Data(contentsOf: source) as CFData, options, &imported)
    guard result == errSecSuccess else {
        throw NSError(domain: NSOSStatusErrorDomain, code: Int(result))
    }
}

do { try main() } catch {
    fputs("Could not import the Developer ID certificate: \(error.localizedDescription)\n", stderr)
    exit(1)
}
