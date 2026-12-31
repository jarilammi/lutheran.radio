//
//  ServiceStatusLookup.swift
//  Core
//
//  Created by Jari Lammi on 26.12.2026.
//
//  Informational DNSSEC TXT lookup for ``SecurityConfiguration/serviceStatusDomain``.
//  This is not the security-model allow-list. ``SecurityModelValidator`` is unchanged.
//  The lookup never stops, blocks, delays, cancels, or retries playback.
//
//  Query shape matches the security check's DNSSEC rules without sharing its
//  host walk or cache: `kDNSServiceFlagsValidate`, accept only
//  `kDNSServiceFlagsSecure`, and only a zero-callback watchdog falls back to
//  pinned DoH plus local ``DNSSECWalk`` verification. A delivered non-Secure
//  status is not replaced. Unsigned, bogus, NXDOMAIN, timeout, and an unexpected
//  record all return nil.
//
//  The system query uses ``dnsSDWatchdogTimeout`` (5 s). That watchdog is not a
//  deadline for the whole lookup. After zero callbacks, pinned DoH may continue;
//  each of those HTTPS requests is bounded at 4 s by ``PinnedDoHFetcher``.
//
//  In-memory only: at most one result, dropped on process end. Successful
//  playback hides the line and calls ``dropCachedResult()``, which keeps the
//  last finished result so a later visible failure inside the 10-minute window
//  can show it without a second query. A drop while a lookup is still in
//  flight still stores that finished result. Paint after recovery stays
//  refused by the view-model generation and the cancelled lookup task.
//  At most one lookup per 10 minutes. No retry loop. `-UITestMode` returns
//  nil and does not open DNS or DoH.
//
//  - SeeAlso: ``ServiceStatusRecordParser``, ``DNSSECResolverWalk/txtCharacterStrings(name:fetchers:anchors:now:retiredAnchors:)``,
//    ``SecurityModelValidator``, ``<doc:Security-Invariants>``, docs/Service-Status-TXT.md
//

import Foundation
import Synchronization
import dnssd

/// Outcome of the system DNS-SD TXT query for the service-status name.
enum ServiceStatusSystemTXT: Sendable {
    /// Secure answer. `records` holds character-strings grouped by TXT record.
    case secure(records: [[String]])
    /// Watchdog fired with zero callbacks. Local DNSSEC verification may run.
    case noCallback
    /// Timeout after a callback, NXDOMAIN, non-Secure status, or transport error.
    case failed
}

/// Actor that owns the in-memory service-status result and the 10-minute limit.
///
/// Playback never awaits this actor. Callers start a lookup only after a
/// terminal failure is already visible.
public actor ServiceStatusLookup {
    public static let shared = ServiceStatusLookup()

    /// DNS-SD watchdog for the system TXT query.
    ///
    /// Zero callbacks may then start local verification. This is not a deadline
    /// for the whole lookup. The pinned DoH fallback keeps the existing 4-second
    /// request timeouts on ``PinnedDoHFetcher``.
    ///
    /// - SeeAlso: ``PinnedDoHFetcher``, docs/Service-Status-TXT.md
    static let dnsSDWatchdogTimeout: TimeInterval = 5
    static let minimumLookupInterval: TimeInterval = 10 * 60

    private var cachedStatus: ServiceStatus?
    private var lastLookupStartedAt: Date?
    private var lookupInFlight = false
    private var joinWaiters: [CheckedContinuation<Void, Never>] = []
    private var currentDate: @Sendable () -> Date = { Date() }

    #if DEBUG
    private var testSystemTXT: (@Sendable (String) async -> ServiceStatusSystemTXT)?
    private var testWireFetchers: [any DNSWireFetching]?
    private var testAnchors: [DNSSECTrustAnchor]?
    private(set) var testLookupStartCount = 0
    #endif

    public init() {}

    /// Looks up the informational record when the rate limit allows.
    ///
    /// A finished result inside the 10-minute window is returned without a new
    /// query. A lookup already in flight is joined. Failure, timeout, and an
    /// invalid record store nil and still consume the interval. Recovery during
    /// an in-flight lookup still stores the finished result for later reuse.
    ///
    /// - Returns: One of the three states, or `nil` for no information.
    /// - SeeAlso: ``dropCachedResult()``, ``ServiceStatus``
    public func lookupIfNeeded() async -> ServiceStatus? {
        if ProcessInfo.processInfo.arguments.contains("-UITestMode") {
            return nil
        }
        if lookupInFlight {
            await withCheckedContinuation { continuation in
                joinWaiters.append(continuation)
            }
            return cachedStatus
        }
        let now = currentDate()
        if let lastLookupStartedAt,
           now.timeIntervalSince(lastLookupStartedAt) < Self.minimumLookupInterval {
            return cachedStatus
        }

        lookupInFlight = true
        lastLookupStartedAt = now
        #if DEBUG
        testLookupStartCount += 1
        #endif
        let status = await performLookup(now: now)
        // Store even when recovery hid the line while this lookup was in
        // flight. The 10-minute window already started, so a later failure
        // must reuse this result, including a stored nil, without a second
        // query. Late paint stays refused outside this actor.
        cachedStatus = status
        lookupInFlight = false
        let waiters = joinWaiters
        joinWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        return status
    }

    /// Records recovery without discarding the last finished lookup.
    ///
    /// Called when playback starts successfully. The displayed line is hidden
    /// by the caller. A lookup that is still in flight still stores its
    /// finished result, so a later visible failure inside the 10-minute window
    /// can reuse it without a second query. A late paint stays refused by the
    /// view-model generation and the cancelled lookup task. After the interval,
    /// the next failure may query again. Nothing is persisted. Process end
    /// still drops the result.
    ///
    /// - SeeAlso: ``lookupIfNeeded()``, ``cachedResult()``
    public func dropCachedResult() {
        // Recovery hides the line. The in-memory result and the 10-minute
        // interval stay so a later failure can reuse them, including when
        // this call arrives before the first lookup has finished.
    }

    /// Current in-memory result, if a lookup has finished.
    ///
    /// Successful playback hides the displayed line. This value can still be
    /// reused for a later failure inside the 10-minute window.
    public func cachedResult() -> ServiceStatus? {
        cachedStatus
    }

    private func performLookup(now: Date) async -> ServiceStatus? {
        let domain = SecurityConfiguration.current.serviceStatusDomain
        let system: ServiceStatusSystemTXT
        #if DEBUG
        if let probe = testSystemTXT {
            system = await probe(domain)
        } else {
            system = await ServiceStatusDNSQuery.query(domain: domain)
        }
        #else
        system = await ServiceStatusDNSQuery.query(domain: domain)
        #endif

        switch system {
        case .secure(let records):
            return ServiceStatusRecordParser.parse(records: records, now: now)
        case .failed:
            return nil
        case .noCallback:
            return await locallyVerifiedStatus(for: domain, now: now)
        }
    }

    private func locallyVerifiedStatus(for domain: String, now: Date) async -> ServiceStatus? {
        if ProcessInfo.processInfo.arguments.contains("-UITestMode") {
            return nil
        }
        guard let name = DNSName(presentation: domain) else { return nil }
        let fetchers: [any DNSWireFetching]
        let anchors: [DNSSECTrustAnchor]
        #if DEBUG
        if let injected = testWireFetchers {
            fetchers = injected
        } else {
            fetchers = PinnedDoHFetcher.resolverWalkFetchers()
        }
        anchors = testAnchors ?? SecurityConfiguration.current.ianaRootTrustAnchors
        #else
        fetchers = PinnedDoHFetcher.resolverWalkFetchers()
        anchors = SecurityConfiguration.current.ianaRootTrustAnchors
        #endif
        let verified = await DNSSECResolverWalk.txtCharacterStrings(
            name: name,
            fetchers: fetchers,
            anchors: anchors,
            now: now,
            retiredAnchors: RetiredRootAnchorStore.shared
        )
        switch verified {
        case .verified(let records):
            return ServiceStatusRecordParser.parse(records: records, now: now)
        case .failed:
            return nil
        }
    }

    #if DEBUG
    /// Test seam: replace the system DNS-SD query. Does not open DNS.
    ///
    /// Internal because ``ServiceStatusSystemTXT`` is not part of the Core
    /// public surface. CoreTests reach it with `@testable import Core`.
    func _test_setSystemTXT(
        _ probe: (@Sendable (String) async -> ServiceStatusSystemTXT)?
    ) {
        testSystemTXT = probe
    }

    /// Test seam: fixture wire fetchers and optional anchors for the DoH fallback.
    ///
    /// Internal because ``DNSWireFetching`` is not part of the Core public surface.
    func _test_setWireFetchers(
        _ fetchers: [any DNSWireFetching]?,
        anchors: [DNSSECTrustAnchor]? = nil
    ) {
        testWireFetchers = fetchers
        testAnchors = anchors
    }

    func _test_setCurrentDate(_ provider: @escaping @Sendable () -> Date) {
        currentDate = provider
    }

    func _test_reset() {
        cachedStatus = nil
        lastLookupStartedAt = nil
        lookupInFlight = false
        testSystemTXT = nil
        testWireFetchers = nil
        testAnchors = nil
        testLookupStartCount = 0
        currentDate = { Date() }
        let waiters = joinWaiters
        joinWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    /// DEBUG-only parser of a system outcome, so tests can name `.noCallback`.
    ///
    /// Internal because ``ServiceStatusSystemTXT`` is not part of the Core
    /// public surface.
    func _test_lookupWithSystem(
        _ system: ServiceStatusSystemTXT,
        now: Date
    ) async -> ServiceStatus? {
        currentDate = { now }
        testSystemTXT = { _ in system }
        lastLookupStartedAt = nil
        cachedStatus = nil
        return await lookupIfNeeded()
    }

    /// One synthetic dns_sd callback. Flag bits stay inside Core so tests do not
    /// re-encode `kDNSServiceFlagsSecure`.
    ///
    /// - SeeAlso: ``_test_driveDNSSECCallbacks(_:)``, docs/Service-Status-TXT.md
    enum _TestServiceStatusDNSEvent: Sendable {
        /// TXT data callback (`Add` set).
        case record([String], moreComing: Bool)
        /// Removal (`Add` clear) carrying the copied character-strings.
        case removal([String])
        /// Removal with no usable strings. The reducer fails closed and clears the buffer.
        case removalWithoutUsableStrings
        /// Zero-length Secure status (`Validate` + `Add` + `Secure`).
        case secureStatus(moreComing: Bool)
    }

    /// Disposition of one synthetic callback after the mutex is released.
    enum _TestServiceStatusDNSStep: Sendable, Equatable {
        case waiting
        case alreadyFinished
        case secure(records: [[String]])
        case failed
        case noCallback
    }

    /// Steps plus how many times the session resumed the continuation.
    ///
    /// `completionCount` must be 1 after a finish and 0 while still waiting.
    struct _TestServiceStatusDNSTrace: Sendable, Equatable {
        var steps: [_TestServiceStatusDNSStep]
        var completionCount: Int
    }

    /// Drives the service-status DNS-SD reducer with prepared callbacks.
    ///
    /// Does not open DNS or DNS-SD. A removal drops the matching buffered
    /// record before a later Secure status can publish the set.
    ///
    /// - Parameter events: Callbacks in delivery order.
    /// - Returns: One step per event, and the number of continuation resumes.
    /// - SeeAlso: ``SecurityModelValidator/_test_driveDNSSECCallbacks(_:)``,
    ///   ``ServiceStatusRecordParser``, docs/Service-Status-TXT.md
    static func _test_driveDNSSECCallbacks(
        _ events: [_TestServiceStatusDNSEvent]
    ) -> _TestServiceStatusDNSTrace {
        let completionCount = Mutex(0)
        let context = ServiceStatusQueryContext { _ in
            completionCount.withLock { count in
                count += 1
            }
        }
        var steps: [_TestServiceStatusDNSStep] = []
        steps.reserveCapacity(events.count)
        for event in events {
            let prepared = preparedServiceStatusCallback(for: event)
            let ingest = context.ingestPrepared(
                flags: prepared.flags,
                errorCode: DNSServiceErrorType(kDNSServiceErr_NoError),
                rdlen: prepared.rdlen,
                copied: prepared.copied
            )
            switch ingest {
            case .waiting:
                steps.append(.waiting)
            case .alreadyFinished:
                steps.append(.alreadyFinished)
            case .finish(_, let result):
                // Production `deliver` also `Unmanaged.release`s a retained
                // context. This seam never `passRetained`, so it resumes the
                // completion without that release and without a DNSServiceRef.
                context.completion(result)
                switch result {
                case .secure(let records):
                    steps.append(.secure(records: records))
                case .failed:
                    steps.append(.failed)
                case .noCallback:
                    steps.append(.noCallback)
                }
            }
        }
        let count = completionCount.withLock { $0 }
        return _TestServiceStatusDNSTrace(steps: steps, completionCount: count)
    }
    #endif
}

// MARK: - DNS-SD query (separate from SecurityModelValidator)

/// Claim-once DNS-SD session for the informational TXT name.
///
/// Kept out of ``SecurityModelValidator`` so the allow-list query is unchanged.
/// The 5 s watchdog bounds the system query only. A second outer race would
/// turn a zero-callback silence into `.failed` and skip local verification.
/// After zero callbacks, pinned DoH uses its own 4 s request timeouts.
private enum ServiceStatusDNSQuery {
    static func query(domain: String) async -> ServiceStatusSystemTXT {
        await withCheckedContinuation { continuation in
            let complete: @Sendable (ServiceStatusSystemTXT) -> Void = { result in
                continuation.resume(returning: result)
            }
            let context = ServiceStatusQueryContext(completion: complete)
            let contextPtr = unsafe Unmanaged.passRetained(context).toOpaque()

            let watchdog = DispatchWorkItem { [context] in
                context.handleTimeout()
            }
            context.storeWatchdog(ServiceStatusSendableWatchdog(item: watchdog))
            DispatchQueue.global(qos: .userInitiated).asyncAfter(
                deadline: .now() + ServiceStatusLookup.dnsSDWatchdogTimeout,
                execute: watchdog
            )

            func failSetup(_ result: ServiceStatusSystemTXT, createdRef: DNSServiceRef? = nil, stored: Bool = false) {
                switch context.claimFinish() {
                case .alreadyFinished:
                    if let createdRef = unsafe createdRef, !stored {
                        unsafe DNSServiceRefDeallocate(createdRef)
                    }
                case .won(let bits):
                    unsafe deallocateServiceStatusRef(bits: bits, extra: createdRef)
                    context.releaseAfterFinish()
                    context.completion(result)
                }
            }

            guard let domainCStr = domain.cString(using: .utf8) else {
                failSetup(.failed)
                return
            }

            var serviceRef: DNSServiceRef?
            // SECURITY: Strict DNSSEC validation. The Validate bit is not success.
            // Accept buffered TXT only when a later status callback is Secure.
            let err = unsafe DNSServiceQueryRecord(
                &serviceRef,
                UInt32(kDNSServiceFlagsValidate),
                0,
                domainCStr,
                UInt16(kDNSServiceType_TXT),
                UInt16(kDNSServiceClass_IN),
                serviceStatusDNSCallback,
                contextPtr
            )
            guard err == kDNSServiceErr_NoError, let created = unsafe serviceRef else {
                failSetup(.failed)
                return
            }
            if unsafe !context.storeServiceRef(created) {
                unsafe DNSServiceRefDeallocate(created)
                return
            }
            let setQErr = unsafe DNSServiceSetDispatchQueue(created, context.processingQueue)
            guard setQErr == kDNSServiceErr_NoError else {
                unsafe failSetup(.failed, createdRef: created, stored: true)
                return
            }
        }
    }
}

private enum ServiceStatusFinishClaim: Sendable {
    case alreadyFinished
    case won(serviceRefBits: UInt?)
}

private enum ServiceStatusIngest: Sendable {
    case waiting
    case alreadyFinished
    case finish(serviceRefBits: UInt?, result: ServiceStatusSystemTXT)
}

/// SAFETY: `DispatchWorkItem` is not `Sendable`. This wrapper is shared between
/// the setup path (`asyncAfter`) and the claim-once mutex; the only cross-thread
/// operation is thread-safe `cancel()`.
private struct ServiceStatusSendableWatchdog: @unchecked Sendable {
    let item: DispatchWorkItem
    func cancel() { item.cancel() }
}

/// Copied TXT character-strings. The dns_sd `rdata` pointer is valid only for
/// the callback, so ingest copies before the mutex closure runs.
private enum ServiceStatusCopiedTXT: Sendable {
    case none
    case strings([String])
    case malformed
}

private struct ServiceStatusQuerySession: ~Copyable {
    var didFinish = false
    var serviceRefBits: UInt?
    var watchdog: ServiceStatusSendableWatchdog?
    var records: [[String]] = []
    var sawSecureStatus = false
    var callbackCount = 0
    var malformed = false
}

@safe
private final class ServiceStatusQueryContext: Sendable {
    let completion: @Sendable (ServiceStatusSystemTXT) -> Void
    let session: Mutex<ServiceStatusQuerySession>
    let processingQueue: DispatchQueue

    init(completion: @escaping @Sendable (ServiceStatusSystemTXT) -> Void) {
        self.completion = completion
        self.session = Mutex(ServiceStatusQuerySession())
        self.processingQueue = DispatchQueue(label: "radio.lutheran.dnssd.servicestatus", qos: .userInitiated)
    }

    func claimFinish() -> ServiceStatusFinishClaim {
        session.withLock { state in
            takeFinishClaim(&state)
        }
    }

    func storeWatchdog(_ watchdog: ServiceStatusSendableWatchdog) {
        session.withLock { state in
            if !state.didFinish {
                state.watchdog = watchdog
            }
        }
    }

    func storeServiceRef(_ ref: DNSServiceRef) -> Bool {
        // SAFETY: DNSServiceRef is an opaque C pointer identifier. Store bits only.
        let bits = unsafe UInt(bitPattern: UnsafeRawPointer(ref))
        return session.withLock { state in
            if state.didFinish { return false }
            state.serviceRefBits = bits
            return true
        }
    }

    func handleTimeout() {
        let ingest: ServiceStatusIngest = session.withLock { state in
            if state.didFinish { return .alreadyFinished }
            let silence = state.callbackCount == 0
            switch takeFinishClaim(&state) {
            case .alreadyFinished:
                return .alreadyFinished
            case .won(let bits):
                return .finish(
                    serviceRefBits: bits,
                    result: silence ? .noCallback : .failed
                )
            }
        }
        deliver(ingest)
    }

    func ingest(
        flags: UInt32,
        errorCode: DNSServiceErrorType,
        rdlen: Int,
        rdata: UnsafeRawPointer?
    ) -> ServiceStatusIngest {
        // Copy while the dns_sd callback still owns `rdata`. The mutex closure
        // must stay Sendable, so it receives only the copied strings.
        // SAFETY: `rdata` is borrowed only for this dns_sd callback.
        let copied = unsafe copyServiceStatusTXT(
            flags: flags,
            errorCode: errorCode,
            rdlen: rdlen,
            rdata: rdata
        )
        return session.withLock { state in
            if state.didFinish { return .alreadyFinished }
            state.callbackCount += 1
            if errorCode != kDNSServiceErr_NoError {
                return finish(&state, .failed)
            }
            if serviceStatusIsValidationDelivery(flags: flags, rdlen: rdlen) {
                return reduceValidationStatus(&state, flags: flags)
            }
            return reduceRecord(&state, flags: flags, copied: copied)
        }
    }

    #if DEBUG
    /// Test entry that already holds copied character-strings (no `rdata` borrow).
    ///
    /// Does not open DNS or DNS-SD. Production ingest copies during the callback,
    /// then uses the same reducer.
    func ingestPrepared(
        flags: UInt32,
        errorCode: DNSServiceErrorType,
        rdlen: Int,
        copied: ServiceStatusCopiedTXT
    ) -> ServiceStatusIngest {
        session.withLock { state in
            if state.didFinish { return .alreadyFinished }
            state.callbackCount += 1
            if errorCode != kDNSServiceErr_NoError {
                return finish(&state, .failed)
            }
            if serviceStatusIsValidationDelivery(flags: flags, rdlen: rdlen) {
                return reduceValidationStatus(&state, flags: flags)
            }
            return reduceRecord(&state, flags: flags, copied: copied)
        }
    }
    #endif

    func deliver(_ ingest: ServiceStatusIngest) {
        guard case .finish(let bits, let result) = ingest else { return }
        deallocateServiceStatusRef(bits: bits)
        releaseAfterFinish()
        completion(result)
    }

    func releaseAfterFinish() {
        // Hop `Unmanaged.release` onto the dns_sd queue so a callback already
        // queued there can still `takeUnretainedValue` and observe alreadyFinished.
        processingQueue.async { [self] in
            unsafe Unmanaged.passUnretained(self).release()
        }
    }
}

private func takeFinishClaim(_ state: inout ServiceStatusQuerySession) -> ServiceStatusFinishClaim {
    if state.didFinish { return .alreadyFinished }
    state.didFinish = true
    state.watchdog?.cancel()
    state.watchdog = nil
    let bits = state.serviceRefBits
    state.serviceRefBits = nil
    return .won(serviceRefBits: bits)
}

private func finish(
    _ state: inout ServiceStatusQuerySession,
    _ result: ServiceStatusSystemTXT
) -> ServiceStatusIngest {
    switch takeFinishClaim(&state) {
    case .alreadyFinished:
        return .alreadyFinished
    case .won(let bits):
        return .finish(serviceRefBits: bits, result: result)
    }
}

/// Applies a zero-length status callback. Does not replace buffered TXT except
/// to publish it when Secure status is complete.
///
/// `MoreComing` means another callback is already queued — usually the RRset —
/// so Secure does not finish until that burst ends.
private func reduceValidationStatus(
    _ state: inout ServiceStatusQuerySession,
    flags: UInt32
) -> ServiceStatusIngest {
    if serviceStatusIsSecure(flags) {
        state.sawSecureStatus = true
        if serviceStatusHasMoreComing(flags) {
            return .waiting
        }
        return finishSecureOrMalformed(&state)
    }
    return finish(&state, .failed)
}

/// Copies TXT rdata during the dns_sd callback. Status deliveries and transport
/// errors do not copy. A missing pointer with a non-zero length is malformed.
private func copyServiceStatusTXT(
    flags: UInt32,
    errorCode: DNSServiceErrorType,
    rdlen: Int,
    rdata: UnsafeRawPointer?
) -> ServiceStatusCopiedTXT {
    if errorCode != kDNSServiceErr_NoError {
        return .none
    }
    if serviceStatusIsValidationDelivery(flags: flags, rdlen: rdlen) {
        return .none
    }
    if rdlen == 0 {
        return .strings([])
    }
    guard let rdata = unsafe rdata else { return .malformed }
    // SAFETY: rdata is valid for rdlen bytes only during this callback.
    let start = unsafe rdata.assumingMemoryBound(to: UInt8.self)
    let data = unsafe Data(bytes: start, count: rdlen)
    if let strings = ServiceStatusRecordParser.characterStrings(fromTXTRdata: data) {
        return .strings(strings)
    }
    return .malformed
}

/// Applies one TXT data callback. Buffers character-strings. Does not finish
/// unless Secure status was already observed and this callback ends the burst.
///
/// A removal (`Add` clear) drops one buffered record equal to the copied
/// character-strings and clears the prior Secure mark. A removal with no
/// usable strings (`.none` or `.malformed`) clears the buffer. `dns_sd.h`:
/// when Add is not set, DNSSEC status of the RRSet delivered so far is no
/// longer valid.
private func reduceRecord(
    _ state: inout ServiceStatusQuerySession,
    flags: UInt32,
    copied: ServiceStatusCopiedTXT
) -> ServiceStatusIngest {
    let isAdd = (flags & UInt32(kDNSServiceFlagsAdd)) != 0
    if !isAdd {
        switch copied {
        case .strings(let strings):
            if let index = state.records.firstIndex(of: strings) {
                state.records.remove(at: index)
            }
        case .none, .malformed:
            state.records.removeAll()
        }
        state.sawSecureStatus = false
        return .waiting
    }
    if serviceStatusIsNonSecure(flags) || (flags & UInt32(kDNSServiceFlagsExpiredAnswer)) != 0 {
        return finish(&state, .failed)
    }
    switch copied {
    case .none:
        state.malformed = true
    case .strings(let strings):
        state.records.append(strings)
    case .malformed:
        state.malformed = true
    }
    if serviceStatusIsSecure(flags) {
        state.sawSecureStatus = true
    }
    if state.sawSecureStatus && !serviceStatusHasMoreComing(flags) {
        return finishSecureOrMalformed(&state)
    }
    return .waiting
}

private func finishSecureOrMalformed(
    _ state: inout ServiceStatusQuerySession
) -> ServiceStatusIngest {
    if state.malformed {
        return finish(&state, .failed)
    }
    return finish(&state, .secure(records: state.records))
}

/// Reconstructs a `DNSServiceRef` from the mutex-stored bit pattern and deallocates it.
///
/// When `bits` is non-nil it is the stored identifier. When `bits` is nil,
/// `extra` is a locally created ref that was never stored.
private func deallocateServiceStatusRef(bits: UInt?, extra: DNSServiceRef? = nil) {
    // SAFETY: `DNSServiceRef` is an opaque C pointer. Stored sessions
    // reconstruct from the bit pattern; setup-path `extra` is a ref that
    // was never stored. Never deallocate both (bits take precedence).
    if let bits, let ref = unsafe DNSServiceRef(bitPattern: bits) {
        unsafe DNSServiceRefDeallocate(ref)
        return
    }
    if let extra = unsafe extra {
        unsafe DNSServiceRefDeallocate(extra)
    }
}

private func serviceStatusDNSSECStatusCode(from flags: UInt32) -> UInt32 {
    let accompanying = UInt32(kDNSServiceFlagsMoreComing)
        | UInt32(kDNSServiceFlagsAdd)
        | UInt32(kDNSServiceFlagAnsweredFromCache)
    return flags & ~accompanying
}

private func serviceStatusIsSecure(_ flags: UInt32) -> Bool {
    if (flags & UInt32(kDNSServiceFlagsExpiredAnswer)) != 0 {
        return false
    }
    return serviceStatusDNSSECStatusCode(from: flags) == UInt32(kDNSServiceFlagsSecure)
}

private func serviceStatusIsNonSecure(_ flags: UInt32) -> Bool {
    let code = serviceStatusDNSSECStatusCode(from: flags)
    return code == UInt32(kDNSServiceFlagsInsecure)
        || code == UInt32(kDNSServiceFlagsBogus)
        || code == UInt32(kDNSServiceFlagsIndeterminate)
}

private func serviceStatusIsValidationDelivery(flags: UInt32, rdlen: Int) -> Bool {
    rdlen == 0
        && (flags & UInt32(kDNSServiceFlagsValidate)) != 0
        && (flags & UInt32(kDNSServiceFlagsAdd)) != 0
}

private func serviceStatusHasMoreComing(_ flags: UInt32) -> Bool {
    (flags & UInt32(kDNSServiceFlagsMoreComing)) != 0
}

#if DEBUG
/// Maps a synthetic event onto the prepared callback the production reducer uses.
private func preparedServiceStatusCallback(
    for event: ServiceStatusLookup._TestServiceStatusDNSEvent
) -> (flags: UInt32, rdlen: Int, copied: ServiceStatusCopiedTXT) {
    switch event {
    case .record(let strings, let moreComing):
        var flags = UInt32(kDNSServiceFlagsAdd)
        if moreComing {
            flags |= UInt32(kDNSServiceFlagsMoreComing)
        }
        return (flags, 1, .strings(strings))
    case .removal(let strings):
        return (0, 1, .strings(strings))
    case .removalWithoutUsableStrings:
        return (0, 1, .none)
    case .secureStatus(let moreComing):
        var flags = UInt32(kDNSServiceFlagsSecure)
            | UInt32(kDNSServiceFlagsAdd)
            | UInt32(kDNSServiceFlagsValidate)
        if moreComing {
            flags |= UInt32(kDNSServiceFlagsMoreComing)
        }
        return (flags, 0, .none)
    }
}
#endif

private let serviceStatusDNSCallback: DNSServiceQueryRecordReply = {
    sdRef, flags, interfaceIdx, errorCode, fullName, rrtype, rrclass, rdlen, rdata, ttl, ctx in
    guard let ctx = unsafe ctx else { return }
    let unmanaged = unsafe Unmanaged<ServiceStatusQueryContext>.fromOpaque(ctx)
    let queryCtx = unsafe unmanaged.takeUnretainedValue()
    // SAFETY: rdata is borrowed only for this callback.
    let ingest = unsafe queryCtx.ingest(
        flags: flags,
        errorCode: errorCode,
        rdlen: Int(rdlen),
        rdata: rdata
    )
    queryCtx.deliver(ingest)
}
