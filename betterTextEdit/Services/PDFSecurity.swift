import CommonCrypto
import Foundation

/// A PDF's password protection: PDF's *standard security handler*, read in
/// every form it has taken and written in the current one.
///
/// A protected PDF is an ordinary one whose strings and streams have been
/// enciphered. Its structure — which objects there are, and what refers to what
/// — is in the clear. So protection sits exactly at the edge of the file: an
/// object is deciphered as `PDFFile` reads it and enciphered as a writer puts it
/// out, and nothing in between has to know the document was ever protected.
///
/// There are two passwords. The *user* password opens the document. The *owner*
/// password also lifts the restrictions on it: whether it can be printed,
/// copied from, or changed. Those restrictions are a request rather than a
/// lock — anything that can show the page has already deciphered it — and this
/// honours them all the same. Without the owner password, a document that asks
/// not to be changed isn't.
///
/// Nothing here guesses, or works around, a password. A file that can't be
/// opened with the one it's given stays closed.
struct PDFSecurity: Equatable {
    /// What a document allows someone who only has the user password.
    struct Permissions: OptionSet, Equatable {
        let rawValue: Int32

        static let print = Permissions(rawValue: 1 << 2)
        static let modify = Permissions(rawValue: 1 << 3)
        static let copy = Permissions(rawValue: 1 << 4)
        static let annotate = Permissions(rawValue: 1 << 5)
        static let fillForms = Permissions(rawValue: 1 << 8)
        static let extractForAccessibility = Permissions(rawValue: 1 << 9)
        static let assemble = Permissions(rawValue: 1 << 10)
        static let printInFull = Permissions(rawValue: 1 << 11)

        static let all: Permissions = [
            .print, .modify, .copy, .annotate, .fillForms, .extractForAccessibility, .assemble, .printInFull,
        ]
    }

    private enum Cipher: Equatable {
        case none, rc4, aes128, aes256
    }

    private var key: Data
    private var strings: Cipher
    private var streams: Cipher
    private var enciphersMetadata: Bool
    /// What the document allows, whoever is asking.
    let permissions: Permissions
    /// Whether it was the owner password that opened it.
    let isOwner: Bool

    /// Whether whoever opened this may change it.
    var allowsEditing: Bool { isOwner || permissions.contains(.modify) }

    // MARK: - Opening

    /// The security a file is under, unlocked with `password` — tried as the
    /// owner's first, since that's the one that lifts the restrictions. `nil`
    /// when the password is wrong, or the scheme isn't one of the standard ones.
    ///
    /// `dictionary` is the trailer's `/Encrypt`, with its references resolved.
    static func open(_ dictionary: [String: PDFValue], identifier: Data, password: String) -> PDFSecurity? {
        guard dictionary["Filter"]?.nameValue ?? "Standard" == "Standard",
              let revision = dictionary["R"]?.intValue,
              let version = dictionary["V"]?.intValue,
              let owner = dictionary["O"]?.stringBytes.map({ Data($0) }),
              let user = dictionary["U"]?.stringBytes.map({ Data($0) }),
              let flags = dictionary["P"]?.intValue
        else { return nil }

        let metadata = dictionary["EncryptMetadata"]?.boolValue ?? true
        // Written as a signed number by most and an unsigned one by some.
        let permissions = Permissions(rawValue: Int32(truncatingIfNeeded: flags))

        let strings: Cipher, streams: Cipher
        switch version {
        case 1, 2:
            strings = .rc4
            streams = .rc4
        case 4, 5:
            let filters = dictionary["CF"]?.dictionaryValue ?? [:]
            func cipher(_ entry: String) -> Cipher? {
                let name = dictionary[entry]?.nameValue ?? "Identity"
                guard name != "Identity" else { return Cipher.none }
                switch filters[name]?.dictionaryValue?["CFM"]?.nameValue {
                case "V2": return .rc4
                case "AESV2": return .aes128
                case "AESV3": return .aes256
                case "None": return Cipher.none
                default: return nil
                }
            }
            guard let forStrings = cipher("StrF"), let forStreams = cipher("StmF") else { return nil }
            strings = forStrings
            streams = forStreams
        default:
            return nil
        }

        func security(_ key: Data, isOwner: Bool) -> PDFSecurity {
            PDFSecurity(
                key: key, strings: strings, streams: streams, enciphersMetadata: metadata,
                permissions: permissions, isOwner: isOwner
            )
        }

        if revision >= 5 {
            guard owner.count >= 48, user.count >= 48,
                  let ownerKey = dictionary["OE"]?.stringBytes, let userKey = dictionary["UE"]?.stringBytes
            else { return nil }
            let secret = modern(password)
            let whole = user.prefix(48)
            if hash(secret, owner[32 ..< 40], whole, revision) == owner.prefix(32),
               let key = aes(ownerKey.prefix(32), key: hash(secret, owner[40 ..< 48], whole, revision), encrypt: false) {
                return security(key, isOwner: true)
            }
            if hash(secret, user[32 ..< 40], Data(), revision) == user.prefix(32),
               let key = aes(userKey.prefix(32), key: hash(secret, user[40 ..< 48], Data(), revision), encrypt: false) {
                return security(key, isOwner: false)
            }
            return nil
        }

        guard owner.count >= 32, user.count >= 16 else { return nil }
        let stated = dictionary["Length"]?.intValue ?? 40
        let length = revision == 2 ? 5 : (version == 4 ? 16 : min(max(stated / 8, 5), 16))
        let older = Older(
            owner: owner.prefix(32), user: user, permissions: Int32(truncatingIfNeeded: flags), identifier: identifier,
            revision: revision, length: length, enciphersMetadata: metadata
        )
        if let key = older.key(forUser: older.userPassword(fromOwner: padded(password))) {
            return security(key, isOwner: true)
        }
        return older.key(forUser: padded(password)).map { security($0, isOwner: false) }
    }

    // MARK: - Protecting

    /// New protection: AES with a 256-bit key, which is what Acrobat has
    /// written since version X.
    ///
    /// An empty `user` password is a document anyone can open and only the
    /// owner can change. The owner's is never left empty — a document whose
    /// restrictions an empty password lifts has none.
    static func protect(user: String, owner: String, allowing permissions: Permissions)
        -> (security: PDFSecurity, dictionary: [String: PDFValue]) {
        let key = random(32)
        // Bits the format reserves are ones, except the first two.
        let flags = permissions.rawValue | Int32(bitPattern: 0xFFFF_F0C0)

        let userSecret = modern(user)
        let userSalts = random(16)
        let userEntry = hash(userSecret, userSalts.prefix(8), Data(), 6) + userSalts
        let userKey = aes(key, key: hash(userSecret, userSalts.suffix(8), Data(), 6), encrypt: true) ?? Data()

        let ownerSecret = modern(owner)
        let ownerSalts = random(16)
        let ownerEntry = hash(ownerSecret, ownerSalts.prefix(8), userEntry, 6) + ownerSalts
        let ownerKey = aes(key, key: hash(ownerSecret, ownerSalts.suffix(8), userEntry, 6), encrypt: true) ?? Data()

        // The permissions again, enciphered, so that editing the plain copy
        // shows.
        var check = withUnsafeBytes(of: flags.littleEndian) { Data($0) }
        check.append(Data([0xFF, 0xFF, 0xFF, 0xFF, UInt8(ascii: "T"), UInt8(ascii: "a"), UInt8(ascii: "d"), UInt8(ascii: "b")]))
        check.append(random(4))

        let dictionary: [String: PDFValue] = [
            "Filter": .name("Standard"), "V": .integer(5), "R": .integer(6), "Length": .integer(256),
            "P": .integer(Int(flags)), "EncryptMetadata": .bool(true),
            "U": .string(userEntry), "UE": .string(userKey), "O": .string(ownerEntry), "OE": .string(ownerKey),
            "Perms": .string(crypt(check, kCCAlgorithmAES, key: key, options: kCCOptionECBMode, encrypt: true) ?? Data()),
            "CF": .dictionary(["StdCF": .dictionary([
                "Type": .name("CryptFilter"), "CFM": .name("AESV3"), "AuthEvent": .name("DocOpen"), "Length": .integer(32),
            ])]),
            "StmF": .name("StdCF"), "StrF": .name("StdCF"),
        ]
        let security = PDFSecurity(
            key: key, strings: .aes256, streams: .aes256, enciphersMetadata: true,
            permissions: Permissions(rawValue: flags), isOwner: true
        )
        return (security, dictionary)
    }

    // MARK: - Objects

    func deciphered(_ value: PDFValue, number: Int, generation: Int) -> PDFValue {
        converted(value, number, generation, encrypt: false)
    }

    func enciphered(_ value: PDFValue, number: Int, generation: Int) -> PDFValue {
        converted(value, number, generation, encrypt: true)
    }

    private func converted(_ value: PDFValue, _ number: Int, _ generation: Int, encrypt: Bool) -> PDFValue {
        switch value {
        case let .string(bytes):
            return .string(run(strings, bytes, number, generation, encrypt))

        case let .array(items):
            return .array(items.map { converted($0, number, generation, encrypt: encrypt) })

        case let .dictionary(entries):
            // A signature covers the bytes of the file, itself left out — so
            // it's the one string that's never enciphered.
            let isSignature = entries["ByteRange"] != nil
            return .dictionary(Dictionary(uniqueKeysWithValues: entries.map { key, entry in
                (key, isSignature && key == "Contents" ? entry : converted(entry, number, generation, encrypt: encrypt))
            }))

        case let .stream(stream):
            var dictionary = stream.dictionary.mapValues { converted($0, number, generation, encrypt: encrypt) }
            guard enciphers(stream) else { return .stream(PDFStream(dictionary: dictionary, raw: stream.raw)) }
            let raw = run(streams, stream.raw, number, generation, encrypt)
            dictionary["Length"] = .integer(raw.count)
            return .stream(PDFStream(dictionary: dictionary, raw: raw))

        default:
            return value
        }
    }

    private func enciphers(_ stream: PDFStream) -> Bool {
        let type = stream.dictionary["Type"]?.nameValue
        if type == "XRef" { return false }
        if type == "Metadata", !enciphersMetadata { return false }
        // A stream that names its own filter is asking to be left out: the
        // only name it's ever given in practice is `Identity`.
        return stream.dictionary["Filter"]?.asArray.contains(.name("Crypt")) != true
    }

    private func run(_ cipher: Cipher, _ data: Data, _ number: Int, _ generation: Int, _ encrypt: Bool) -> Data {
        switch cipher {
        case .none:
            return data
        case .rc4:
            return Self.rc4(data, key: objectKey(number, generation, salted: false))
        case .aes128, .aes256:
            let key = cipher == .aes256 ? key : objectKey(number, generation, salted: true)
            if encrypt {
                let vector = Self.random(16)
                return vector + (Self.crypt(
                    data, kCCAlgorithmAES, key: key, vector: vector, options: kCCOptionPKCS7Padding, encrypt: true
                ) ?? Data())
            }
            // Shorter than a vector and one block, there's nothing in it.
            guard data.count >= 32 else { return Data() }
            let vector = Data(data.prefix(16)), body = Data(data.dropFirst(16))
            let whole = body.prefix(body.count - body.count % 16)
            return Self.crypt(whole, kCCAlgorithmAES, key: key, vector: vector, options: kCCOptionPKCS7Padding, encrypt: false)
                // Some writers pad wrongly. What's there is still the content.
                ?? Self.crypt(whole, kCCAlgorithmAES, key: key, vector: vector, options: 0, encrypt: false) ?? Data()
        }
    }

    /// Before AES-256, every object had a key of its own, made from the file's
    /// and the object's number.
    private func objectKey(_ number: Int, _ generation: Int, salted: Bool) -> Data {
        var material = key
        material.append(contentsOf: [
            UInt8(truncatingIfNeeded: number), UInt8(truncatingIfNeeded: number >> 8), UInt8(truncatingIfNeeded: number >> 16),
            UInt8(truncatingIfNeeded: generation), UInt8(truncatingIfNeeded: generation >> 8),
        ])
        if salted { material.append(Data("sAlT".utf8)) }
        return Self.md5(material).prefix(min(key.count + 5, 16))
    }

    // MARK: - Revisions 2 to 4

    private struct Older {
        let owner: Data
        let user: Data
        let permissions: Int32
        let identifier: Data
        let revision: Int
        let length: Int
        let enciphersMetadata: Bool

        /// The file's key, if this is the password it was made with.
        func key(forUser password: Data) -> Data? {
            var material = password + owner
            material.append(withUnsafeBytes(of: permissions.littleEndian) { Data($0) })
            material.append(identifier)
            if revision >= 4, !enciphersMetadata { material.append(Data([0xFF, 0xFF, 0xFF, 0xFF])) }
            var key = md5(material)
            if revision >= 3 { for _ in 0 ..< 50 { key = md5(key.prefix(length)) } }
            key = key.prefix(length)

            if revision == 2 { return rc4(padding, key: key) == user.prefix(32) ? key : nil }
            var check = md5(padding + identifier)
            for step in 0 ..< 20 { check = rc4(check, key: Data(key.map { $0 ^ UInt8(step) })) }
            return check == user.prefix(16) ? key : nil
        }

        /// The owner's password doesn't open the file directly. It opens the
        /// entry holding the user's, which does.
        func userPassword(fromOwner password: Data) -> Data {
            var key = md5(password)
            if revision >= 3 { for _ in 0 ..< 50 { key = md5(key) } }
            key = key.prefix(length)
            var secret = owner
            if revision == 2 { return rc4(secret, key: key) }
            for step in (0 ..< 20).reversed() { secret = rc4(secret, key: Data(key.map { $0 ^ UInt8(step) })) }
            return secret
        }
    }

    private static let padding = Data([
        0x28, 0xBF, 0x4E, 0x5E, 0x4E, 0x75, 0x8A, 0x41, 0x64, 0x00, 0x4E, 0x56, 0xFF, 0xFA, 0x01, 0x08,
        0x2E, 0x2E, 0x00, 0xB6, 0xD0, 0x68, 0x3E, 0x80, 0x2F, 0x0C, 0xA9, 0xFE, 0x64, 0x53, 0x69, 0x7A,
    ])

    private static func padded(_ password: String) -> Data {
        let bytes = password.data(using: .isoLatin1) ?? Data(password.utf8)
        return (bytes + padding).prefix(32)
    }

    // MARK: - Revisions 5 and 6

    private static func modern(_ password: String) -> Data {
        Data(password.precomposedStringWithCompatibilityMapping.utf8).prefix(127)
    }

    /// Revision 6's hash, made slow on purpose; revision 5's was a plain
    /// SHA-256, which is why it was replaced within the year.
    private static func hash(_ password: Data, _ salt: Data, _ user: Data, _ revision: Int) -> Data {
        var key = sha(256, password + salt + user)
        guard revision >= 6 else { return key }
        var round = 0
        while true {
            let once = password + key + user
            var repeated = Data(capacity: once.count * 64)
            for _ in 0 ..< 64 { repeated.append(once) }
            let mixed = crypt(
                repeated, kCCAlgorithmAES, key: Data(key.prefix(16)), vector: Data(key.dropFirst(16).prefix(16)),
                options: 0, encrypt: true
            ) ?? Data()
            let which = mixed.prefix(16).reduce(0) { $0 + Int($1) } % 3
            key = sha([256, 384, 512][which], mixed)
            round += 1
            if round >= 64, Int(mixed.last ?? 0) <= round - 32 { return Data(key.prefix(32)) }
        }
    }

    // MARK: - Primitives

    /// One 32-byte key wrapped in another: no padding, and a vector of zeros.
    private static func aes(_ data: Data, key: Data, encrypt: Bool) -> Data? {
        crypt(Data(data), kCCAlgorithmAES, key: key, vector: Data(count: 16), options: 0, encrypt: encrypt)
    }

    private static func rc4(_ data: Data, key: Data) -> Data {
        crypt(data, kCCAlgorithmRC4, key: key, options: 0, encrypt: true) ?? data
    }

    private static func crypt(
        _ data: Data, _ algorithm: Int, key: Data, vector: Data? = nil, options: Int, encrypt: Bool
    ) -> Data? {
        guard !data.isEmpty || options == kCCOptionPKCS7Padding else { return data }
        let input = Data(data), key = Data(key)
        var output = Data(count: input.count + kCCBlockSizeAES128)
        let capacity = output.count
        var written = 0
        let status = output.withUnsafeMutableBytes { out in
            input.withUnsafeBytes { bytes in
                key.withUnsafeBytes { secret in
                    (vector ?? Data(count: 16)).withUnsafeBytes { start in
                        CCCrypt(
                            CCOperation(encrypt ? kCCEncrypt : kCCDecrypt), CCAlgorithm(algorithm), CCOptions(options),
                            secret.baseAddress, key.count, vector == nil ? nil : start.baseAddress,
                            bytes.baseAddress, input.count, out.baseAddress, capacity, &written
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return output.prefix(written)
    }

    private static func md5(_ data: Data) -> Data {
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        let input = [UInt8](data)
        // Broken for anything new, and the only thing that opens anything old.
        CC_MD5(input, CC_LONG(input.count), &digest)
        return Data(digest)
    }

    private static func sha(_ bits: Int, _ data: Data) -> Data {
        var digest = [UInt8](repeating: 0, count: bits / 8)
        let input = [UInt8](data)
        switch bits {
        case 384: CC_SHA384(input, CC_LONG(input.count), &digest)
        case 512: CC_SHA512(input, CC_LONG(input.count), &digest)
        default: CC_SHA256(input, CC_LONG(input.count), &digest)
        }
        return Data(digest)
    }

    private static func random(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0 ..< count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }
}
