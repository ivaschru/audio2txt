// Служебная команда издателя на macOS. Закрытый ключ выпуска Windows
// никогда не попадает в каталог сборки, GitHub Actions или аргументы shell.
// init создаёт ключ ровно один раз. Подписание без исходного ключа должно
// завершиться ошибкой, иначе установленная база перестанет получать обновления.
import CryptoKit
import Foundation
import Security

struct SigningError: Error, CustomStringConvertible {
    let description: String
    init(_ text: String) { description = text }
}

typealias SigningKey = Curve25519.Signing.PrivateKey
let item: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: "ru.audio2txt.windows.release",
    kSecAttrAccount as String: "Ed25519-v1"
]

func keychain(_ code: OSStatus) throws {
    guard code == errSecSuccess else {
        throw SigningError("Связка ключей macOS: \(code)")
    }
}

func readKey(create: Bool) throws -> SigningKey {
    var request = item
    request[kSecReturnData as String] = true
    var value: CFTypeRef?
    let result = SecItemCopyMatching(request as CFDictionary, &value)
    if result == errSecItemNotFound && create {
        let key = SigningKey()
        var entry = item
        entry[kSecAttrLabel as String] = "Audio2TXT Windows – подпись обновлений Ed25519"
        entry[kSecValueData as String] = key.rawRepresentation
        try keychain(SecItemAdd(entry as CFDictionary, nil))
        return try readKey(create: false)
    }
    try keychain(result)
    guard let bytes = value as? Data else { throw SigningError("Ключ Windows недоступен") }
    return try SigningKey(rawRepresentation: bytes)
}

func run() throws {
    let args = Array(CommandLine.arguments.dropFirst())
    if args == ["init"] {
        print(try readKey(create: true).publicKey.rawRepresentation.base64EncodedString())
        return
    }
    guard args.count == 2, args[0] == "sign" else {
        throw SigningError("Использование: SignWindowsUpdate init | sign /путь/к/установщику.exe")
    }
    // Берём версию, канал и закреплённый открытый ключ из исходников
    // выпуска. Случайно выбранный ключ не должен породить негодный релиз.
    let project = try String(contentsOfFile: "windows/Audio2TXT.csproj", encoding: .utf8)
    func field(_ name: String) throws -> String {
        guard let start = project.range(of: "<\(name)>"),
              let end = project[start.upperBound...].range(of: "</\(name)>") else {
            throw SigningError("Нет поля \(name)")
        }
        return String(project[start.upperBound..<end.lowerBound])
    }
    let version = try field("Version"), beta = try field("WindowsBeta")
    let tag = "windows-v" + version + (beta == "0" ? "" : "-beta." + beta)
    let url = URL(fileURLWithPath: args[1])
    let file = "Audio2TXT-\(version)-Windows-x64-Offline-Setup.exe"
    guard url.lastPathComponent == file else { throw SigningError("Ожидался файл \(file)") }
    let key = try readKey(create: false)
    guard key.publicKey.rawRepresentation.base64EncodedString() == (try field("WindowsUpdatePublicKey")) else {
        throw SigningError("Ключ не соответствует клиенту Windows")
    }
    // Версия протокола, тег и имя пакета входят в подпись вместе с SHA-256.
    // Это не позволяет объявить старый подписанный EXE новой бетой.
    let digest = SHA256.hash(data: try Data(contentsOf: url, options: .mappedIfSafe))
        .map { String(format: "%02x", $0) }.joined()
    let message = Data("Audio2TXT Windows x64 v1\n\(tag)\n\(file)\n\(digest)\n".utf8)
    let signature = try key.signature(for: message)
    guard key.publicKey.isValidSignature(signature, for: message) else {
        throw SigningError("Ошибка проверки подписи")
    }
    try signature.write(to: url.appendingPathExtension("sig"), options: .atomic)
    print("\(tag)  \(digest)  \(file).sig")
}

do { try run() }
catch { FileHandle.standardError.write(Data("\(error)\n".utf8)); exit(1) }
