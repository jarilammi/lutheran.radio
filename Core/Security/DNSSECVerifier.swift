//
//  DNSSECVerifier.swift
//  Core
//
//  Created by Jari Lammi on 30.10.2026.
//
//  Local DNSSEC verification for a positive RRset (RFC 4034 / RFC 4035).
//
//  Used only after the system validator produced zero callbacks. A delivered
//  non-Secure status never reaches this file. The AD bit is not an input.
//  Signature times use the device clock as given. ``maxAllowedTimeSkew`` and the
//  certificate transition window do not stretch an RRSIG. A response `Date`
//  that is still inside the signature does not make that device clock current.
//  When a well-formed RRSIG is rejected only for that reason, and that `Date`
//  is more than ``maxAllowedTimeSkew`` from the device clock, the walk records
//  the disagreement and still returns a failed verification.
//
//  Algorithms this chain uses: RSA-SHA256 (8) and ECDSA P-256 (13). An RSA
//  modulus shorter than 2048 bits verifies only when the RRSIG signer is `eu`.
//  That zone's signing key is 1024 bits and signs the `lutheranradio.eu` DS.
//  Every other signer, including the root, requires at least 2048 bits. A
//  modulus shorter than 1024 bits fails for every signer. Leading zero octets
//  in the RFC 3110 modulus do not count: the same octets are removed before
//  the key is built, so padding a short modulus out to 256 bytes does not
//  raise it to the 2048-bit floor.
//
//  An RRSIG Labels value equals the owner label count, or is one less when
//  the signed name is a single wildcard label. `*.example` covers `www.example`
//  and does not cover `a.b.example`. A wider gap is rejected. The signed name
//  must sit in the signer zone. This walker does not evaluate NSEC, so it does
//  not treat that wider gap as a deeper match.
//
//  A root trust anchor is suppressed after the signed root DNSKEY set shows
//  that same key with the REVOKE bit set and that key signs the set. The
//  bytes in ``SecurityConfiguration/ianaRootTrustAnchors`` stay. There is no
//  hold-down and no trust-anchor add. A revoked key is not returned, so it
//  cannot validate a child DS or any other RRset. An anchor with `trustUntil`
//  also stops matching at that instant, and that instant is not the revoke signal.
//
//  An RRSIG key tag is not unique. Verification tries every key in the list
//  it was given that shares the tag and algorithm, and fails that signature
//  only after each of those keys has been tried. A key that was not in the
//  list is not added. Root-anchor retirement still passes the revoked key
//  alone, so another anchor's signature cannot retire it.
//
//  One ``DNSSECWalk`` uses one fetcher and keeps that fetcher's cached messages.
//  ``DNSSECResolverWalk`` abandons the walk when the signature or the chain
//  does not verify, and starts a new walk bound to the next pinned resolver
//  alone. A verified RRset stops, including one that omits the expected model.
//  The resolvers' RRsets are not merged. The first host is
//  ``security.cloudflare-dns.com``. The last walk is ``dns.quad9.net``
//  alone. The AD bit is not an input.
//  Each ``PinnedDoHFetcher`` reuses one ephemeral URLSession per resolver host
//  for that walk. ``DNSSECResolverWalk`` finishes those sessions when the
//  attempt returns, before the next fetcher runs. `requiresDNSSECValidation`
//  stays unset on that session.
//
//  Stream addresses use the same DoH walk. When that walk returns no
//  acceptable message, ``DNSSECLocalVerification/verifiedAddresses(forHost:)``
//  asks the authoritative servers. A verified DoH set, including an empty
//  one, stops. A signature or chain failure stays empty. Trust stays with
//  ``DNSSECWalk``.
//
//  - SeeAlso: ``DNSSECWalk``, ``DNSSECResolverWalk``, ``RetiredRootAnchorStore``,
//    ``SecurityConfiguration/ianaRootTrustAnchors``,
//    ``<doc:Security-Invariants>`` Invariant 1 and Invariant 5
//

import CryptoKit
import Foundation
import Network
@unsafe @preconcurrency import Security

/// One IANA KeyDigest. Values live only in ``SecurityConfiguration``.
///
/// `validFrom` is the first instant the digest may be used. `trustUntil`, when
/// set, is the first instant it is refused. `nil` means no compiled end.
/// Neither value is the RFC 5011 revoke signal.
///
/// - SeeAlso: ``SecurityConfiguration/ianaRootTrustAnchors``,
///   ``<doc:Security-Invariants>`` Invariant 5
public struct DNSSECTrustAnchor: Sendable, Equatable {
    public var keyTag: UInt16
    public var algorithm: UInt8
    public var digestType: UInt8
    public var digest: Data
    /// Unix seconds on the device clock. The digest may be used at this instant.
    ///
    /// This is not the date that key took over signing the root DNSKEY set.
    public var validFrom: TimeInterval
    /// Unix seconds on the device clock. The anchor is not accepted at this
    /// instant or after.
    ///
    /// This is not ``validFrom``, not the 11 October 2026 signing change, and
    /// not the RFC 5011 signal. `nil` means no compiled end.
    /// ``SecurityConfiguration/maxAllowedTimeSkew`` and the certificate
    /// transition window do not move this instant.
    public var trustUntil: TimeInterval?

    /// - Parameters:
    ///   - trustUntil: Compiled end, in Unix seconds on the device clock.
    ///     The default `nil` means the digest has no compiled end.
    public init(
        keyTag: UInt16,
        algorithm: UInt8,
        digestType: UInt8,
        digest: Data,
        validFrom: TimeInterval,
        trustUntil: TimeInterval? = nil
    ) {
        self.keyTag = keyTag
        self.algorithm = algorithm
        self.digestType = digestType
        self.digest = digest
        self.validFrom = validFrom
        self.trustUntil = trustUntil
    }
}

/// One verified address. The retry path connects only to these bytes.
public struct VerifiedSocketAddress: Sendable, Equatable, Hashable {
    public enum Family: Sendable, Equatable, Hashable {
        case v4
        case v6
    }

    public var family: Family
    public var raw: Data
    public var presentation: String
}

/// DNS wire bytes plus the HTTP `Date` of the response that carried them.
///
/// `responseDate` is nil when that header is missing, or when the bytes did not
/// come from HTTP. ``DNSSECCrypto/signatureIsCurrent(inception:expiration:now:)``
/// does not read it. A date inside the signature does not accept a device clock
/// that is outside the signature.
///
/// - SeeAlso: ``DNSSECWalk``, ``PinnedDoHFetcher``, ``<doc:Security-Invariants>`` Invariant 1
struct DNSWireDelivery: Sendable, Equatable {
    var message: Data
    /// HTTP `Date` of the response that carried ``message``.
    var responseDate: Date?
}

/// Supplies DNS wire bytes for one query. Production posts them to pinned DoH.
/// ``AuthoritativeDNSFetcher`` may open port 53 and still returns only wire
/// bytes. Tests return fixtures. Trust stays with ``DNSSECWalk``.
protocol DNSWireFetching: Sendable {
    func response(toQuery wire: Data) async -> DNSWireDelivery?
}

/// Outcome of a TXT lookup.
///
/// `.verified` is a TXT RRset that was present and whose signature checked.
/// The name set is empty only when that present RRset parses to no tokens.
/// A missing RRset is `.failed`. This walker does not prove absence: there is
/// no NSEC or NSEC3 check, so a missing set stays a temporary failure.
enum DNSSECVerifiedTXT: Sendable, Equatable {
    case verified(Set<String>)
    case failed
}

/// Raw TXT character-strings from a verified RRset, grouped by record.
///
/// Used only by the informational service-status lookup. The security-model
/// allow-list continues to use ``DNSSECVerifiedTXT``.
enum DNSSECVerifiedTXTStrings: Sendable, Equatable {
    case verified([[String]])
    case failed
}

enum DNSSECCrypto {
    static let rsaSHA256: UInt8 = 8
    static let ecdsaP256SHA256: UInt8 = 13
    /// Absolute RSA floor, 1024 bits. Only the RRSIG signer `eu` may use a modulus this short.
    static let minimumRSAModulusBytes = 128
    /// RSA floor for every signer other than `eu`, 2048 bits.
    static let standardRSAModulusBytes = 256

    static func keyTag(_ rdata: Data) -> UInt16 {
        var accumulator: UInt32 = 0
        for (index, byte) in rdata.enumerated() {
            if index & 1 == 1 {
                accumulator += UInt32(byte)
            } else {
                accumulator += UInt32(byte) << 8
            }
        }
        accumulator += (accumulator >> 16) & 0xFFFF
        return UInt16(truncatingIfNeeded: accumulator & 0xFFFF)
    }

    static func dsDigest(owner: DNSName, dnskeyRdata: Data) -> Data {
        var material = owner.canonicalWire
        material.append(dnskeyRdata)
        return Data(SHA256.hash(data: material))
    }

    /// Canonical bytes an RRSIG signs (RFC 4034 §6). The signature itself is not included.
    ///
    /// `labels` is the RRSIG Labels field. It may equal ``DNSName/labelCount`` or
    /// be one less, for a single wildcard label. A wider gap returns nil: this
    /// walker does not evaluate NSEC, and `*.example` does not cover `a.b.example`.
    /// The reconstructed name must be in `signer`'s zone.
    ///
    /// - Parameters:
    ///   - owner: Owner name on the answer. Wildcard expansion may already have replaced `*`.
    ///   - type: Covered RR type.
    ///   - algorithm: DNSSEC algorithm number stored in the RRSIG prefix. Not checked here.
    ///   - labels: RRSIG Labels field. Does not count a wildcard asterisk.
    ///   - originalTTL: Original TTL from the RRSIG.
    ///   - expiration: RRSIG expiration, unix seconds.
    ///   - inception: RRSIG inception, unix seconds. Must be less than or equal to `expiration`.
    ///   - keyTag: RRSIG key tag.
    ///   - signer: RRSIG signer name. The signed owner must be in this zone.
    ///   - rdatas: Covered RDATA, one element per RR. Each must fit in a 16-bit length.
    /// - Returns: Canonical signed bytes, or nil when the time order, label gap, zone, or RDATA length is unacceptable.
    /// - SeeAlso: ``verify(algorithm:publicKey:signature:message:signer:)``, ``<doc:Security-Invariants>`` Invariant 2
    static func signedMaterial(
        owner: DNSName,
        type: UInt16,
        algorithm: UInt8,
        labels: UInt8,
        originalTTL: UInt32,
        expiration: UInt32,
        inception: UInt32,
        keyTag: UInt16,
        signer: DNSName,
        rdatas: [Data]
    ) -> Data? {
        guard inception <= expiration else { return nil }
        guard let signedOwner = signedOwnerName(owner: owner, labels: labels),
              signedOwner.isInZone(signer) else {
            return nil
        }
        var prefix = Data()
        prefix.appendU16(type)
        prefix.append(algorithm)
        prefix.append(labels)
        prefix.appendU32(originalTTL)
        prefix.appendU32(expiration)
        prefix.appendU32(inception)
        prefix.appendU16(keyTag)
        prefix.append(signer.canonicalWire)
        var records: [Data] = []
        records.reserveCapacity(rdatas.count)
        for rdata in rdatas {
            guard rdata.count <= Int(UInt16.max) else { return nil }
            var record = signedOwner.canonicalWire
            record.appendU16(type)
            record.appendU16(DNSType.internet)
            record.appendU32(originalTTL)
            record.appendU16(UInt16(rdata.count))
            record.append(rdata)
            records.append(record)
        }
        records.sort { $0.lexicographicallyPrecedes($1) }
        var out = prefix
        for record in records {
            out.append(record)
        }
        return out
    }

    static func signatureIsCurrent(inception: UInt32, expiration: UInt32, now: TimeInterval) -> Bool {
        guard inception <= expiration else { return false }
        guard now >= 0, now <= Double(UInt32.max) else { return false }
        let nowSeconds = UInt32(now)
        return nowSeconds >= inception && nowSeconds <= expiration
    }

    /// Checks one DNSSEC signature.
    ///
    /// Algorithm 13 ignores `signer`. Algorithm 8 applies the modulus floors in the file header:
    /// 1024 bits only for the signer `eu`, and 2048 bits for every other signer.
    /// Leading zero octets in the RFC 3110 modulus are ignored.
    ///
    /// - Parameters:
    ///   - algorithm: DNSSEC algorithm number. 8 and 13 are the accepted values.
    ///   - publicKey: RFC 3110 RSA public key, or the raw 64-byte P-256 point.
    ///   - signature: RRSIG signature bytes.
    ///   - message: Canonical signed material (RFC 4034 §6).
    ///   - signer: RRSIG signer name. The 1024-bit RSA exception is the name `eu` alone.
    /// - Returns: `true` when the signature checks and the RSA modulus policy allows the key.
    /// - SeeAlso: ``DNSSECWalk``, ``<doc:Security-Invariants>`` Invariant 2
    static func verify(
        algorithm: UInt8,
        publicKey: Data,
        signature: Data,
        message: Data,
        signer: DNSName
    ) -> Bool {
        switch algorithm {
        case ecdsaP256SHA256:
            return verifyP256(publicKey: publicKey, signature: signature, message: message)
        case rsaSHA256:
            return verifyRSA(publicKey: publicKey, signature: signature, message: message, signer: signer)
        default:
            return false
        }
    }

    /// Owner name an RRSIG actually covers (RFC 4034 §3.1.3, RFC 4035 §5.3.2).
    ///
    /// The Labels field does not count a wildcard asterisk. An exact name has
    /// `labels == owner.labelCount`. One wildcard label has a gap of one:
    /// `*.example` and the expanded name `www.example` both carry Labels 1
    /// under the zone `example`. A gap larger than one is not a single wildcard.
    /// `*.example` does not synthesize `a.b.example`. This walker does not
    /// evaluate NSEC, so that wider gap is rejected rather than authenticated.
    ///
    /// - Parameters:
    ///   - owner: Name on the answer, already expanded when a wildcard matched.
    ///   - labels: RRSIG Labels field.
    /// - Returns: `owner` when the gap is zero, or `*` plus the rightmost `labels`
    ///   labels when the gap is one. Nil when `labels` exceeds the owner or the gap is wider.
    /// - SeeAlso: ``signedMaterial(owner:type:algorithm:labels:originalTTL:expiration:inception:keyTag:signer:rdatas:)``,
    ///   ``<doc:Security-Invariants>`` Invariant 2
    private static func signedOwnerName(owner: DNSName, labels: UInt8) -> DNSName? {
        let count = owner.labelCount
        let signedLabels = Int(labels)
        if signedLabels > count { return nil }
        let replaced = count - signedLabels
        if replaced == 0 { return owner }
        // One wildcard label replaces exactly one label (RFC 4592). A root
        // wildcard is the name `*` (Labels 0) and covers a single label only.
        if replaced > 1 { return nil }
        let tail = Array(owner.labels.suffix(signedLabels))
        return DNSName(labels: [Data("*".utf8)] + tail)
    }

    private static func verifyP256(publicKey: Data, signature: Data, message: Data) -> Bool {
        guard publicKey.count == 64, signature.count == 64 else { return false }
        var x963 = Data([0x04])
        x963.append(publicKey)
        guard let key = try? P256.Signing.PublicKey(x963Representation: x963),
              let parsed = try? P256.Signing.ECDSASignature(rawRepresentation: signature) else {
            return false
        }
        return key.isValidSignature(parsed, for: message)
    }

    private static func verifyRSA(publicKey: Data, signature: Data, message: Data, signer: DNSName) -> Bool {
        guard let (exponent, modulus) = rfc3110(publicKey),
              rsaModulusIsAllowed(modulus, signer: signer) else {
            return false
        }
        let der = pkcs1PublicKey(modulus: modulus, exponent: exponent)
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPublic,
        ]
        // SAFETY: SecKeyCreateWithData borrows `der` for the call and returns a +1 key.
        // The modulus floor is 2048 bits, except the signer `eu`, which may use 1024 bits.
        // ``derInteger(_:)`` drops leading zero octets when it encodes the INTEGER.
        // ``rsaModulusIsAllowed(_:signer:)`` only counts them.
        guard let key = SecKeyCreateWithData(der as CFData, attributes as CFDictionary, nil) else {
            return false
        }
        // SAFETY: SecKeyVerifySignature hashes `message` with SHA-256 (PKCS#1 v1.5). DNSSEC algorithm 8 is that hash.
        return SecKeyVerifySignature(
            key,
            .rsaSignatureMessagePKCS1v15SHA256,
            message as CFData,
            signature as CFData,
            nil
        )
    }

    /// Significant octet length of an unsigned RFC 3110 modulus.
    ///
    /// Leading `0x00` bytes do not add strength. ``derInteger(_:)`` removes them
    /// before `SecKeyCreateWithData`, so a 1024-bit modulus padded out to 256
    /// bytes is still 128 significant octets. Counting the padded length would
    /// let that key pass the 2048-bit floor.
    ///
    /// - Parameter modulus: RFC 3110 modulus bytes, which may include leading zeros.
    /// - Returns: Octet length after those zeros. Zero when every byte is zero.
    /// - SeeAlso: ``rsaModulusIsAllowed(_:signer:)``, ``<doc:Security-Invariants>`` Invariant 2
    private static func significantModulusOctets(_ modulus: Data) -> Int {
        var index = 0
        while index < modulus.count, modulus[index] == 0 {
            index += 1
        }
        return modulus.count - index
    }

    /// RFC 3110 length after leading zeros. A 1024-bit modulus is 128 significant
    /// bytes. A 2048-bit modulus is 256. Padding does not raise a shorter modulus
    /// to either floor.
    ///
    /// - Parameters:
    ///   - modulus: RFC 3110 modulus bytes.
    ///   - signer: RRSIG signer. Only `eu` may use a modulus of 128 to 255 significant bytes.
    /// - Returns: `true` when the significant length meets the floor for `signer`.
    /// - SeeAlso: ``significantModulusOctets(_:)``, ``<doc:Security-Invariants>`` Invariant 2
    private static func rsaModulusIsAllowed(_ modulus: Data, signer: DNSName) -> Bool {
        let octets = significantModulusOctets(modulus)
        if octets >= standardRSAModulusBytes { return true }
        return octets >= minimumRSAModulusBytes && signerAllowsShortRSA(signer)
    }

    /// The short-key exception is the zone name `eu`, not a name under that zone.
    private static func signerAllowsShortRSA(_ signer: DNSName) -> Bool {
        guard signer.labels.count == 1, let label = signer.labels.first else { return false }
        return label == Data("eu".utf8)
    }

    private static func rfc3110(_ key: Data) -> (exponent: Data, modulus: Data)? {
        guard let first = key.first else { return nil }
        let exponentLength: Int
        let exponentStart: Int
        if first == 0 {
            guard key.count >= 3 else { return nil }
            exponentLength = (Int(key[1]) << 8) | Int(key[2])
            exponentStart = 3
        } else {
            exponentLength = Int(first)
            exponentStart = 1
        }
        let modulusStart = exponentStart + exponentLength
        guard exponentLength > 0, modulusStart < key.count else { return nil }
        let exponent = key.subdata(in: exponentStart..<modulusStart)
        let modulus = key.subdata(in: modulusStart..<key.count)
        guard !modulus.isEmpty else { return nil }
        return (exponent, modulus)
    }

    private static func pkcs1PublicKey(modulus: Data, exponent: Data) -> Data {
        let body = derInteger(modulus) + derInteger(exponent)
        return derTLV(tag: 0x30, content: body)
    }

    /// DER INTEGER of an unsigned magnitude.
    ///
    /// Leading `0x00` octets are not part of the integer. A high bit still needs
    /// a sign byte so the INTEGER stays positive. The encoded value is a new
    /// buffer. `Data.removeFirst()` followed by `insert(_:at:)` traps in
    /// `Data.InlineSlice.replaceSubrange` when the modulus has a leading zero,
    /// which is the padded 2048-bit key.
    ///
    /// - Parameter bytes: Unsigned integer octets. An empty input encodes an empty INTEGER.
    /// - Returns: A DER INTEGER TLV.
    /// - SeeAlso: ``rsaModulusIsAllowed(_:signer:)``, ``<doc:Security-Invariants>`` Invariant 2
    private static func derInteger(_ bytes: Data) -> Data {
        var start = 0
        while start + 1 < bytes.count, bytes[start] == 0 {
            start += 1
        }
        var magnitude = Data()
        let bodyCount = bytes.count - start
        let needsSignByte = bodyCount > 0 && (bytes[start] & 0x80) != 0
        magnitude.reserveCapacity(bodyCount + (needsSignByte ? 1 : 0))
        if needsSignByte {
            magnitude.append(0)
        }
        if bodyCount > 0 {
            magnitude.append(bytes.subdata(in: start..<bytes.count))
        }
        return derTLV(tag: 0x02, content: magnitude)
    }

    private static func derTLV(tag: UInt8, content: Data) -> Data {
        var out = Data([tag])
        let length = content.count
        if length < 128 {
            out.append(UInt8(length))
        } else if length <= 0xFF {
            out.append(0x81)
            out.append(UInt8(length))
        } else {
            out.append(0x82)
            out.append(UInt8((length >> 8) & 0xFF))
            out.append(UInt8(length & 0xFF))
        }
        out.append(content)
        return out
    }
}

private struct ParsedRRSIG {
    var typeCovered: UInt16
    var algorithm: UInt8
    var labels: UInt8
    var originalTTL: UInt32
    var expiration: UInt32
    var inception: UInt32
    var keyTag: UInt16
    var signer: DNSName
    var signature: Data

    init?(record: DNSRR, message: Data) {
        let rdata = record.rdata
        guard rdata.count > 18 else { return nil }
        typeCovered = UInt16(rdata[0]) << 8 | UInt16(rdata[1])
        algorithm = rdata[2]
        labels = rdata[3]
        originalTTL = readU32(rdata, 4)
        expiration = readU32(rdata, 8)
        inception = readU32(rdata, 12)
        keyTag = UInt16(rdata[16]) << 8 | UInt16(rdata[17])
        var nameOffset = record.rdataOffset + 18
        guard nameOffset <= message.count,
              let signerName = DNSName.parse(message: message, offset: &nameOffset) else {
            return nil
        }
        let signatureStart = nameOffset - record.rdataOffset
        guard signatureStart >= 18, signatureStart <= rdata.count else { return nil }
        signature = rdata.subdata(in: signatureStart..<rdata.count)
        guard !signature.isEmpty else { return nil }
        signer = signerName
    }
}

private struct DNSKEYRecord {
    var rdata: Data
    var flags: UInt16
    var protocolNumber: UInt8
    var algorithm: UInt8
    var publicKey: Data
    var keyTag: UInt16

    /// RFC 4034 zone-key flag (bit 7).
    static let zoneFlag: UInt16 = 0x0100
    /// RFC 5011 REVOKE flag (bit 8). Clearing it for an anchor comparison uses a copy.
    static let revokeFlag: UInt16 = 0x0080

    var isZoneKey: Bool { (flags & Self.zoneFlag) != 0 && protocolNumber == 3 }
    var isRevoked: Bool { (flags & Self.revokeFlag) != 0 }

    /// Copy of `rdata` with the REVOKE bit cleared.
    ///
    /// The published rdata stays intact. The signature covers those bytes, and
    /// the RRSIG key tag is the tag of the revoked rdata, not of this copy.
    static func rdataClearingRevokeBit(_ rdata: Data) -> Data? {
        guard rdata.count >= 2 else { return nil }
        var copy = Data(rdata)
        let flags = UInt16(copy[0]) << 8 | UInt16(copy[1])
        let cleared = flags & ~revokeFlag
        copy[0] = UInt8(cleared >> 8)
        copy[1] = UInt8(cleared & 0xFF)
        return copy
    }

    init?(rdata: Data) {
        guard rdata.count >= 5 else { return nil }
        flags = UInt16(rdata[0]) << 8 | UInt16(rdata[1])
        protocolNumber = rdata[2]
        algorithm = rdata[3]
        publicKey = rdata.subdata(in: 4..<rdata.count)
        guard !publicKey.isEmpty else { return nil }
        keyTag = DNSSECCrypto.keyTag(rdata)
        self.rdata = rdata
    }
}

private func readU32(_ data: Data, _ offset: Int) -> UInt32 {
    UInt32(data[offset]) << 24
        | UInt32(data[offset + 1]) << 16
        | UInt32(data[offset + 2]) << 8
        | UInt32(data[offset + 3])
}

private enum ZoneAuthentication {
    case keys([DNSKEYRecord])
    /// A message arrived and the signature or the chain did not verify.
    case unverified
    /// No acceptable message. The fetcher already skipped resolvers for pin, transport, and shape.
    case unavailable
}

/// Why one walk stopped. ``DNSSECResolverWalk`` continues only after ``unverified``.
private enum DNSSECWalkAttempt<Value: Sendable>: Sendable {
    case verified(Value)
    case unverified
    case unavailable
}

private enum RRsetCheck {
    case passed
    case unverified
    case unavailable
}

private enum AddressOutcome {
    case absent
    case verified([Data])
    case unverified
    case unavailable
}

/// Digests of root trust anchors that have self-revoked.
///
/// A digest is added only after ``DNSSECWalk`` sees that key in one root DNSKEY
/// message with the REVOKE bit set, a copy of the rdata with the bit cleared
/// matches the anchor, the published key is still a zone key, and an RRSIG over
/// every DNSKEY rdata in the answer verifies under that revoked key alone.
/// A signature from a different anchor does not retire it. Copy the DNSKEY rdata
/// before clearing the REVOKE bit: the signature covers the published bytes.
///
/// The actor only grows. There is no un-retire, no hold-down, and no trust-anchor
/// add. ``shared`` reads and writes `UserDefaults.standard` under
/// `retiredRootAnchorDigests` (raw concatenation of 32-byte digests). A length
/// that is not a multiple of 32 is empty. ``memory()`` keeps the set in the actor
/// and does not touch `UserDefaults`. The store does not call ``DNSSECWalk``.
/// The main app and the widget extension each learn from the signed set their
/// own process fetches. This is not the app-group suite and it is not
/// `lastSecurityValidation`.
///
/// - SeeAlso: ``SecurityConfiguration/ianaRootTrustAnchors``, ``DNSSECWalk``,
///   ``<doc:Security-Invariants>`` Invariant 5
actor RetiredRootAnchorStore {
    /// `UserDefaults` key for the concatenated digests. Not `lastSecurityValidation`.
    static let storageKey = "retiredRootAnchorDigests"

    /// Process-local store. The main app and the widget extension do not share it.
    static let shared = RetiredRootAnchorStore(defaults: .standard)

    /// In-memory store for tests. Does not read or write `UserDefaults`.
    static func memory() -> RetiredRootAnchorStore {
        RetiredRootAnchorStore(defaults: nil)
    }

    private let defaults: UserDefaults?
    private var memoryDigests: [Data] = []

    /// - Parameter defaults: Persistence suite. `nil` keeps the set in the actor.
    ///   Production uses ``shared``. A test suite must not be `UserDefaults.standard`
    ///   or the app-group suite.
    init(defaults: UserDefaults?) {
        self.defaults = defaults
        if let defaults {
            memoryDigests = Self.digests(from: defaults.data(forKey: Self.storageKey))
        }
    }

    /// `true` when `digest` matches a stored digest.
    ///
    /// Comparison uses ``CertificateFingerprint/constantTimeMatches(_:)``.
    func suppresses(_ digest: Data) -> Bool {
        guard let candidate = Self.fingerprint(digest) else { return false }
        for stored in memoryDigests {
            guard let pinned = Self.fingerprint(stored) else { continue }
            if candidate.constantTimeMatches(pinned) {
                return true
            }
        }
        return false
    }

    /// Appends digests that are not already stored. A length other than 32 is ignored.
    func retire(_ digests: [Data]) {
        var changed = false
        for digest in digests {
            guard Self.fingerprint(digest) != nil, !suppresses(digest) else { continue }
            memoryDigests.append(digest)
            changed = true
        }
        guard changed, let defaults else { return }
        var blob = Data()
        blob.reserveCapacity(memoryDigests.count * CertificateFingerprint.byteCount)
        for digest in memoryDigests {
            blob.append(digest)
        }
        defaults.set(blob, forKey: Self.storageKey)
    }

    /// Digests currently suppressed, in the order they were stored.
    func retiredDigests() -> [Data] {
        memoryDigests
    }

    /// Length of the suite blob. Zero for an in-memory store or a missing key.
    ///
    /// A length that is not a multiple of 32 is still reported here. ``init(defaults:)``
    /// treats that blob as empty and does not copy it into the actor.
    func persistedOctetCount() -> Int {
        defaults?.data(forKey: Self.storageKey)?.count ?? 0
    }

    private static func digests(from blob: Data?) -> [Data] {
        let size = CertificateFingerprint.byteCount
        guard let blob, blob.count.isMultiple(of: size) else { return [] }
        var digests: [Data] = []
        digests.reserveCapacity(blob.count / size)
        var offset = 0
        while offset < blob.count {
            digests.append(blob.subdata(in: offset..<(offset + size)))
            offset += size
        }
        return digests
    }

    private static func fingerprint(_ digest: Data) -> CertificateFingerprint? {
        guard digest.count == CertificateFingerprint.byteCount else { return nil }
        return CertificateFingerprint(bytes: [UInt8](digest))
    }
}

/// Walks parent DS links from a name up to the configured root anchors.
///
/// The actor owns the message cache and the fetch budget for one fetcher.
/// It does not switch resolvers after a signature or chain failure: that
/// cache would mix answers from separate resolvers. ``DNSSECResolverWalk``
/// drops the actor and starts another. A re-entrant fetch may repeat a query.
/// That costs a budget slot and does not deadlock. Root-anchor retirement lives in
/// ``RetiredRootAnchorStore``, which this walk awaits and which does not call
/// back into the walk. An anchor `trustUntil` also stops a match at that
/// instant and is not written to the store. An RRSIG key tag is not unique.
/// Each key in the authenticated set that shares the tag and algorithm is
/// tried. The set is not widened. The retirement check still passes the
/// revoked key alone.
///
/// - SeeAlso: ``DNSSECResolverWalk``, ``RetiredRootAnchorStore``,
///   ``<doc:Security-Invariants>`` Invariant 1 and Invariant 2
actor DNSSECWalk {
    private let fetcher: any DNSWireFetching
    private let anchors: [DNSSECTrustAnchor]
    private let retiredAnchors: RetiredRootAnchorStore
    private let now: TimeInterval
    private var messages: [String: DNSMessage] = [:]
    /// HTTP `Date` of the message stored under the same `name|type` key.
    private var responseDates: [String: Date] = [:]
    private var zones: [String: ZoneAuthentication] = [:]
    private var fetches = 0
    private let fetchCap = 32
    private let depthCap = 8
    /// Set when a well-formed RRSIG was rejected only because ``now`` is outside
    /// its lifetime, and that message's `Date` is inside the signature and more
    /// than ``SecurityConfiguration/maxAllowedTimeSkew`` from ``now``.
    /// Verification still fails. A missing `Date`, or a `Date` outside the
    /// signature, leaves this `false`.
    ///
    /// - SeeAlso: ``DNSSECCrypto/signatureIsCurrent(inception:expiration:now:)``,
    ///   ``<doc:Security-Invariants>`` Invariant 1
    private(set) var deviceClockDisagreesWithSignature = false

    /// Creates a walk over one wire source and one anchor set.
    ///
    /// - Parameters:
    ///   - fetcher: DNS wire source. Production posts queries to pinned DoH. Tests return fixtures.
    ///   - anchors: Root KeyDigests. Production passes ``SecurityConfiguration/ianaRootTrustAnchors``.
    ///   - now: Device clock for RRSIG lifetime and anchor lifetime (`validFrom`, and `trustUntil` when set). Not a retirement signal.
    ///   - retiredAnchors: Digests already suppressed after a self-signed revocation.
    ///     Production passes ``RetiredRootAnchorStore/shared``. There is no default.
    ///     A default of the shared store would let a test write `UserDefaults.standard`.
    /// - SeeAlso: ``RetiredRootAnchorStore``, ``<doc:Security-Invariants>`` Invariant 5
    init(
        fetcher: any DNSWireFetching,
        anchors: [DNSSECTrustAnchor],
        now: Date,
        retiredAnchors: RetiredRootAnchorStore
    ) {
        self.fetcher = fetcher
        self.anchors = anchors
        self.now = now.timeIntervalSince1970
        self.retiredAnchors = retiredAnchors
    }

    /// Verifies the TXT RRset at `name`.
    ///
    /// A missing RRset, a non-zero rcode, or a signature that does not verify is
    /// `.failed`. The host walk treats that as a temporary failure and tries the
    /// next host. Absence is not an authoritative empty set. A present RRset
    /// whose text parses to no names is `.verified` with an empty set.
    /// This walk does not ask another resolver. ``DNSSECResolverWalk`` does,
    /// and only after the attempt is unverified.
    ///
    /// - SeeAlso: ``DNSSECVerifiedTXT``, ``DNSSECResolverWalk``, ``<doc:Security-Invariants>`` Invariant 1
    func txtModels(name: DNSName) async -> DNSSECVerifiedTXT {
        switch await txtAttempt(name: name) {
        case .verified(let models):
            return .verified(models)
        case .unverified, .unavailable:
            return .failed
        }
    }

    /// Verifies the TXT RRset and returns raw character-strings grouped by record.
    ///
    /// This path does not call ``SecurityModelValidator/parseInlineTXTRecord(_:)``.
    /// The security-model allow-list walk is unchanged. A missing RRset, a non-zero
    /// rcode, or a signature that does not verify is `.failed`.
    ///
    /// - SeeAlso: ``DNSSECVerifiedTXTStrings``, ``DNSSECResolverWalk/txtCharacterStrings(name:fetchers:anchors:now:retiredAnchors:)``
    func txtCharacterStrings(name: DNSName) async -> DNSSECVerifiedTXTStrings {
        switch await txtCharacterStringsAttempt(name: name) {
        case .verified(let records):
            return .verified(records)
        case .unverified, .unavailable:
            return .failed
        }
    }

    /// TXT outcome that tells ``DNSSECResolverWalk`` whether another resolver can be asked.
    ///
    /// `.verified` includes a present RRset that parses to no names. A missing
    /// RRset is `.unverified`: this walker does not prove absence. `.unavailable`
    /// means the fetcher returned no acceptable message.
    fileprivate func txtAttempt(name: DNSName) async -> DNSSECWalkAttempt<Set<String>> {
        guard let fetched = await fetch(name: name, type: DNSType.txt) else {
            #if DEBUG
            DoHWalkDebug.record("\(name.presentation) txtAttempt unavailable (no acceptable message)")
            #endif
            return .unavailable
        }
        let message = fetched.message
        guard message.rcode == 0 else {
            #if DEBUG
            DoHWalkDebug.record("\(name.presentation) txtAttempt unverified rcode=\(message.rcode)")
            #endif
            return .unverified
        }
        let records = answers(message, name: name, type: DNSType.txt)
        // A missing RRset is not a verified empty set. No NSEC or NSEC3 proof is attempted.
        guard !records.isEmpty else {
            #if DEBUG
            DoHWalkDebug.record("\(name.presentation) txtAttempt unverified (empty TXT)")
            #endif
            return .unverified
        }
        let signatures = answers(message, name: name, type: DNSType.rrsig)
        switch await verifyRRset(
            owner: name,
            type: DNSType.txt,
            records: records,
            signatures: signatures,
            message: message,
            responseDate: fetched.responseDate
        ) {
        case .passed:
            var models = Set<String>()
            for record in records {
                models.formUnion(SecurityModelValidator.parseInlineTXTRecord(record.rdata))
            }
            return .verified(models)
        case .unverified:
            #if DEBUG
            DoHWalkDebug.record("\(name.presentation) txtAttempt unverified (verifyRRset)")
            #endif
            return .unverified
        case .unavailable:
            #if DEBUG
            DoHWalkDebug.record("\(name.presentation) txtAttempt unavailable (verifyRRset)")
            #endif
            return .unavailable
        }
    }

    /// Same verification as ``txtAttempt(name:)``, without allow-list parsing.
    fileprivate func txtCharacterStringsAttempt(name: DNSName) async -> DNSSECWalkAttempt<[[String]]> {
        guard let fetched = await fetch(name: name, type: DNSType.txt) else {
            return .unavailable
        }
        let message = fetched.message
        guard message.rcode == 0 else {
            return .unverified
        }
        let records = answers(message, name: name, type: DNSType.txt)
        guard !records.isEmpty else {
            return .unverified
        }
        let signatures = answers(message, name: name, type: DNSType.rrsig)
        switch await verifyRRset(
            owner: name,
            type: DNSType.txt,
            records: records,
            signatures: signatures,
            message: message,
            responseDate: fetched.responseDate
        ) {
        case .passed:
            var grouped: [[String]] = []
            for record in records {
                guard let strings = ServiceStatusRecordParser.characterStrings(fromTXTRdata: record.rdata) else {
                    return .unverified
                }
                grouped.append(strings)
            }
            return .verified(grouped)
        case .unverified:
            return .unverified
        case .unavailable:
            return .unavailable
        }
    }

    func addresses(for name: DNSName) async -> [VerifiedSocketAddress] {
        switch await addressAttempt(for: name) {
        case .verified(let addresses):
            return addresses
        case .unverified, .unavailable:
            return []
        }
    }

    /// Address outcome for one walk. A failed A or AAAA drops the whole set.
    ///
    /// `.verified` may be empty when both RRsets are absent. That is a verified
    /// answer. `.unverified` is a signature or chain failure, so the caller
    /// must not keep a partial address list from this walk.
    fileprivate func addressAttempt(for name: DNSName) async -> DNSSECWalkAttempt<[VerifiedSocketAddress]> {
        let ipv4 = await addressOutcome(name: name, type: DNSType.a)
        let ipv6 = await addressOutcome(name: name, type: DNSType.aaaa)
        switch (ipv4, ipv6) {
        case (.unverified, _), (_, .unverified):
            return .unverified
        case (.unavailable, _), (_, .unavailable):
            return .unavailable
        default:
            return .verified(Self.collectedAddresses(ipv4: ipv4, ipv6: ipv6))
        }
    }

    private func addressOutcome(name: DNSName, type: UInt16) async -> AddressOutcome {
        guard let fetched = await fetch(name: name, type: type) else { return .unavailable }
        let message = fetched.message
        if message.rcode == 3 { return .absent }
        guard message.rcode == 0 else { return .unverified }
        let records = answers(message, name: name, type: type)
        if records.isEmpty { return .absent }
        let signatures = answers(message, name: name, type: DNSType.rrsig)
        switch await verifyRRset(
            owner: name,
            type: type,
            records: records,
            signatures: signatures,
            message: message,
            responseDate: fetched.responseDate
        ) {
        case .passed:
            return .verified(records.map(\.rdata))
        case .unverified:
            return .unverified
        case .unavailable:
            return .unavailable
        }
    }

    private static func collectedAddresses(ipv4: AddressOutcome, ipv6: AddressOutcome) -> [VerifiedSocketAddress] {
        var found: [VerifiedSocketAddress] = []
        if case .verified(let rdatas) = ipv4 {
            found.append(contentsOf: rdatas.compactMap(address(ipv4:)))
        }
        if case .verified(let rdatas) = ipv6 {
            found.append(contentsOf: rdatas.compactMap(address(ipv6:)))
        }
        var unique: [VerifiedSocketAddress] = []
        for address in found where !unique.contains(address) {
            unique.append(address)
        }
        return unique
    }

    /// Checks one RRset. A bad signature is `.unverified` only after every
    /// structurally valid signature has been tried. For one signature, every
    /// key in the authenticated set that shares the RRSIG key tag and algorithm
    /// is tried. That signature fails only after each of those keys fails.
    /// The set is not widened. Transport failure while loading zone keys, with
    /// no rejected signature, is `.unavailable`.
    private func verifyRRset(
        owner: DNSName,
        type: UInt16,
        records: [DNSRR],
        signatures: [DNSRR],
        message: DNSMessage,
        responseDate: Date?
    ) async -> RRsetCheck {
        var unverified = false
        var unavailable = false
        var clockDisagreement = false
        var otherRejection = false
        #if DEBUG
        if signatures.isEmpty {
            DoHWalkDebug.record("\(owner.presentation) message has no RRSIG")
        }
        #endif
        for signature in signatures {
            guard let parsed = ParsedRRSIG(record: signature, message: message.raw) else {
                #if DEBUG
                DoHWalkDebug.record("\(owner.presentation) RRSIG unparsed")
                #endif
                continue
            }
            guard parsed.typeCovered == type else { continue }
            guard DNSSECCrypto.signatureIsCurrent(inception: parsed.inception, expiration: parsed.expiration, now: now) else {
                #if DEBUG
                // Whole unix seconds via FloatingPointFormatStyle. Strict memory safety
                // treats C-varargs `String(format:)` as `unsafe`; this DEBUG line stays
                // in safe Swift. No grouping and a POSIX locale keep one greppable token.
                let dateText = responseDate.map {
                    $0.timeIntervalSince1970.formatted(
                        .number
                            .precision(.fractionLength(0))
                            .grouping(.never)
                            .locale(Locale(identifier: "en_US_POSIX"))
                    )
                } ?? "missing"
                DoHWalkDebug.record("\(owner.presentation) RRSIG not current device=\(now) date=\(dateText) inception=\(parsed.inception) expiration=\(parsed.expiration)")
                #endif
                if Self.deviceClockDisagrees(
                    inception: parsed.inception,
                    expiration: parsed.expiration,
                    responseDate: responseDate,
                    now: now
                ) {
                    clockDisagreement = true
                }
                continue
            }
            guard owner.isInZone(parsed.signer) else {
                #if DEBUG
                DoHWalkDebug.record("\(owner.presentation) RRSIG signer \(parsed.signer.presentation) outside zone")
                #endif
                continue
            }
            let keys: [DNSKEYRecord]
            switch await authenticate(zone: parsed.signer, depth: 0) {
            case .keys(let found):
                keys = found
            case .unverified:
                #if DEBUG
                DoHWalkDebug.record("\(parsed.signer.presentation) chain unverified")
                #endif
                unverified = true
                otherRejection = true
                continue
            case .unavailable:
                #if DEBUG
                DoHWalkDebug.record("\(parsed.signer.presentation) chain unavailable")
                #endif
                unavailable = true
                otherRejection = true
                continue
            }
            guard let material = DNSSECCrypto.signedMaterial(
                owner: owner,
                type: type,
                algorithm: parsed.algorithm,
                labels: parsed.labels,
                originalTTL: parsed.originalTTL,
                expiration: parsed.expiration,
                inception: parsed.inception,
                keyTag: parsed.keyTag,
                signer: parsed.signer,
                rdatas: records.map(\.rdata)
            ) else {
                #if DEBUG
                DoHWalkDebug.record("\(owner.presentation) signed material rejected algo=\(parsed.algorithm)")
                #endif
                unverified = true
                otherRejection = true
                continue
            }
            // `keys` is already the zone's usable set. Do not add a key that
            // authenticate did not return. A shared tag tries each of them.
            if signatureVerifies(parsed: parsed, keys: keys, material: material, requireZoneKey: false) {
                return .passed
            }
            #if DEBUG
            DoHWalkDebug.record("\(owner.presentation) RRSIG algo=\(parsed.algorithm) tag=\(parsed.keyTag) signer=\(parsed.signer.presentation) did not verify under \(keys.count) keys")
            #endif
            unverified = true
            otherRejection = true
        }
        if unverified {
            noteClockDisagreement(clockDisagreement, otherRejection: otherRejection)
            return .unverified
        }
        if unavailable { return .unavailable }
        noteClockDisagreement(clockDisagreement, otherRejection: otherRejection)
        return .unverified
    }

    /// `true` when `responseDate` is inside the signature and more than
    /// ``SecurityConfiguration/maxAllowedTimeSkew`` from the device clock.
    ///
    /// ``DNSSECCrypto/signatureIsCurrent(inception:expiration:now:)`` is the same
    /// inclusive window used for acceptance. A missing date, or a date outside
    /// that window, is not a clock disagreement.
    private static func deviceClockDisagrees(
        inception: UInt32,
        expiration: UInt32,
        responseDate: Date?,
        now: TimeInterval
    ) -> Bool {
        guard let responseDate else { return false }
        let header = responseDate.timeIntervalSince1970
        guard DNSSECCrypto.signatureIsCurrent(inception: inception, expiration: expiration, now: header) else {
            return false
        }
        return abs(now - header) > SecurityConfiguration.current.maxAllowedTimeSkew
    }

    /// Records the disagreement only when no other rejection of this RRset happened.
    private func noteClockDisagreement(_ clockDisagreement: Bool, otherRejection: Bool) {
        if clockDisagreement && !otherRejection {
            deviceClockDisagreesWithSignature = true
        }
    }

    /// Authenticates the DNSKEY RRset at `zone` and returns the zone keys that may sign other RRsets.
    ///
    /// At the root, retire embedded anchor A only when one DNSKEY in this answer
    /// has the REVOKE bit set, a copy of that rdata with the bit cleared matches
    /// A's key tag, algorithm, and DS digest, the published key is still a zone
    /// key, and an RRSIG over every DNSKEY rdata verifies under that revoked key
    /// alone. ``verifyWithKeys`` tries every key in the list it was given that
    /// shares the RRSIG key tag and algorithm, so that check's list is the
    /// revoked key and no other. A signature from a different anchor does not
    /// retire A, including when that anchor's key tag collides with the revoked
    /// rdata. The retirement is committed when the self-signature
    /// verifies, including when no other anchor remains, and it is not rolled back.
    /// The zone then has to verify under an anchor that is not retired. If none
    /// remain, or none of them sign this set, authentication fails.
    ///
    /// Copy the DNSKEY rdata before clearing the REVOKE bit. The published bytes
    /// stay intact because the signature covers them. The RRSIG key tag is the
    /// tag of the revoked rdata, which is not A's stored tag.
    ///
    /// A revoked key is omitted from the returned list at every zone, so it cannot
    /// validate a child DS or any other RRset. Child zones do not retire root anchors.
    /// There is no hold-down and no trust-anchor add.
    ///
    /// - SeeAlso: ``RetiredRootAnchorStore``, ``SecurityConfiguration/ianaRootTrustAnchors``,
    ///   ``<doc:Security-Invariants>`` Invariant 5
    private func authenticate(zone: DNSName, depth: Int) async -> ZoneAuthentication {
        if depth > depthCap { return .unavailable }
        let cacheKey = zone.presentation
        if let cached = zones[cacheKey] {
            return cached
        }
        guard let fetched = await fetch(name: zone, type: DNSType.dnskey) else {
            zones[cacheKey] = .unavailable
            return .unavailable
        }
        let message = fetched.message
        guard message.rcode == 0 else {
            zones[cacheKey] = .unverified
            return .unverified
        }
        let records = answers(message, name: zone, type: DNSType.dnskey)
        let parsed = records.compactMap { DNSKEYRecord(rdata: $0.rdata) }
        let zoneKeys = parsed.filter(\.isZoneKey)
        guard !zoneKeys.isEmpty else {
            zones[cacheKey] = .unverified
            return .unverified
        }
        let trusted: [DNSKEYRecord]
        if zone.isRoot {
            let retiring = selfRevokedAnchorDigests(keys: parsed, records: records, message: message, zone: zone)
            if !retiring.isEmpty {
                await retiredAnchors.retire(retiring)
            }
            let retired = await retiredAnchors.retiredDigests()
            trusted = zoneKeys.filter { matchesAnchor($0, zone: zone, retired: retired) }
        } else {
            guard let parent = zone.parent() else {
                zones[cacheKey] = .unverified
                return .unverified
            }
            let parentKeys: [DNSKEYRecord]
            switch await authenticate(zone: parent, depth: depth + 1) {
            case .keys(let keys):
                parentKeys = keys
            case .unverified:
                zones[cacheKey] = .unverified
                return .unverified
            case .unavailable:
                zones[cacheKey] = .unavailable
                return .unavailable
            }
            guard let dsFetched = await fetch(name: zone, type: DNSType.ds) else {
                zones[cacheKey] = .unavailable
                return .unavailable
            }
            let dsMessage = dsFetched.message
            guard dsMessage.rcode == 0 else {
                zones[cacheKey] = .unverified
                return .unverified
            }
            let dsRecords = answers(dsMessage, name: zone, type: DNSType.ds)
            guard !dsRecords.isEmpty,
                  verifyWithKeys(
                    owner: zone,
                    type: DNSType.ds,
                    records: dsRecords,
                    signatures: answers(dsMessage, name: zone, type: DNSType.rrsig),
                    message: dsMessage,
                    keys: parentKeys,
                    requiredSigner: parent
                  ) else {
                zones[cacheKey] = .unverified
                return .unverified
            }
            trusted = zoneKeys.filter { key in
                dsRecords.contains { dsMatches($0.rdata, key: key, owner: zone) }
            }
        }
        guard !trusted.isEmpty,
              verifyWithKeys(
                owner: zone,
                type: DNSType.dnskey,
                records: records,
                signatures: answers(message, name: zone, type: DNSType.rrsig),
                message: message,
                keys: trusted,
                requiredSigner: zone
              ) else {
            zones[cacheKey] = .unverified
            return .unverified
        }
        // A revoked key stays out of the returned set for every zone.
        let usable = zoneKeys.filter { !$0.isRevoked }
        zones[cacheKey] = .keys(usable)
        return .keys(usable)
    }

    /// Digests of embedded anchors whose published revoked form signs this DNSKEY set.
    ///
    /// The REVOKE bit is cleared only on a copy. `keys` may include non-zone keys;
    /// a REVOKE bit with the zone bit clear is ignored. The signature check passes
    /// only the revoked key, over every DNSKEY rdata in `records`. Another key
    /// that shares the revoked rdata's tag is not added to that list.
    private func selfRevokedAnchorDigests(
        keys: [DNSKEYRecord],
        records: [DNSRR],
        message: DNSMessage,
        zone: DNSName
    ) -> [Data] {
        var found: [Data] = []
        let signatures = answers(message, name: zone, type: DNSType.rrsig)
        for key in keys {
            guard key.isRevoked, key.isZoneKey else { continue }
            guard let clearedRdata = DNSKEYRecord.rdataClearingRevokeBit(key.rdata),
                  let cleared = DNSKEYRecord(rdata: clearedRdata),
                  let digest = anchorDigest(matching: cleared, zone: zone) else {
                continue
            }
            // verifyWithKeys tries every listed key that shares the RRSIG tag and
            // algorithm. Another anchor's signature must not retire this key, so
            // the list contains the revoked key alone.
            guard verifyWithKeys(
                owner: zone,
                type: DNSType.dnskey,
                records: records,
                signatures: signatures,
                message: message,
                keys: [key],
                requiredSigner: zone
            ) else {
                continue
            }
            if !found.contains(where: { digestsMatch($0, digest) }) {
                found.append(digest)
            }
        }
        return found
    }

    /// Stored digest of the anchor whose tag, algorithm, DS digest, and compiled
    /// lifetime match `key`.
    ///
    /// This names the anchor. It does not apply the retired-digest skip. After
    /// `trustUntil`, a revoked form of that key is not stored.
    private func anchorDigest(matching key: DNSKEYRecord, zone: DNSName) -> Data? {
        let digest = DNSSECCrypto.dsDigest(owner: zone, dnskeyRdata: key.rdata)
        guard digest.count == 32 else { return nil }
        let actual = CertificateFingerprint(bytes: [UInt8](digest))
        for anchor in anchors {
            guard anchor.digestType == 2,
                  anchor.digest.count == 32,
                  anchor.algorithm == key.algorithm,
                  anchor.keyTag == key.keyTag,
                  anchorLifetimeContainsNow(anchor) else {
                continue
            }
            let expected = CertificateFingerprint(bytes: [UInt8](anchor.digest))
            if actual.constantTimeMatches(expected) {
                return anchor.digest
            }
        }
        return nil
    }

    /// `true` when one signature over `records` verifies under a key in `keys`.
    ///
    /// Every zone key in `keys` that shares the RRSIG key tag and algorithm is
    /// tried, in list order. A key that was not passed in is not added. The
    /// first verified key returns. When none verify, the next signature is tried.
    /// The root-anchor retirement call passes a one-key list so another anchor
    /// is not tried, including when the key tags collide.
    ///
    /// - SeeAlso: ``<doc:Security-Invariants>`` Invariant 2 and Invariant 5
    private func verifyWithKeys(
        owner: DNSName,
        type: UInt16,
        records: [DNSRR],
        signatures: [DNSRR],
        message: DNSMessage,
        keys: [DNSKEYRecord],
        requiredSigner: DNSName
    ) -> Bool {
        let rdatas = records.map(\.rdata)
        for signature in signatures {
            guard let parsed = ParsedRRSIG(record: signature, message: message.raw),
                  parsed.typeCovered == type,
                  parsed.signer == requiredSigner,
                  DNSSECCrypto.signatureIsCurrent(inception: parsed.inception, expiration: parsed.expiration, now: now),
                  let material = DNSSECCrypto.signedMaterial(
                    owner: owner,
                    type: type,
                    algorithm: parsed.algorithm,
                    labels: parsed.labels,
                    originalTTL: parsed.originalTTL,
                    expiration: parsed.expiration,
                    inception: parsed.inception,
                    keyTag: parsed.keyTag,
                    signer: parsed.signer,
                    rdatas: rdatas
                  ) else {
                continue
            }
            if signatureVerifies(parsed: parsed, keys: keys, material: material, requireZoneKey: true) {
                return true
            }
        }
        return false
    }

    /// `true` when one key in `keys` verifies `parsed` over `material`.
    ///
    /// Only keys that share the RRSIG key tag and algorithm are tried, in list
    /// order. `requireZoneKey` is the DNSKEY and DS path. The TXT and address
    /// path already holds zone keys from ``authenticate(zone:depth:)``. The list
    /// is not widened. `false` when every matching key fails, or none match.
    private func signatureVerifies(
        parsed: ParsedRRSIG,
        keys: [DNSKEYRecord],
        material: Data,
        requireZoneKey: Bool
    ) -> Bool {
        for key in keys {
            guard key.keyTag == parsed.keyTag,
                  key.algorithm == parsed.algorithm,
                  !requireZoneKey || key.isZoneKey else {
                continue
            }
            if DNSSECCrypto.verify(
                algorithm: key.algorithm,
                publicKey: key.publicKey,
                signature: parsed.signature,
                message: material,
                signer: parsed.signer
            ) {
                return true
            }
        }
        return false
    }

    /// `true` when `key` matches an anchor whose digest is not in `retired`
    /// and whose compiled lifetime contains `now`.
    ///
    /// A retired digest does not match, including when `key` is the old unrevoked
    /// rdata. That check stays first. `trustUntil` does not write the store.
    private func matchesAnchor(_ key: DNSKEYRecord, zone: DNSName, retired: [Data]) -> Bool {
        let digest = DNSSECCrypto.dsDigest(owner: zone, dnskeyRdata: key.rdata)
        guard digest.count == 32 else { return false }
        if retired.contains(where: { digestsMatch(digest, $0) }) {
            return false
        }
        // ``CertificateFingerprint/init(bytes:)`` preconditions on 32 bytes. The count check is the guard.
        let actual = CertificateFingerprint(bytes: [UInt8](digest))
        for anchor in anchors {
            guard anchor.digestType == 2,
                  anchor.digest.count == 32,
                  anchor.algorithm == key.algorithm,
                  anchor.keyTag == key.keyTag,
                  anchorLifetimeContainsNow(anchor) else {
                continue
            }
            let expected = CertificateFingerprint(bytes: [UInt8](anchor.digest))
            if actual.constantTimeMatches(expected) {
                return true
            }
        }
        return false
    }

    /// `true` when the device clock accepts `anchor`.
    ///
    /// Acceptance is `now >= validFrom`, and `now < trustUntil` when that end
    /// is set. The end instant is refused. The 5-minute skew is not applied.
    /// The retired-digest check stays in ``matchesAnchor(_:zone:retired:)``.
    private func anchorLifetimeContainsNow(_ anchor: DNSSECTrustAnchor) -> Bool {
        guard now >= anchor.validFrom else { return false }
        guard let trustUntil = anchor.trustUntil else { return true }
        return now < trustUntil
    }

    private func digestsMatch(_ left: Data, _ right: Data) -> Bool {
        guard left.count == 32, right.count == 32 else { return false }
        let actual = CertificateFingerprint(bytes: [UInt8](left))
        let expected = CertificateFingerprint(bytes: [UInt8](right))
        return actual.constantTimeMatches(expected)
    }

    private func dsMatches(_ rdata: Data, key: DNSKEYRecord, owner: DNSName) -> Bool {
        guard rdata.count == 36 else { return false }
        let tag = UInt16(rdata[0]) << 8 | UInt16(rdata[1])
        let algorithm = rdata[2]
        let digestType = rdata[3]
        guard digestType == 2, tag == key.keyTag, algorithm == key.algorithm else { return false }
        let published = rdata.subdata(in: 4..<36)
        let computed = DNSSECCrypto.dsDigest(owner: owner, dnskeyRdata: key.rdata)
        guard computed.count == 32 else { return false }
        let left = CertificateFingerprint(bytes: [UInt8](computed))
        let right = CertificateFingerprint(bytes: [UInt8](published))
        return left.constantTimeMatches(right)
    }

    private struct FetchedDNS {
        var message: DNSMessage
        var responseDate: Date?
    }

    private func fetch(name: DNSName, type: UInt16) async -> FetchedDNS? {
        let key = "\(name.presentation)|\(type)"
        if let cached = messages[key] {
            return FetchedDNS(message: cached, responseDate: responseDates[key])
        }
        guard fetches < fetchCap else { return nil }
        fetches += 1
        let id = UInt16.random(in: UInt16.min...UInt16.max)
        let query = DNSMessage.query(id: id, name: name, type: type)
        // A response counts only when the ID and the question match this query.
        // A mismatched name, type, or class is not an answer to the question asked.
        guard let asked = DNSMessage.parse(query),
              let delivery = await fetcher.response(toQuery: query),
              let message = DNSMessage.parse(delivery.message),
              message.isResponse,
              message.id == id,
              message.matchesQuestion(of: asked),
              !message.truncated,
              message.rcode == 0 || message.rcode == 3 else {
            return nil
        }
        messages[key] = message
        if let responseDate = delivery.responseDate {
            responseDates[key] = responseDate
        }
        return FetchedDNS(message: message, responseDate: delivery.responseDate)
    }

    private func answers(_ message: DNSMessage, name: DNSName, type: UInt16) -> [DNSRR] {
        message.answers.filter { $0.name == name && $0.type == type && $0.klass == DNSType.internet }
    }

    private static func address(ipv4 rdata: Data) -> VerifiedSocketAddress? {
        guard rdata.count == 4 else { return nil }
        let presentation = rdata.map(String.init).joined(separator: ".")
        guard IPv4Address(presentation) != nil else { return nil }
        return VerifiedSocketAddress(family: .v4, raw: rdata, presentation: presentation)
    }

    private static func address(ipv6 rdata: Data) -> VerifiedSocketAddress? {
        guard rdata.count == 16 else { return nil }
        var parts: [String] = []
        parts.reserveCapacity(8)
        var index = 0
        while index < 16 {
            let value = UInt16(rdata[index]) << 8 | UInt16(rdata[index + 1])
            parts.append(String(value, radix: 16))
            index += 2
        }
        let presentation = parts.joined(separator: ":")
        guard IPv6Address(presentation) != nil else { return nil }
        return VerifiedSocketAddress(family: .v6, raw: rdata, presentation: presentation)
    }
}

/// TXT outcome plus whether a failed walk saw a device clock outside a signature
/// the response `Date` still accepts. A verified ``text`` always has the flag clear.
struct DNSSECTXTVerification: Sendable, Equatable {
    var text: DNSSECVerifiedTXT
    var deviceClockDisagreesWithSignature: Bool
}

/// Outcome of one iterative allow-list walk.
///
/// A missing message is ``unavailable``. A present message that does not verify,
/// including NXDOMAIN and a missing RRset, is ``unverified``. Neither is an
/// authoritative empty set.
enum DNSSECIterativeTXTAttempt: Sendable, Equatable {
    case verified(Set<String>)
    case unverified
    case unavailable
}

/// Runs one fresh ``DNSSECWalk`` per fetcher until a verified answer stops it.
///
/// The first fetcher may post to every pinned resolver. A pin, transport, or
/// message-shape failure skips to the next resolver inside that one query.
/// A signature or chain failure does not. This type drops that walk, including
/// every cached message, and the next fetcher is one later resolver alone.
/// A verified answer stops. A TXT set that omits
/// ``SecurityConfiguration/expectedSecurityModel`` is still verified, so the
/// later resolver is not asked. RRsets from separate resolvers are not merged.
/// The last walk is ``dns.quad9.net`` alone.
/// The AD bit is not read. ``retiredAnchors`` is shared so a self-revocation
/// observed on an earlier walk stays suppressed. It is not a message cache.
/// When the attempt returns, ``invalidateProductionSessions(_:)`` finishes a
/// ``PinnedDoHFetcher``'s sessions before the next fetcher runs. A fixture
/// fetcher is left alone. ``DNSWireFetching`` has no close method.
///
/// - SeeAlso: ``DNSSECWalk``, ``PinnedDoHFetcher``, ``<doc:Security-Invariants>`` Invariant 1
enum DNSSECResolverWalk {
    /// Verifies the TXT RRset at `name`.
    ///
    /// - Parameters:
    ///   - name: Owner name of the TXT RRset.
    ///   - fetchers: One walk each. The first may cover every resolver. Each later
    ///     fetcher is one resolver, and it runs only after the previous walk was unverified.
    ///   - anchors: Root KeyDigests.
    ///   - now: Device clock for RRSIG lifetime and anchor lifetime (`validFrom`, and `trustUntil` when set).
    ///   - retiredAnchors: Digests already suppressed. Shared across the walks.
    /// - Returns: The first verified set, or ``DNSSECVerifiedTXT/failed`` when every walk fails.
    ///   A missing RRset is not a verified empty set. A present RRset that parses
    ///   to no names is verified and stops the later fetchers.
    /// - SeeAlso: ``DNSSECVerifiedTXT``, ``<doc:Security-Invariants>`` Invariant 1
    static func txtModels(
        name: DNSName,
        fetchers: [any DNSWireFetching],
        anchors: [DNSSECTrustAnchor],
        now: Date,
        retiredAnchors: RetiredRootAnchorStore
    ) async -> DNSSECVerifiedTXT {
        await txtVerification(
            name: name,
            fetchers: fetchers,
            anchors: anchors,
            now: now,
            retiredAnchors: retiredAnchors
        ).text
    }

    /// TXT verification plus the device-clock disagreement recorded by a failed walk.
    ///
    /// ``deviceClockDisagreesWithSignature`` is `true` only when verification
    /// failed and at least one walk rejected a well-formed RRSIG solely because
    /// the device clock was outside it, while that response's `Date` was inside.
    /// A verified answer reports `false`. The signature is not accepted.
    ///
    /// - SeeAlso: ``DNSSECWalk/deviceClockDisagreesWithSignature``,
    ///   ``<doc:Security-Invariants>`` Invariant 1
    static func txtVerification(
        name: DNSName,
        fetchers: [any DNSWireFetching],
        anchors: [DNSSECTrustAnchor],
        now: Date,
        retiredAnchors: RetiredRootAnchorStore
    ) async -> DNSSECTXTVerification {
        var clockDisagreement = false
        for (index, fetcher) in fetchers.enumerated() {
            // Production sessions end with this attempt, including on return.
            defer { invalidateProductionSessions(fetcher) }
            let walk = DNSSECWalk(
                fetcher: fetcher,
                anchors: anchors,
                now: now,
                retiredAnchors: retiredAnchors
            )
            switch await walk.txtAttempt(name: name) {
            case .verified(let models):
                #if DEBUG
                DoHWalkDebug.record("fetcher \(index) attempt=verified names=\(models.count)")
                #endif
                return DNSSECTXTVerification(text: .verified(models), deviceClockDisagreesWithSignature: false)
            case .unverified:
                #if DEBUG
                DoHWalkDebug.record("fetcher \(index) attempt=unverified")
                #endif
                if await walk.deviceClockDisagreesWithSignature {
                    clockDisagreement = true
                }
                continue
            case .unavailable:
                #if DEBUG
                DoHWalkDebug.record("fetcher \(index) attempt=unavailable")
                #endif
                // The first fetcher already skipped resolvers for pin, transport, and shape.
                // A later fetcher exists for a signature failure, not for a repeated transport miss.
                if index == 0 {
                    return DNSSECTXTVerification(
                        text: .failed,
                        deviceClockDisagreesWithSignature: clockDisagreement
                    )
                }
                continue
            }
        }
        return DNSSECTXTVerification(text: .failed, deviceClockDisagreesWithSignature: clockDisagreement)
    }

    /// One iterative TXT walk. Transport failure stays distinct from a signature failure.
    ///
    /// `.unavailable` means the fetcher returned no acceptable message, so port 53
    /// did not yield a usable answer. `.unverified` means a message arrived and
    /// the set was missing, unsigned, or badly signed. A verified set stops.
    /// This walk does not ask another host.
    ///
    /// - SeeAlso: ``DNSSECWalk``, ``AuthoritativeDNSFetcher``,
    ///   ``<doc:Security-Invariants>`` Invariant 1
    static func iterativeTXTVerification(
        name: DNSName,
        fetcher: any DNSWireFetching,
        anchors: [DNSSECTrustAnchor],
        now: Date,
        retiredAnchors: RetiredRootAnchorStore
    ) async -> (attempt: DNSSECIterativeTXTAttempt, deviceClockDisagreesWithSignature: Bool) {
        let walk = DNSSECWalk(
            fetcher: fetcher,
            anchors: anchors,
            now: now,
            retiredAnchors: retiredAnchors
        )
        switch await walk.txtAttempt(name: name) {
        case .verified(let models):
            return (.verified(models), false)
        case .unverified:
            return (.unverified, await walk.deviceClockDisagreesWithSignature)
        case .unavailable:
            return (.unavailable, await walk.deviceClockDisagreesWithSignature)
        }
    }

    /// Verifies the TXT RRset and returns raw character-strings.
    ///
    /// Same resolver rule as ``txtModels(name:fetchers:anchors:now:retiredAnchors:)``:
    /// a signature or chain failure starts a new walk on the next pinned resolver
    /// alone, and a verified RRset stops. Allow-list parsing is not used.
    ///
    /// - SeeAlso: ``DNSSECWalk/txtCharacterStrings(name:)``, ``ServiceStatusLookup``
    static func txtCharacterStrings(
        name: DNSName,
        fetchers: [any DNSWireFetching],
        anchors: [DNSSECTrustAnchor],
        now: Date,
        retiredAnchors: RetiredRootAnchorStore
    ) async -> DNSSECVerifiedTXTStrings {
        for (index, fetcher) in fetchers.enumerated() {
            defer { invalidateProductionSessions(fetcher) }
            let walk = DNSSECWalk(
                fetcher: fetcher,
                anchors: anchors,
                now: now,
                retiredAnchors: retiredAnchors
            )
            switch await walk.txtCharacterStringsAttempt(name: name) {
            case .verified(let records):
                return .verified(records)
            case .unverified:
                continue
            case .unavailable:
                if index == 0 { return .failed }
                continue
            }
        }
        return .failed
    }

    /// Verifies A and AAAA for `name`.
    ///
    /// A verified answer stops, including a verified set with no addresses.
    /// A signature failure drops that walk's addresses. The next fetcher's
    /// addresses are not merged with them.
    ///
    /// - Parameters:
    ///   - name: Hostname, without a port.
    ///   - fetchers: Same order as ``txtModels(name:fetchers:anchors:now:retiredAnchors:)``.
    ///   - anchors: Root KeyDigests.
    ///   - now: Device clock for RRSIG lifetime and anchor lifetime (`validFrom`, and `trustUntil` when set).
    ///   - retiredAnchors: Digests already suppressed. Shared across the walks.
    /// - Returns: Addresses from the first verified walk, or an empty array when every walk fails.
    /// - SeeAlso: ``DNSSECLocalVerification``, ``<doc:Security-Invariants>`` Invariant 2
    static func addresses(
        for name: DNSName,
        fetchers: [any DNSWireFetching],
        anchors: [DNSSECTrustAnchor],
        now: Date,
        retiredAnchors: RetiredRootAnchorStore
    ) async -> [VerifiedSocketAddress] {
        switch await dohAddressWalk(
            for: name,
            fetchers: fetchers,
            anchors: anchors,
            now: now,
            retiredAnchors: retiredAnchors
        ) {
        case .verified(let found):
            return found
        case .unavailable, .unverified:
            return []
        }
    }

    /// Pinned DoH first. The iterative fetcher runs only when that walk
    /// returned no acceptable message.
    ///
    /// A verified DoH set stops, including a verified set with no addresses.
    /// A signature or chain failure stays empty and does not start the
    /// iterative walk. The iterative walk is a new ``DNSSECWalk``. Its
    /// messages are not merged with the DoH walk. An unsigned or badly
    /// signed iterative address is discarded. A verified A with AAAA absent
    /// stays success. A failed AAAA RRset drops the whole set.
    ///
    /// - Parameters:
    ///   - name: Hostname, without a port.
    ///   - dohFetchers: Same order as ``addresses(for:fetchers:anchors:now:retiredAnchors:)``.
    ///   - iterativeFetcher: Last-resort wire source. Production passes ``AuthoritativeDNSFetcher``.
    ///   - anchors: Root KeyDigests.
    ///   - now: Device clock for RRSIG lifetime and anchor lifetime (`validFrom`, and `trustUntil` when set).
    ///   - retiredAnchors: Digests already suppressed. Shared across the walks.
    /// - Returns: Addresses from the verified walk, or an empty array when no walk verifies.
    /// - SeeAlso: ``DNSSECLocalVerification/verifiedAddresses(forHost:)``, ``AuthoritativeDNSFetcher``, ``<doc:Security-Invariants>`` Invariant 2
    static func addressesAfterDoH(
        for name: DNSName,
        dohFetchers: [any DNSWireFetching],
        iterativeFetcher: any DNSWireFetching,
        anchors: [DNSSECTrustAnchor],
        now: Date,
        retiredAnchors: RetiredRootAnchorStore
    ) async -> [VerifiedSocketAddress] {
        switch await dohAddressWalk(
            for: name,
            fetchers: dohFetchers,
            anchors: anchors,
            now: now,
            retiredAnchors: retiredAnchors
        ) {
        case .verified(let found):
            return found
        case .unverified:
            return []
        case .unavailable:
            let walk = DNSSECWalk(
                fetcher: iterativeFetcher,
                anchors: anchors,
                now: now,
                retiredAnchors: retiredAnchors
            )
            switch await walk.addressAttempt(for: name) {
            case .verified(let found):
                return found
            case .unverified, .unavailable:
                return []
            }
        }
    }

    /// Outcome of the pinned DoH address walk.
    ///
    /// `.verified` includes an empty set. `.unavailable` means the first
    /// fetcher returned no acceptable message, so both pinned resolvers were
    /// unavailable inside that one query. `.unverified` means a message
    /// arrived and the set did not verify.
    private enum DoHAddressWalkOutcome: Sendable {
        case verified([VerifiedSocketAddress])
        case unavailable
        case unverified
    }

    /// Walks the pinned DoH fetchers until a verified address set stops.
    private static func dohAddressWalk(
        for name: DNSName,
        fetchers: [any DNSWireFetching],
        anchors: [DNSSECTrustAnchor],
        now: Date,
        retiredAnchors: RetiredRootAnchorStore
    ) async -> DoHAddressWalkOutcome {
        var sawUnverified = false
        for (index, fetcher) in fetchers.enumerated() {
            defer { invalidateProductionSessions(fetcher) }
            let walk = DNSSECWalk(
                fetcher: fetcher,
                anchors: anchors,
                now: now,
                retiredAnchors: retiredAnchors
            )
            switch await walk.addressAttempt(for: name) {
            case .verified(let found):
                return .verified(found)
            case .unverified:
                sawUnverified = true
                continue
            case .unavailable:
                if index == 0 { return .unavailable }
                continue
            }
        }
        return sawUnverified ? .unverified : .unavailable
    }

    /// Finishes sessions owned by a ``PinnedDoHFetcher``. Other fetchers are unchanged.
    ///
    /// Called when a walk attempt returns, before the next fetcher runs and
    /// before ``txtModels(name:fetchers:anchors:now:retiredAnchors:)`` or
    /// ``addresses(for:fetchers:anchors:now:retiredAnchors:)`` returns.
    /// Resolver hosts do not share a session, and the next fetcher does not
    /// inherit this one. ``requiresDNSSECValidation`` was never set.
    ///
    /// - Parameter fetcher: The fetcher whose attempt just returned.
    /// - SeeAlso: ``PinnedDoHFetcher/invalidateSessions()``, ``<doc:Security-Invariants>`` Invariant 1
    static func invalidateProductionSessions(_ fetcher: any DNSWireFetching) {
        guard let pinned = fetcher as? PinnedDoHFetcher else { return }
        pinned.invalidateSessions()
    }
}

/// Address entry used by the streaming retry. TXT verification stays on ``SecurityModelValidator``.
public enum DNSSECLocalVerification {
    /// A and AAAA addresses whose RRsets verified under the root anchors.
    ///
    /// Empty when the name is malformed, either present RRset fails, or no
    /// address survived. A verified A with AAAA absent is success and does not
    /// ask the next resolver. A signature or chain failure drops that walk and
    /// tries the next pinned resolver alone. Each production fetcher reuses one
    /// ephemeral URLSession per resolver host; those sessions are finished when
    /// the attempt returns. `requiresDNSSECValidation` stays unset.
    /// When that DoH walk returns no acceptable message, the authoritative
    /// servers are asked. A verified DoH set, including an empty one, stops.
    /// A signature or chain failure does not start that last resort. The
    /// iterative answer still has to verify under the root anchors. An
    /// unsigned address is discarded. `-UITestMode` returns empty and does
    /// not open DoH or port 53. A root digest this process has already seen
    /// self-revoke stays suppressed.
    ///
    /// - Parameter host: Hostname, without a port.
    /// - Returns: Verified addresses in encounter order.
    /// - SeeAlso: ``DNSSECResolverWalk``, ``AuthoritativeDNSFetcher``, ``ProtectedHostHTTPS``, ``<doc:Security-Invariants>`` Invariant 2
    public static func verifiedAddresses(forHost host: String) async -> [VerifiedSocketAddress] {
        if ProcessInfo.processInfo.arguments.contains("-UITestMode") {
            return []
        }
        guard let name = DNSName(presentation: host) else { return [] }
        return await DNSSECResolverWalk.addressesAfterDoH(
            for: name,
            dohFetchers: PinnedDoHFetcher.resolverWalkFetchers(),
            iterativeFetcher: AuthoritativeDNSFetcher.production(),
            anchors: SecurityConfiguration.current.ianaRootTrustAnchors,
            now: Date(),
            retiredAnchors: RetiredRootAnchorStore.shared
        )
    }
}
