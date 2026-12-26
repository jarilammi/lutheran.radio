//
//  ServiceStatusRecord.swift
//  Core
//
//  Created by Jari Lammi on 26.12.2026.
//
//  Informational service-status TXT, version 1. The only output is one of three
//  enum values or nil. Record text is never shown, logged in Release, or acted on.
//  A missing, unsigned, or unexpected record is "no information", never an error
//  the listener sees. This record cannot stop, block, delay, cancel, or retry
//  playback.
//
//  Record format (version 1):
//  - Owner name `servicestatus.siikkari.net` (``SecurityConfiguration/serviceStatusDomain``),
//    type TXT, one record, one string, ASCII, at most 255 bytes.
//  - `v=1 state=<security|outage|closed>` with an optional ` until=<YYYY-MM-DD>`
//    (UTC, end of day).
//  - `security`: temporarily closed while a security issue is handled. `until` is required.
//  - `outage`: an unplanned outage of unknown length. `until` is required.
//  - `closed`: the service has closed permanently. `until` is not allowed.
//  - Ignore the record and show nothing extra if any of these apply: more than one
//    TXT string or record; an unknown `v`, an unknown or repeated key, or an unknown
//    state; `until` missing where required, present where not allowed, already past,
//    or more than 31 days from now; malformed, oversized, or non-ASCII.
//
//  - SeeAlso: ``ServiceStatusLookup``, ``SecurityConfiguration/serviceStatusDomain``,
//    docs/Service-Status-TXT.md, ``<doc:Security-Invariants>``
//

import Foundation

/// Listener-facing service status. The DNS record never contributes display text.
public enum ServiceStatus: String, Sendable, Equatable {
    /// Temporarily closed while a security issue is handled.
    case security
    /// Unplanned outage of unknown length.
    case outage
    /// The service has closed permanently.
    case closed
}

/// Pure parser for the version-1 service-status TXT string.
///
/// Unexpected input returns `nil`. Callers must not surface a parse failure.
///
/// - SeeAlso: ``ServiceStatus``, ``ServiceStatusLookup``
enum ServiceStatusRecordParser {
    static let maximumStringBytes = 255
    static let maximumUntilDays = 31

    /// Parses one TXT character-string.
    ///
    /// - Parameters:
    ///   - text: Candidate record text. Never displayed.
    ///   - now: Device clock used only to judge `until`.
    /// - Returns: A ``ServiceStatus``, or `nil` when the record is absent information.
    static func parse(_ text: String, now: Date) -> ServiceStatus? {
        let utf8 = Array(text.utf8)
        guard !utf8.isEmpty, utf8.count <= maximumStringBytes else { return nil }
        guard utf8.allSatisfy({ $0 < 0x80 }) else { return nil }
        guard !text.contains(where: { $0.isWhitespace && $0 != " " }) else { return nil }
        guard !text.hasPrefix(" "), !text.hasSuffix(" "), !text.contains("  ") else { return nil }

        let tokens = text.split(separator: " ", omittingEmptySubsequences: false)
        guard tokens.count == 2 || tokens.count == 3 else { return nil }
        let keys = tokens.map { token in
            String(token.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
        }
        if tokens.count == 2 {
            guard keys == ["v", "state"] else { return nil }
        } else {
            guard keys == ["v", "state", "until"] else { return nil }
        }

        var seen = Set<String>()
        var version: String?
        var state: String?
        var until: String?

        for token in tokens {
            let parts = token.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            let key = String(parts[0])
            let value = String(parts[1])
            guard !key.isEmpty, !value.isEmpty else { return nil }
            guard seen.insert(key).inserted else { return nil }
            switch key {
            case "v":
                version = value
            case "state":
                state = value
            case "until":
                until = value
            default:
                return nil
            }
        }

        guard version == "1", let state else { return nil }
        switch state {
        case "security":
            guard let until, untilIsAcceptable(until, now: now) else { return nil }
            return .security
        case "outage":
            guard let until, untilIsAcceptable(until, now: now) else { return nil }
            return .outage
        case "closed":
            guard until == nil else { return nil }
            return .closed
        default:
            return nil
        }
    }

    /// Accepts exactly one TXT record that itself contains exactly one character-string.
    ///
    /// - Parameters:
    ///   - records: Character-strings grouped by TXT record.
    ///   - now: Device clock for `until`.
    /// - Returns: Parsed status, or `nil`.
    static func parse(records: [[String]], now: Date) -> ServiceStatus? {
        guard records.count == 1, records[0].count == 1 else { return nil }
        return parse(records[0][0], now: now)
    }

    /// Length-prefixed DNS TXT character-strings. Malformed rdata returns `nil`.
    static func characterStrings(fromTXTRdata rdata: Data) -> [String]? {
        var strings: [String] = []
        var index = 0
        let bytes = Array(rdata)
        while index < bytes.count {
            let length = Int(bytes[index])
            index += 1
            let end = index + length
            guard end <= bytes.count else { return nil }
            let slice = bytes[index..<end]
            guard slice.allSatisfy({ $0 < 0x80 }) else { return nil }
            strings.append(String(decoding: slice, as: UTF8.self))
            index = end
        }
        return strings
    }

    /// `until` is a UTC calendar day. The day is still valid through 23:59:59 UTC.
    /// More than 31 UTC days after `now`'s UTC date is rejected.
    private static func untilIsAcceptable(_ value: String, now: Date) -> Bool {
        guard value.count == 10 else { return false }
        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2])
        else { return false }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        var components = DateComponents()
        components.calendar = calendar
        components.timeZone = calendar.timeZone
        components.year = year
        components.month = month
        components.day = day
        guard let untilStart = calendar.date(from: components),
              calendar.component(.year, from: untilStart) == year,
              calendar.component(.month, from: untilStart) == month,
              calendar.component(.day, from: untilStart) == day
        else { return false }

        let today = calendar.startOfDay(for: now)
        guard let dayDelta = calendar.dateComponents([.day], from: today, to: untilStart).day else {
            return false
        }
        return dayDelta >= 0 && dayDelta <= maximumUntilDays
    }
}
