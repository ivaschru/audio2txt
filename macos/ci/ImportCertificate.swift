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
    // The importer and the signer are different processes. With the default
    // access list, the first codesign call can wait for a Keychain dialog
    // on the unattended runner. Trust only the system signer for this import
    // into the job's temporary keychain. The partition list in stage-release.sh
    // is a separate part of the signing setup.
    var signer: SecTrustedApplication?
    let trusted = SecTrustedApplicationCreateFromPath("/usr/bin/codesign", &signer)
    guard trusted == errSecSuccess, let signer else {
        throw NSError(domain: NSOSStatusErrorDomain, code: Int(trusted))
    }
    var access: SecAccess?
    let created = SecAccessCreate("Audio2TXT Developer ID" as CFString, [signer] as CFArray, &access)
    guard created == errSecSuccess, let access else {
        throw NSError(domain: NSOSStatusErrorDomain, code: Int(created))
    }
    let options = [kSecImportExportPassphrase as String: password,
                   kSecImportExportKeychain as String: keychain,
                   kSecImportExportAccess as String: access] as CFDictionary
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
