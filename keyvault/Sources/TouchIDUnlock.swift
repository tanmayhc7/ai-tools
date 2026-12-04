import Foundation
import CryptoKit
import LocalAuthentication
import Security

/// Something that can do P-256 key agreement. In the app it is a key inside the Mac's Secure
/// Enclave that only works after a fingerprint; in tests it is an ordinary software key.
protocol TouchIDKeyAgreement {
    var publicKey: P256.KeyAgreement.PublicKey { get }
    func sharedSecret(with other: P256.KeyAgreement.PublicKey) throws -> SharedSecret
}

extension P256.KeyAgreement.PrivateKey: TouchIDKeyAgreement {
    func sharedSecret(with other: P256.KeyAgreement.PublicKey) throws -> SharedSecret {
        try sharedSecretFromKeyAgreement(with: other)
    }
}

extension SecureEnclave.P256.KeyAgreement.PrivateKey: TouchIDKeyAgreement {
    func sharedSecret(with other: P256.KeyAgreement.PublicKey) throws -> SharedSecret {
        try sharedSecretFromKeyAgreement(with: other)
    }
}

/// What is saved in `touchid.json`. Nothing in it is useful without this Mac's Secure Enclave
/// and an enrolled fingerprint: the vault key is sealed to a Secure Enclave key.
struct TouchIDEnrollment: Codable, Equatable {
    var version = 1
    var enclaveKey: Data        // opaque blob; only this Mac's Secure Enclave can use it
    var ephemeralPublic: Data   // the other half of the key agreement
    var sealedKey: Data         // the vault key, AES-GCM sealed
    var vaultSalt: Data         // ties the enrollment to one vault file (and password)
    var passwordAt: Date        // last time the master password was typed
    var bootTime: Double        // the Mac's boot time at that moment
}

enum TouchIDError: LocalizedError {
    case unavailable, notEnrolled, needsPassword(String), failed
    var errorDescription: String? {
        switch self {
        case .unavailable: return "Touch ID isn't available on this Mac."
        case .notEnrolled: return "Touch ID unlock is not set up."
        case .needsPassword(let why): return why
        case .failed: return "Touch ID couldn't unlock the vault. Use your master password."
        }
    }
}

enum TouchIDUnlock {
    /// Touch ID stops working after this long without the master password, and after a restart.
    static let passwordEvery: TimeInterval = 7 * 24 * 3600
    private static let info = Data("keyvault-touchid-v1".utf8)

    static var fileURL: URL { VaultStore.directoryURL.appendingPathComponent("touchid.json") }

    static var hardwareAvailable: Bool {
        var err: NSError?
        return SecureEnclave.isAvailable
            && LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err)
    }

    static func bootTime() -> Double {
        var tv = timeval(); var size = MemoryLayout<timeval>.size
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        guard sysctl(&mib, 2, &tv, &size, nil, 0) == 0 else { return 0 }
        return Double(tv.tv_sec) + Double(tv.tv_usec) / 1e6
    }

    // MARK: Pure parts (tested with a software key)

    private static func wrapKey(_ shared: SharedSecret, salt: Data) -> SymmetricKey {
        shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt, sharedInfo: info, outputByteCount: 32)
    }

    static func seal(vaultKey: SymmetricKey, vaultSalt: Data, to device: TouchIDKeyAgreement,
                     enclaveBlob: Data, now: Date = Date(), boot: Double = bootTime()) throws -> TouchIDEnrollment {
        let ephemeral = P256.KeyAgreement.PrivateKey()
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: device.publicKey)
        let raw = vaultKey.withUnsafeBytes { Data($0) }
        let box = try AES.GCM.seal(raw, using: wrapKey(shared, salt: vaultSalt), authenticating: vaultSalt)
        guard let combined = box.combined else { throw TouchIDError.failed }
        return TouchIDEnrollment(enclaveKey: enclaveBlob, ephemeralPublic: ephemeral.publicKey.rawRepresentation,
                                 sealedKey: combined, vaultSalt: vaultSalt, passwordAt: now, bootTime: boot)
    }

    /// Why the master password is needed instead, or nil if Touch ID may be tried.
    static func passwordReason(_ e: TouchIDEnrollment, currentSalt: Data, now: Date = Date(),
                               boot: Double = bootTime()) -> String? {
        if e.vaultSalt != currentSalt { return "Your vault or password changed. Enter your master password once to use Touch ID again." }
        if abs(e.bootTime - boot) > 1 { return "Your Mac restarted. Enter your master password once to use Touch ID again." }
        if now.timeIntervalSince(e.passwordAt) > passwordEvery || now < e.passwordAt {
            return "It's been a week since you used your master password. Enter it once to keep it fresh in your memory."
        }
        return nil
    }

    static func open(_ e: TouchIDEnrollment, with device: TouchIDKeyAgreement) throws -> SymmetricKey {
        let pub = try P256.KeyAgreement.PublicKey(rawRepresentation: e.ephemeralPublic)
        let shared = try device.sharedSecret(with: pub)
        let box = try AES.GCM.SealedBox(combined: e.sealedKey)
        let raw = try AES.GCM.open(box, using: wrapKey(shared, salt: e.vaultSalt), authenticating: e.vaultSalt)
        guard raw.count == 32 else { throw TouchIDError.failed }
        return SymmetricKey(data: raw)
    }

    // MARK: Storage

    static func load() -> TouchIDEnrollment? {
        guard let data = try? VaultStore.readCapped(fileURL) else { return nil }
        return try? JSONDecoder().decode(TouchIDEnrollment.self, from: data)
    }

    static func save(_ e: TouchIDEnrollment) throws {
        let data = try JSONEncoder().encode(e)
        try data.write(to: fileURL, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    static func remove() { try? FileManager.default.removeItem(at: fileURL) }

    // MARK: Secure Enclave

    /// Creates a new Secure Enclave key that needs a currently enrolled fingerprint for every use.
    /// Adding or removing a fingerprint in System Settings makes it unusable, by design.
    static func newEnclaveKey() throws -> SecureEnclave.P256.KeyAgreement.PrivateKey {
        guard hardwareAvailable else { throw TouchIDError.unavailable }
        var err: Unmanaged<CFError>?
        guard let ac = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                                       [.privateKeyUsage, .biometryCurrentSet], &err)
        else { throw TouchIDError.unavailable }
        return try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: ac)
    }

    /// Re-seals the vault key under the existing Secure Enclave key (no fingerprint needed:
    /// sealing only uses the public half), or a new one if there isn't one yet.
    static func enroll(vaultKey: SymmetricKey, vaultSalt: Data, refreshPasswordTime: Bool) throws {
        let existing = load()
        let device: SecureEnclave.P256.KeyAgreement.PrivateKey
        if let existing, let k = try? SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: existing.enclaveKey) {
            device = k
        } else {
            device = try newEnclaveKey()
        }
        var e = try seal(vaultKey: vaultKey, vaultSalt: vaultSalt, to: device, enclaveBlob: device.dataRepresentation)
        if !refreshPasswordTime, let existing { e.passwordAt = existing.passwordAt; e.bootTime = existing.bootTime }
        try save(e)
    }

    /// Shows the Touch ID prompt, then unseals the vault key.
    static func unlockWithFingerprint(_ e: TouchIDEnrollment) async throws -> SymmetricKey {
        let context = LAContext()
        context.localizedCancelTitle = "Use Password"
        do {
            _ = try await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,
                                                 localizedReason: "unlock your KeyVault")
        } catch let err as LAError where [.userCancel, .appCancel, .systemCancel, .userFallback].contains(err.code) {
            throw CancellationError()
        }
        do {
            let device = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: e.enclaveKey,
                                                                        authenticationContext: context)
            return try open(e, with: device)
        } catch {
            // Usually: fingerprints were added or removed, so the enclave key was invalidated.
            remove()
            throw TouchIDError.needsPassword("Touch ID was reset because your fingerprints changed. Enter your master password, then turn Touch ID on again in Settings.")
        }
    }
}
