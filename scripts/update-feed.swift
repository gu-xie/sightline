// Release tooling only. The app embeds the public key and Sparkle, never this signer.
import CryptoKit
import Foundation
import LocalAuthentication
import Security

private enum Failure: Error {
    case wrongConfiguration, unavailableKey, missingKey, differentKey, invalidImage, failedVerification
}

private enum Signer {
    static let identifier = "com.guxie.sightline"
    static let account = "ed25519"
    static let repository = "https://github.com/gu-xie/sightline/releases"
    static let service = identifier + ".release.signing"

    // Only an explicit bootstrap of a new distribution can create a key. Do not
    // regenerate a key on lookup failure or prompt in an unattended release.
    static func key(bootstrap: Bool) throws -> Curve25519.Signing.PrivateKey {
        let context = LAContext()
        context.interactionNotAllowed = true
        let item: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecAttrAccount as String: account,
                                   kSecAttrSynchronizable as String: false]
        var query = item
        query[kSecReturnData as String] = true
        query[kSecUseAuthenticationContext as String] = context
        var data: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &data)
        if status == errSecSuccess, let bytes = data as? Data {
            return try Curve25519.Signing.PrivateKey(rawRepresentation: bytes)
        }
        guard status == errSecItemNotFound else { throw Failure.unavailableKey }
        guard bootstrap else { throw Failure.missingKey }
        let fresh = Curve25519.Signing.PrivateKey()
        var record = item
        record[kSecValueData as String] = fresh.rawRepresentation
        record[kSecAttrLabel as String] = "Sightline update signing"
        record[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(record as CFDictionary, nil) == errSecSuccess else { throw Failure.unavailableKey }
        return fresh
    }

    static func sign(_ bytes: Data, with key: Curve25519.Signing.PrivateKey) throws -> String {
        let signature = try key.signature(for: bytes)
        guard key.publicKey.isValidSignature(signature, for: bytes) else { throw Failure.failedVerification }
        return signature.base64EncodedString()
    }

    static func run() throws {
        let args = CommandLine.arguments
        guard args.count >= 3,
              let plist = try PropertyListSerialization.propertyList(
                from: Data(contentsOf: URL(fileURLWithPath: args[2])), format: nil) as? [String: Any],
              plist["CFBundleIdentifier"] as? String == identifier else { throw Failure.wrongConfiguration }
        if args[1] == "initialize", args.count == 3, plist["SUPublicEDKey"] == nil {
            let signingKey = try key(bootstrap: true)
            print(signingKey.publicKey.rawRepresentation.base64EncodedString())
            return
        }
        guard let pinned = plist["SUPublicEDKey"] as? String,
              plist["SUFeedURL"] as? String == repository + "/latest/download/appcast.xml",
              let version = plist["CFBundleShortVersionString"] as? String,
              let build = plist["CFBundleVersion"] as? String,
              let minimum = plist["LSMinimumSystemVersion"] as? String,
              version.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil,
              minimum.range(of: #"^[0-9]+\.[0-9]+(\.[0-9]+)?$"#, options: .regularExpression) != nil,
              let number = UInt64(build), number > 0, String(number) == build else { throw Failure.wrongConfiguration }
        let signingKey = try key(bootstrap: false)
        guard signingKey.publicKey.rawRepresentation.base64EncodedString() == pinned else { throw Failure.differentKey }
        if args[1] == "check", args.count == 3 { return }
        guard args[1] == "publish", args.count == 4 else { throw Failure.wrongConfiguration }
        let image = URL(fileURLWithPath: args[3])
        let name = "Sightline-\(version)-macos-arm64.dmg"
        guard image.lastPathComponent == name else { throw Failure.invalidImage }
        let bytes = try Data(contentsOf: image)
        guard !bytes.isEmpty else { throw Failure.invalidImage }
        let signature = try sign(bytes, with: signingKey)
        let releaseDate = DateFormatter()
        releaseDate.locale = Locale(identifier: "en_US_POSIX")
        releaseDate.timeZone = TimeZone(secondsFromGMT: 0)
        releaseDate.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
          <channel>
            <title>Sightline</title>
            <sparkle:bundleIdentifier>\(identifier)</sparkle:bundleIdentifier>
            <item>
              <title>Sightline \(version)</title>
              <pubDate>\(releaseDate.string(from: Date()))</pubDate>
              <sparkle:version>\(build)</sparkle:version>
              <sparkle:shortVersionString>\(version)</sparkle:shortVersionString>
              <sparkle:minimumSystemVersion>\(minimum)</sparkle:minimumSystemVersion>
              <link>\(repository)/tag/v\(version)</link>
              <enclosure url="\(repository)/download/v\(version)/\(name)" length="\(bytes.count)" type="application/octet-stream" sparkle:edSignature="\(signature)"/>
            </item>
          </channel>
        </rss>

        """
        // Sparkle 2.11 signs exactly the bytes preceding its signature comment.
        let unsigned = Data(xml.utf8)
        let feedSignature = try sign(unsigned, with: signingKey)
        let trailer = "<!-- sparkle-signatures:\nedSignature: \(feedSignature)\nlength: \(unsigned.count)\n-->\n"
        let target = image.deletingLastPathComponent().appendingPathComponent("appcast.xml")
        try Data((xml + trailer).utf8).write(to: target, options: .atomic)
    }
}

@main struct UpdateFeed {
    static func main() {
        do { try Signer.run() }
        catch {
            let reason = (error as? Failure).map(String.init(describing:)) ?? "check the signing identity and input files"
            FileHandle.standardError.write(Data("Cannot sign Sightline updates (\(reason)).\n".utf8))
            exit(1)
        }
    }
}
