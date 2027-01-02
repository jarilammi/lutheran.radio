//
//  SecurityModelValidatorTests.swift
//  Lutheran Radio
//
//  Created by Jari Lammi on 22.3.2026.
//

import Testing
import Foundation
import Synchronization
@testable import Core

/// Mirrors ``SecurityConfiguration/expectedSecurityModel`` for deterministic validator tests.
private let testExpectedSecurityModel = SecurityConfiguration().expectedSecurityModel

@Suite("SecurityModelValidator Tests", .serialized)
struct SecurityModelValidatorTests {
    
    // MARK: - Helper (runs when you call it)
    private func resetValidator() async {
        // Full clean via the test seam: removes any injected fetcher, clears
        // in-memory + UserDefaults cache, and forces .pending state.
        await SecurityModelValidator._test_setTXTFetcher(nil, clearCache: true)
    }
    
    // ------------------------------------------------------------------------
    // Smoke test: can we even create and call the public validation method?
    // ------------------------------------------------------------------------
    @Test("Validation runs without crashing (real DNS)")
    func validationRuns() async {
        await resetValidator()
        
        let validator = SecurityModelValidator.shared
        
        let isValid = await validator.validateSecurityModel()
        
        #expect(isValid == true || isValid == false)
    }
    
    // ------------------------------------------------------------------------
    // State observation after validation
    // ------------------------------------------------------------------------
    @Test("State transitions after validation call")
    func stateAfterValidation() async {
        await resetValidator()
        
        let validator = SecurityModelValidator.shared
        
        let initialState = await validator.currentState
        #expect(
            initialState == .pending || initialState == .success,
            "Should start as .pending or already be successfully validated (singleton)"
        )
        
        let isValid = await validator.validateSecurityModel()
        
        let finalState = await validator.currentState
        
        #expect(
            finalState == .success ||
            finalState == .failedPermanent ||
            finalState == .failedTransient,
            "After validation we must be in a terminal state"
        )
        
        if isValid {
            #expect(finalState == .success)
        } else {
            #expect(finalState == .failedPermanent || finalState == .failedTransient)
        }
    }
    
    // ------------------------------------------------------------------------
    // Reset behavior
    // ------------------------------------------------------------------------
    @Test("Reset transient state")
    func resetTransient() async {
        await resetValidator()
        
        let validator = SecurityModelValidator.shared
        
        _ = await validator.validateSecurityModel()
        
        let stateBefore = await validator.currentState
        
        await validator.resetTransientState()
        
        let stateAfter = await validator.currentState
        
        if stateBefore == .failedTransient {
            #expect(stateAfter != .failedTransient)
        } else {
            #expect(true, "No transient failure → reset has no effect")
        }
    }
    
    // ------------------------------------------------------------------------
    // Permanent invalid check
    // ------------------------------------------------------------------------
    @Test("Permanent invalid flag")
    func permanentFlag() async {
        await resetValidator()
        
        let validator = SecurityModelValidator.shared
        
        _ = await validator.validateSecurityModel()
        
        let isPermanent = await validator.isPermanentlyInvalid
        
        #expect(isPermanent == true || isPermanent == false)
    }
    
    // ============================================================
    // DETERMINISTIC TESTS (moved inside the serialized suite)
    // ============================================================
    
    private func resetForDeterministicTest() async {
        await SecurityModelValidator.shared.resetTransientState()
        await SecurityModelValidator._test_setTXTFetcher(nil, clearCache: true)
    }
    
    private func forceFutureClock() async {
        let farFuture: @Sendable () -> Date = { Date().addingTimeInterval(7200) }
        await SecurityModelValidator._test_setCurrentDate(farFuture)
    }
    
    private func restoreRealClock() async {
        await SecurityModelValidator._test_setCurrentDate { Date() }
    }

    /// The three TXT hosts in ``SecurityConfiguration/securityModelDomains`` order.
    ///
    /// Suffixes stay on that list. Index 0 is the primary, 1 the secondary, 2 the backup.
    private func orderedTXTHosts() throws -> [String] {
        let domains = SecurityConfiguration.current.securityModelDomains
        try #require(domains.count == 3)
        return domains
    }
    
    // MARK: - Success Paths
    
    @Test("Success when primary domain returns the expected model")
    func successViaPrimary() async {
        await resetForDeterministicTest()
        
        await SecurityModelValidator._test_setTXTFetcher { domain in
            // Primary is securitymodels.siikkari.net
            if domain.contains("siikkari.net") {
                return [testExpectedSecurityModel, "other-model"]
            }
            throw NSError(domain: "test.dns", code: -1, userInfo: [NSLocalizedDescriptionKey: "simulated non-primary failure"])
        }
        
        let isValid = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(isValid == true, "Should succeed when model is present on primary")
        
        let state = await SecurityModelValidator.shared.currentState
        #expect(state == .success)
    }
    
    @Test("Success via secondary when primary throws (transient)")
    func successViaSecondaryAfterPrimaryTransient() async {
        await resetForDeterministicTest()
        
        await SecurityModelValidator._test_setTXTFetcher { domain in
            // Unimplemented / empty primary remains transient → secondary serves allow-list.
            if domain.contains("siikkari.net") {
                throw NSError(domain: "test.dns", code: -1001, userInfo: nil)
            }
            if domain.contains("lutheranradio.eu") {
                return [testExpectedSecurityModel]
            }
            throw NSError(domain: "test.dns", code: -1001, userInfo: nil)
        }
        
        let isValid = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(isValid == true)
        
        let state = await SecurityModelValidator.shared.currentState
        #expect(state == .success)
    }

    @Test("Success via final backup when earlier hosts throw (transient)")
    func successViaBackupAfterPrimaryAndSecondaryTransient() async {
        await resetForDeterministicTest()
        
        await SecurityModelValidator._test_setTXTFetcher { domain in
            if domain.contains("lutheranradio.sk") {
                return [testExpectedSecurityModel]
            }
            throw NSError(domain: "test.dns", code: -1001, userInfo: nil)
        }
        
        let isValid = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(isValid == true)
        
        let state = await SecurityModelValidator.shared.currentState
        #expect(state == .success)
    }
    
    // MARK: - Permanent Failure
    
    @Test("Permanent failure when model is not in TXT on a responding domain")
    func permanentFailureModelNotAllowed() async {
        await resetForDeterministicTest()
        await forceFutureClock()
        
        await SecurityModelValidator._test_setTXTFetcher { _ in
            return ["some-other-model", "legacy-model"]
        }
        
        let isValid = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(isValid == false)
        
        let state = await SecurityModelValidator.shared.currentState
        #expect(state == .failedPermanent)
        
        let isPermanent = await SecurityModelValidator.shared.isPermanentlyInvalid
        #expect(isPermanent == true)
        
        await restoreRealClock()
    }
    
    // MARK: - Transient Failure
    
    @Test("Transient failure when both domains throw")
    func transientFailureBothDomainsFail() async {
        await resetForDeterministicTest()
        await forceFutureClock()
        
        await SecurityModelValidator._test_setTXTFetcher { _ in
            throw NSError(domain: "test.dns", code: -1001, userInfo: [NSLocalizedDescriptionKey: "simulated network error"])
        }
        
        let isValid = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(isValid == false)
        
        let state = await SecurityModelValidator.shared.currentState
        #expect(state == .failedTransient)
        
        let isPermanent = await SecurityModelValidator.shared.isPermanentlyInvalid
        #expect(isPermanent == false)
        
        await restoreRealClock()
    }
    
    // MARK: - Cache Behavior (deterministic)
    
    @Test("Concurrent validateSecurityModel coalesces to one fetcher invocation")
    func concurrentValidationCoalesces() async {
        await resetForDeterministicTest()

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var _value = 0
            var value: Int { lock.withLock { _value } }
            func increment() { lock.withLock { _value += 1 } }
        }
        let counter = Counter()

        await SecurityModelValidator._test_setTXTFetcher { _ in
            counter.increment()
            try await Task.sleep(nanoseconds: 200_000_000)
            return [testExpectedSecurityModel]
        }

        async let first = SecurityModelValidator.shared.validateSecurityModel()
        async let second = SecurityModelValidator.shared.validateSecurityModel()
        let results = await (first, second)

        #expect(results.0 == true)
        #expect(results.1 == true)
        #expect(counter.value == 1, "Overlapping validations must share one DNS fetch")
    }

    @Test("Cache hit returns success without calling fetcher again")
    func cacheHitSkipsFetcher() async {
        await resetForDeterministicTest()
        
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var _value = 0
            var value: Int { lock.withLock { _value } }
            func increment() { lock.withLock { _value += 1 } }
        }
        let counter = Counter()
        
        await SecurityModelValidator._test_setTXTFetcher { _ in
            counter.increment()
            return [testExpectedSecurityModel]
        }
        
        let first = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(first == true)
        #expect(counter.value == 1)
        
        await SecurityModelValidator._test_setTXTFetcher({ _ in
            counter.increment()
            return ["completely-different-model"]
        }, clearCache: false)
        
        let second = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(second == true)
        #expect(counter.value == 1, "Fetcher should not have been called again due to cache")
        
        await SecurityModelValidator.shared.resetTransientState()
        await SecurityModelValidator._test_setTXTFetcher({ _ in
            counter.increment()
            return ["completely-different-model"]
        }, clearCache: true)
        
        let afterReset = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(afterReset == false, "Should now see the new (wrong) model and fail permanently")
        #expect(counter.value == 2)
    }

    /// Invariant 1: the 1-hour success pair authorizes only the embedded name that
    /// was checked. A timestamp stored for another name must not skip DNS.
    @Test("Success cached for another embedded name does not skip DNS")
    func successCacheForAnotherModelDoesNotAuthorize() async {
        await resetForDeterministicTest()
        await restoreRealClock()

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var _value = 0
            var value: Int { lock.withLock { _value } }
            func increment() { lock.withLock { _value += 1 } }
        }
        let counter = Counter()

        await SecurityModelValidator._test_setTXTFetcher { _ in
            counter.increment()
            return [testExpectedSecurityModel]
        }

        let first = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(first == true)
        #expect(counter.value == 1)
        #expect(
            UserDefaults.standard.string(forKey: "lastSecurityValidationModel")
                == testExpectedSecurityModel.lowercased()
        )

        UserDefaults.standard.set("sunshinecoast", forKey: "lastSecurityValidationModel")
        await SecurityModelValidator._test_setTXTFetcher({ _ in
            counter.increment()
            return ["revoked-model"]
        }, clearCache: false)

        let second = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(second == false)
        #expect(counter.value == 2, "A different embedded name must not satisfy the success cache")
        #expect(await SecurityModelValidator.shared.isPermanentlyInvalid)
        #expect(UserDefaults.standard.object(forKey: "lastSecurityValidation") == nil)
        #expect(UserDefaults.standard.object(forKey: "lastSecurityValidationModel") == nil)

        await resetForDeterministicTest()
        await restoreRealClock()
    }

    /// Invariant 1: a `Date` written by an older build, with no stored name, is not a hit.
    /// The check removes it and queries. The following success writes both keys.
    @Test("Success timestamp with no embedded name does not skip DNS")
    func legacySuccessTimestampDoesNotAuthorize() async {
        await resetForDeterministicTest()
        await restoreRealClock()

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var _value = 0
            var value: Int { lock.withLock { _value } }
            func increment() { lock.withLock { _value += 1 } }
        }
        let counter = Counter()

        await SecurityModelValidator._test_setTXTFetcher({ _ in
            counter.increment()
            return [testExpectedSecurityModel]
        }, clearCache: false)
        UserDefaults.standard.set(Date(), forKey: "lastSecurityValidation")
        UserDefaults.standard.removeObject(forKey: "lastSecurityValidationModel")

        let result = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(result == true)
        #expect(counter.value == 1, "A date with no model name must not skip DNS")
        #expect(UserDefaults.standard.object(forKey: "lastSecurityValidation") is Date)
        #expect(
            UserDefaults.standard.string(forKey: "lastSecurityValidationModel")
                == testExpectedSecurityModel.lowercased()
        )

        await resetForDeterministicTest()
        await restoreRealClock()
    }
    
    // MARK: - Reset + Seam Interaction
    
    @Test("Reset transient state clears transient failure and allows fresh validation")
    func resetAfterTransientAllowsRetry() async {
        await resetForDeterministicTest()
        await forceFutureClock()
        
        await SecurityModelValidator._test_setTXTFetcher { _ in
            throw NSError(domain: "test.dns", code: -1)
        }
        
        let first = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(first == false)
        let stateAfterFail = await SecurityModelValidator.shared.currentState
        #expect(stateAfterFail == .failedTransient)
        
        await SecurityModelValidator.shared.resetTransientState()
        
        await SecurityModelValidator._test_setTXTFetcher { _ in
            return [testExpectedSecurityModel]
        }
        
        let second = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(second == true)
        let finalState = await SecurityModelValidator.shared.currentState
        #expect(finalState == .success)
        
        await restoreRealClock()
    }

    /// Invariant 1: the success cache is exactly one hour. A stored timestamp
    /// ahead of the device clock used to satisfy `age < modelCacheDuration`
    /// because the age is negative, which skips DNS until that future instant.
    @Test("Success timestamp ahead of the device clock does not skip DNS")
    func futureSuccessTimestampDoesNotAuthorize() async {
        await resetForDeterministicTest()
        await restoreRealClock()

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var _value = 0
            var value: Int { lock.withLock { _value } }
            func increment() { lock.withLock { _value += 1 } }
        }
        let counter = Counter()

        await SecurityModelValidator._test_setTXTFetcher { _ in
            counter.increment()
            return [testExpectedSecurityModel]
        }

        let first = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(first == true)
        #expect(counter.value == 1)

        let clockBehindStoredSuccess = Date().addingTimeInterval(-7_200)
        await SecurityModelValidator._test_setCurrentDate { clockBehindStoredSuccess }
        await SecurityModelValidator._test_setTXTFetcher({ _ in
            counter.increment()
            return ["revoked-model"]
        }, clearCache: false)

        let second = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(second == false, "A future-dated success timestamp must not authorize streaming")
        #expect(counter.value == 2, "DNS must run again after the future timestamp is discarded")
        #expect(await SecurityModelValidator.shared.isPermanentlyInvalid)

        await resetForDeterministicTest()
        await restoreRealClock()
    }

    /// Invariant 1: `.failedPermanent` lasts for the process. Rolling the clock
    /// back into the hour of an earlier success must not return the cache to
    /// `.success` or query DNS again.
    @Test("Permanent failure is not revived by a success timestamp still inside the hour")
    func permanentFailureSurvivesClockRollback() async {
        await resetForDeterministicTest()
        await restoreRealClock()

        await SecurityModelValidator._test_setTXTFetcher { _ in
            [testExpectedSecurityModel]
        }
        let initial = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(initial == true)

        await forceFutureClock()
        await SecurityModelValidator._test_setTXTFetcher({ _ in
            ["some-other-model"]
        }, clearCache: false)
        let denied = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(denied == false)
        #expect(await SecurityModelValidator.shared.isPermanentlyInvalid)

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var _value = 0
            var value: Int { lock.withLock { _value } }
            func increment() { lock.withLock { _value += 1 } }
        }
        let counter = Counter()
        await restoreRealClock()
        await SecurityModelValidator._test_setTXTFetcher({ _ in
            counter.increment()
            return [testExpectedSecurityModel]
        }, clearCache: false)

        let revived = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(revived == false)
        #expect(await SecurityModelValidator.shared.isPermanentlyInvalid)
        #expect(counter.value == 0, "Permanent failure must not re-query or honor the old success hour")

        await resetForDeterministicTest()
        await restoreRealClock()
    }

    /// Zero callbacks plus a verified fixture containing the model is success.
    /// Later hosts are not queried. The fixture is local; DoH is not opened.
    @Test("Zero callbacks with a verified allow-list stop the host walk")
    func zeroCallbacksVerifiedAllowListStopsWalk() async throws {
        await resetForDeterministicTest()
        await SecurityModelValidator._test_setCurrentDate { DNSSECFixtureBuilder.now }
        let built = try DNSSECFixtureBuilder.allowList(
            txt: "dallas,montereypark,\(testExpectedSecurityModel)"
        )
        let seen = Mutex<[String]>([])
        await SecurityModelValidator._test_setSystemTXT { domain in
            seen.withLock { $0.append(domain) }
            return .noCallback
        }
        await SecurityModelValidator._test_setWireFetcher(built.fetcher)
        await SecurityModelValidator._test_setTrustAnchors(built.anchors)
        let accepted = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(accepted)
        #expect(seen.withLock { $0 } == [SecurityConfiguration.current.securityModelDomains[0]])
        await resetForDeterministicTest()
        await restoreRealClock()
    }

    /// A verified set that omits the model is permanent. The next host is not consulted.
    @Test("Zero callbacks with a verified omission are permanent")
    func zeroCallbacksVerifiedOmissionIsPermanent() async throws {
        await resetForDeterministicTest()
        await SecurityModelValidator._test_setCurrentDate { DNSSECFixtureBuilder.now }
        let built = try DNSSECFixtureBuilder.allowList(txt: "other-model")
        let seen = Mutex<[String]>([])
        await SecurityModelValidator._test_setSystemTXT { domain in
            seen.withLock { $0.append(domain) }
            return .noCallback
        }
        await SecurityModelValidator._test_setWireFetcher(built.fetcher)
        await SecurityModelValidator._test_setTrustAnchors(built.anchors)
        let accepted = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(accepted == false)
        #expect(await SecurityModelValidator.shared.isPermanentlyInvalid)
        #expect(seen.withLock { $0 } == [SecurityConfiguration.current.securityModelDomains[0]])
        let queries = built.fetcher.queries.withLock { $0 }
        #expect(queries.allSatisfy { !$0.contains("lutheranradio") })
        await resetForDeterministicTest()
        await restoreRealClock()
    }

    // MARK: - Authoritative stop (DEBUG TXT fetcher)

    // A returned set is the authoritative answer, including an empty set.
    // A throw is transient and advances. These four tests do not install a wire fetcher.

    /// Invariant 1 point 3. The primary returns a non-empty set of other names
    /// and omits ``expectedSecurityModel``. The secondary would return a set
    /// that contains the model, and the backup would throw. The walk stops on
    /// the primary: permanent failure, and the fetcher is entered only for
    /// ``securityModelDomains[0]``.
    ///
    /// - SeeAlso: ``SecurityModelValidator``, ``<doc:Security-Invariants>``
    @Test("Primary omission does not ask the secondary")
    func authoritativeOmissionOnPrimaryDoesNotAskSecondary() async throws {
        await resetForDeterministicTest()
        let domains = try orderedTXTHosts()
        let omission: Set<String> = ["other-model", "legacy-model"]
        try #require(omission.isEmpty == false)
        try #require(omission.contains(testExpectedSecurityModel) == false)
        let seen = Mutex<[String]>([])
        await SecurityModelValidator._test_setTXTFetcher { domain in
            seen.withLock { $0.append(domain) }
            if domain == domains[0] {
                return omission
            }
            if domain == domains[1] {
                return [testExpectedSecurityModel]
            }
            throw NSError(domain: "test.dns", code: -1001)
        }

        let accepted = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(accepted == false)
        #expect(await SecurityModelValidator.shared.currentState == .failedPermanent)
        #expect(await SecurityModelValidator.shared.isPermanentlyInvalid)
        #expect(seen.withLock { $0 } == [domains[0]])
        await resetForDeterministicTest()
    }

    /// Invariant 1 points 1 and 3. The primary returns an empty set. That return
    /// is an authoritative empty answer. The secondary would return a set that
    /// contains ``expectedSecurityModel``. The walk stops on the primary:
    /// permanent failure, and the fetcher is entered only for
    /// ``securityModelDomains[0]``.
    ///
    /// - SeeAlso: ``SecurityModelValidator``, ``<doc:Security-Invariants>``
    @Test("Primary empty set does not ask the secondary")
    func authoritativeEmptyOnPrimaryDoesNotAskSecondary() async throws {
        await resetForDeterministicTest()
        let domains = try orderedTXTHosts()
        let seen = Mutex<[String]>([])
        await SecurityModelValidator._test_setTXTFetcher { domain in
            seen.withLock { $0.append(domain) }
            if domain == domains[0] {
                return []
            }
            if domain == domains[1] {
                return [testExpectedSecurityModel]
            }
            throw NSError(domain: "test.dns", code: -1001)
        }

        let accepted = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(accepted == false)
        #expect(await SecurityModelValidator.shared.currentState == .failedPermanent)
        #expect(await SecurityModelValidator.shared.isPermanentlyInvalid)
        #expect(seen.withLock { $0 } == [domains[0]])
        await resetForDeterministicTest()
    }

    /// Invariant 1 points 4 then 3. The primary throws. The secondary returns a
    /// non-empty set that omits ``expectedSecurityModel``. The backup would
    /// return a set that contains the model. The walk stops on the secondary:
    /// permanent failure, and the fetcher is entered only for the first two
    /// ``securityModelDomains``.
    ///
    /// - SeeAlso: ``SecurityModelValidator``, ``<doc:Security-Invariants>``
    @Test("Secondary omission does not ask the backup")
    func authoritativeOmissionOnSecondaryDoesNotAskBackup() async throws {
        await resetForDeterministicTest()
        let domains = try orderedTXTHosts()
        let omission: Set<String> = ["other-model", "legacy-model"]
        try #require(omission.isEmpty == false)
        try #require(omission.contains(testExpectedSecurityModel) == false)
        let seen = Mutex<[String]>([])
        await SecurityModelValidator._test_setTXTFetcher { domain in
            seen.withLock { $0.append(domain) }
            if domain == domains[0] {
                throw NSError(domain: "test.dns", code: -1001)
            }
            if domain == domains[1] {
                return omission
            }
            if domain == domains[2] {
                return [testExpectedSecurityModel]
            }
            throw NSError(domain: "test.dns", code: -1001)
        }

        let accepted = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(accepted == false)
        #expect(await SecurityModelValidator.shared.currentState == .failedPermanent)
        #expect(await SecurityModelValidator.shared.isPermanentlyInvalid)
        #expect(seen.withLock { $0 } == Array(domains.prefix(2)))
        await resetForDeterministicTest()
    }

    /// Invariant 1 points 4 then 2. The primary throws. The secondary returns a
    /// set that contains ``expectedSecurityModel`` and an extra name. The backup
    /// would return a different set that also contains the model. Success is
    /// membership in the secondary set. The fetcher is entered only for the
    /// first two ``securityModelDomains``.
    ///
    /// - SeeAlso: ``SecurityModelValidator``, ``<doc:Security-Invariants>``
    @Test("The first authoritative allow-list stops the walk")
    func firstAuthoritativeAllowListStopsBeforeBackup() async throws {
        await resetForDeterministicTest()
        let domains = try orderedTXTHosts()
        let secondaryAllowList: Set<String> = [testExpectedSecurityModel, "other-model"]
        let backupAllowList: Set<String> = [testExpectedSecurityModel, "backup-only-model"]
        try #require(secondaryAllowList.contains(testExpectedSecurityModel))
        try #require(backupAllowList.contains(testExpectedSecurityModel))
        try #require(secondaryAllowList != backupAllowList)
        let seen = Mutex<[String]>([])
        await SecurityModelValidator._test_setTXTFetcher { domain in
            seen.withLock { $0.append(domain) }
            if domain == domains[0] {
                throw NSError(domain: "test.dns", code: -1001)
            }
            if domain == domains[1] {
                return secondaryAllowList
            }
            if domain == domains[2] {
                return backupAllowList
            }
            throw NSError(domain: "test.dns", code: -1001)
        }

        let accepted = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(accepted == true)
        #expect(await SecurityModelValidator.shared.currentState == .success)
        #expect(await SecurityModelValidator.shared.isPermanentlyInvalid == false)
        #expect(seen.withLock { $0 } == Array(domains.prefix(2)))
        await resetForDeterministicTest()
    }

    /// A delivered non-Secure status is not replaced by a fixture that would verify.
    @Test("Insecure status is not replaced by local verification")
    func insecureStatusIsNotReplaced() async throws {
        await resetForDeterministicTest()
        let built = try DNSSECFixtureBuilder.allowList(txt: testExpectedSecurityModel)
        await SecurityModelValidator._test_setSystemTXT { _ in
            .transient(NSError(domain: "dnssec", code: -1))
        }
        await SecurityModelValidator._test_setWireFetcher(built.fetcher)
        await SecurityModelValidator._test_setTrustAnchors(built.anchors)
        let accepted = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(accepted == false)
        #expect(await SecurityModelValidator.shared.isPermanentlyInvalid == false)
        #expect(built.fetcher.queries.withLock { $0 }.isEmpty)
        await resetForDeterministicTest()
    }

    // MARK: - Iterative walk after DNS-SD and DoH fail

    /// Records queries and returns no message. Used as a failing DoH or iterative fetcher.
    private final class SilentDNSFetcher: DNSWireFetching, @unchecked Sendable {
        let queries = Mutex<[String]>([])

        func response(toQuery wire: Data) async -> DNSWireDelivery? {
            if let message = DNSMessage.parse(wire), let question = message.questions.first {
                queries.withLock { $0.append("\(question.name.presentation)|\(question.type)") }
            }
            return nil
        }
    }

    /// Installs the last-resort seams. DNS-SD is silent, DoH fails, and the
    /// iterative fetcher is the only remaining source. Fixtures only.
    private func installLastResort(
        iterative: any DNSWireFetching,
        anchors: [DNSSECTrustAnchor],
        system: (@Sendable (String) -> SystemTXTOutcome)? = nil,
        wire: (any DNSWireFetching)? = nil
    ) async {
        await resetForDeterministicTest()
        await SecurityModelValidator._test_setCurrentDate { DNSSECFixtureBuilder.now }
        await SecurityModelValidator._test_setSystemTXT(system ?? { _ in .noCallback })
        await SecurityModelValidator._test_setWireFetcher(wire ?? SilentDNSFetcher())
        await SecurityModelValidator._test_setIterativeFetcher(iterative)
        await SecurityModelValidator._test_setTrustAnchors(anchors)
    }

    /// A verified DoH set stops the host walk. The iterative fetcher is not asked.
    @Test("Verified DoH does not start the iterative walk")
    func verifiedDoHDoesNotStartIterativeWalk() async throws {
        let built = try DNSSECFixtureBuilder.allowList(
            txt: "dallas,montereypark,\(testExpectedSecurityModel)"
        )
        let iterative = SilentDNSFetcher()
        await installLastResort(iterative: iterative, anchors: built.anchors, wire: built.fetcher)
        let accepted = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(accepted)
        #expect(iterative.queries.withLock { $0 }.isEmpty)
        await resetForDeterministicTest()
        await restoreRealClock()
    }

    /// A Secure DNS-SD answer stops. The iterative fetcher is not asked.
    @Test("Secure DNS-SD does not start the iterative walk")
    func secureDNSSDDoesNotStartIterativeWalk() async throws {
        let built = try DNSSECFixtureBuilder.allowList(txt: testExpectedSecurityModel)
        let iterative = SilentDNSFetcher()
        await installLastResort(
            iterative: iterative,
            anchors: built.anchors,
            system: { _ in .authoritative([testExpectedSecurityModel]) },
            wire: built.fetcher
        )
        let accepted = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(accepted)
        #expect(iterative.queries.withLock { $0 }.isEmpty)
        #expect(built.fetcher.queries.withLock { $0 }.isEmpty)
        await resetForDeterministicTest()
        await restoreRealClock()
    }

    /// A delivered non-Secure status stays transient. The iterative walk does not replace it.
    @Test("Non-Secure DNS-SD does not start the iterative walk")
    func nonSecureDNSSDDoesNotStartIterativeWalk() async throws {
        let built = try DNSSECFixtureBuilder.allowList(txt: testExpectedSecurityModel)
        let iterative = built.fetcher
        await installLastResort(
            iterative: iterative,
            anchors: built.anchors,
            system: { _ in .transient(NSError(domain: "dnssec", code: -1)) },
            wire: SilentDNSFetcher()
        )
        let accepted = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(accepted == false)
        #expect(await SecurityModelValidator.shared.isPermanentlyInvalid == false)
        #expect(iterative.queries.withLock { $0 }.isEmpty)
        await resetForDeterministicTest()
        await restoreRealClock()
    }

    /// A timeout after a DNS-SD callback stays transient. The iterative walk does not run.
    @Test("Timeout after a DNS-SD callback does not start the iterative walk")
    func timeoutAfterCallbackDoesNotStartIterativeWalk() async throws {
        let built = try DNSSECFixtureBuilder.allowList(txt: testExpectedSecurityModel)
        let iterative = built.fetcher
        await installLastResort(
            iterative: iterative,
            anchors: built.anchors,
            system: { _ in .transient(NSError(domain: "dnssd", code: -999)) },
            wire: SilentDNSFetcher()
        )
        let accepted = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(accepted == false)
        #expect(await SecurityModelValidator.shared.currentState == .failedTransient)
        #expect(iterative.queries.withLock { $0 }.isEmpty)
        await resetForDeterministicTest()
        await restoreRealClock()
    }

    /// The iterative walk starts only after all three hosts have failed DNS-SD and DoH.
    @Test("Iterative walk starts only after all three hosts fail DNS-SD and DoH")
    func iterativeWalkStartsOnlyAfterAllThreeHostsFail() async throws {
        let built = try DNSSECFixtureBuilder.allowList(
            txt: "dallas,montereypark,\(testExpectedSecurityModel)"
        )
        let seen = Mutex<[String]>([])
        await installLastResort(
            iterative: built.fetcher,
            anchors: built.anchors,
            system: { domain in
                seen.withLock { $0.append(domain) }
                return .noCallback
            }
        )
        let accepted = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(accepted)
        #expect(seen.withLock { $0 } == SecurityConfiguration.current.securityModelDomains)
        #expect(built.fetcher.queries.withLock { $0 }.contains { $0.hasPrefix("securitymodels.siikkari.net|") })
        await resetForDeterministicTest()
        await restoreRealClock()
    }

    /// A later host that returns Secure still stops the walk before the iterative path.
    @Test("A later Secure host stops before the iterative walk")
    func laterSecureHostStopsBeforeIterativeWalk() async throws {
        let built = try DNSSECFixtureBuilder.allowList(txt: testExpectedSecurityModel)
        let iterative = SilentDNSFetcher()
        let domains = try orderedTXTHosts()
        await installLastResort(
            iterative: iterative,
            anchors: built.anchors,
            system: { domain in
                if domain == domains[1] {
                    return .authoritative([testExpectedSecurityModel])
                }
                return .noCallback
            }
        )
        let accepted = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(accepted)
        #expect(iterative.queries.withLock { $0 }.isEmpty)
        await resetForDeterministicTest()
        await restoreRealClock()
    }

    /// A verified iterative set that omits the model is permanent and stops.
    @Test("Verified iterative omission is permanent")
    func verifiedIterativeOmissionIsPermanent() async throws {
        let built = try DNSSECFixtureBuilder.allowList(txt: "other-model")
        await installLastResort(iterative: built.fetcher, anchors: built.anchors)
        let accepted = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(accepted == false)
        #expect(await SecurityModelValidator.shared.isPermanentlyInvalid)
        let queries = built.fetcher.queries.withLock { $0 }
        #expect(queries.contains { $0.hasPrefix("securitymodels.siikkari.net|") })
        #expect(queries.allSatisfy { !$0.contains("lutheranradio") })
        await resetForDeterministicTest()
        await restoreRealClock()
    }

    /// A missing iterative TXT set stays temporary. It is not a permanent omission.
    @Test("Missing iterative TXT stays temporary")
    func missingIterativeTXTStaysTemporary() async throws {
        let built = try DNSSECFixtureBuilder.allowList(txt: testExpectedSecurityModel, omitTXTRecords: true)
        await installLastResort(iterative: built.fetcher, anchors: built.anchors)
        let accepted = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(accepted == false)
        #expect(await SecurityModelValidator.shared.isPermanentlyInvalid == false)
        #expect(await SecurityModelValidator.shared.currentState == .failedTransient)
        await resetForDeterministicTest()
        await restoreRealClock()
    }

    /// A corrupt iterative signature stays temporary and walks the next eligible host.
    @Test("Iterative signature failure walks the next host")
    func iterativeSignatureFailureWalksNextHost() async throws {
        let built = try DNSSECFixtureBuilder.allowList(txt: testExpectedSecurityModel, corruptTXT: true)
        await installLastResort(iterative: built.fetcher, anchors: built.anchors)
        let accepted = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(accepted == false)
        #expect(await SecurityModelValidator.shared.isPermanentlyInvalid == false)
        let queries = built.fetcher.queries.withLock { $0 }
        #expect(queries.contains { $0.contains("lutheranradio.eu") || $0.hasPrefix("eu|") })
        await resetForDeterministicTest()
        await restoreRealClock()
    }

    /// If the first iterative host cannot use port 53, later hosts are not asked.
    @Test("First iterative transport failure skips later hosts")
    func firstIterativeTransportFailureSkipsLaterHosts() async throws {
        let built = try DNSSECFixtureBuilder.allowList(txt: testExpectedSecurityModel)
        let iterative = SilentDNSFetcher()
        await installLastResort(iterative: iterative, anchors: built.anchors)
        let accepted = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(accepted == false)
        #expect(await SecurityModelValidator.shared.currentState == .failedTransient)
        let queries = iterative.queries.withLock { $0 }
        #expect(queries.isEmpty == false)
        #expect(queries.allSatisfy { !$0.contains("lutheranradio") && !$0.hasPrefix("eu|") && !$0.hasPrefix("sk|") })
        await resetForDeterministicTest()
        await restoreRealClock()
    }

    /// The ceiling returns the existing transient failure and does not accept a verified set.
    @Test("Allow-list ceiling returns transient and does not accept")
    func allowListCeilingReturnsTransientWithoutAccepting() async throws {
        let built = try DNSSECFixtureBuilder.allowList(txt: testExpectedSecurityModel)
        let iterative = built.fetcher
        await installLastResort(iterative: iterative, anchors: built.anchors, wire: built.fetcher)
        await SecurityModelValidator._test_setAllowListCheckCeiling(0)
        let accepted = await SecurityModelValidator.shared.validateSecurityModel()
        #expect(accepted == false)
        #expect(await SecurityModelValidator.shared.currentState == .failedTransient)
        #expect(await SecurityModelValidator.shared.isPermanentlyInvalid == false)
        #expect(built.fetcher.queries.withLock { $0 }.isEmpty)
        await resetForDeterministicTest()
        await restoreRealClock()
    }
}

// MARK: - QueryContext claim-once (Mutex session, no DNS)

@Suite("QueryContext claim-once (Mutex session)")
struct QueryContextClaimOnceTests {

    /// Protects the claim-once invariant: watchdog vs `dnsQueryCallback` cannot
    /// both finish the same DNS-SD session (`DNSServiceRefDeallocate` /
    /// `continuation.resume` / `rdata` parse).
    @Test("First claimFinish wins; the second is alreadyFinished")
    func firstClaimWinsSecondAlreadyFinished() {
        let result = SecurityModelValidator._test_queryContextClaimFinishIsOnce()
        #expect(result.firstWon, "First claimFinish must win the session")
        #expect(result.secondAlreadyFinished, "Second claimFinish must be alreadyFinished")
    }

    /// Same invariant under concurrent callers (Mutex, not a single-thread flag).
    @Test("Concurrent claimFinish produces exactly one winner")
    func concurrentClaimsProduceExactlyOneWinner() {
        let winners = SecurityModelValidator._test_queryContextConcurrentClaimWinnerCount()
        #expect(winners == 1, "Exactly one racing claimFinish may win; got \(winners)")
    }
}

// MARK: - DNSSEC status callback (no live DNS)

@Suite("DNSSEC status is separate from TXT rdata")
struct DNSSECStatusDeliveryTests {

    /// Invariant 1: the Validate bit means status is available, not that the
    /// RRset was authenticated. A data callback that only echoes Validate must
    /// not finish the session or accept the allow-list.
    @Test("Validate bit on TXT rdata does not accept the record")
    func validateBitOnRdataDoesNotAccept() {
        let trace = SecurityModelValidator._test_driveDNSSECCallbacks([
            .record(["kailuakona"], moreComing: false, includeValidateBit: true)
        ])
        #expect(trace.steps == [.waiting])
        #expect(trace.completionCount == 0)
    }

    /// Invariant 1: buffer the TXT set until Secure status. The zero-length
    /// status callback must not replace that set with an empty allow-list.
    @Test("Secure status accepts the buffered TXT set once")
    func secureStatusAcceptsBufferedSet() {
        let trace = SecurityModelValidator._test_driveDNSSECCallbacks([
            .record(["dallas", "montereypark", "kailuakona"], moreComing: false, includeValidateBit: false),
            .secureStatus(moreComing: false),
            .secureStatus(moreComing: false)
        ])
        #expect(trace.steps == [
            .waiting,
            .success(["dallas", "montereypark", "kailuakona"]),
            .alreadyFinished
        ])
        #expect(trace.completionCount == 1)
    }

    /// Invariant 1: Secure status with no records is an authoritative empty answer,
    /// not a transient failure. The host walk then permanent-fails if the model is absent.
    @Test("Secure status with no rdata is an empty authoritative set")
    func secureStatusAloneIsEmptyAuthoritativeSet() {
        let trace = SecurityModelValidator._test_driveDNSSECCallbacks([
            .secureStatus(moreComing: false)
        ])
        #expect(trace.steps == [.success([])])
        #expect(trace.completionCount == 1)
    }

    /// Status may be queued ahead of the RRset (`MoreComing`). Do not finish empty.
    @Test("Secure status with MoreComing waits for the following TXT callback")
    func secureStatusWithMoreComingWaitsForRdata() {
        let trace = SecurityModelValidator._test_driveDNSSECCallbacks([
            .secureStatus(moreComing: true),
            .record(["kailuakona"], moreComing: false, includeValidateBit: false)
        ])
        #expect(trace.steps == [
            .waiting,
            .success(["kailuakona"])
        ])
        #expect(trace.completionCount == 1)
    }

    /// Cache bit must not hide Secure. Expired Secure is not accepted.
    @Test("Cached Secure is accepted and expired Secure is transient")
    func cachedSecureAcceptedExpiredSecureRejected() {
        let cached = SecurityModelValidator._test_driveDNSSECCallbacks([
            .record(["kailuakona"], moreComing: false, includeValidateBit: false),
            .secureCachedStatus
        ])
        #expect(cached.steps == [.waiting, .success(["kailuakona"])])
        #expect(cached.completionCount == 1)

        let expired = SecurityModelValidator._test_driveDNSSECCallbacks([
            .record(["kailuakona"], moreComing: false, includeValidateBit: false),
            .expiredSecureStatus
        ])
        #expect(expired.steps == [
            .waiting,
            .failure(domain: "dnssec", code: -1)
        ])
        #expect(expired.completionCount == 1)
    }

    /// Invariant 1: insecure, bogus, indeterminate, and Validate without a status
    /// code are transient. They must not publish the buffered names.
    @Test(
        "Non-secure status is a transient dnssec failure",
        arguments: [
            SecurityModelValidator._TestDNSSECEvent.insecureStatus,
            .bogusStatus,
            .indeterminateStatus,
            .statusBitOnly
        ]
    )
    func nonSecureStatusIsTransient(status: SecurityModelValidator._TestDNSSECEvent) {
        let trace = SecurityModelValidator._test_driveDNSSECCallbacks([
            .record(["kailuakona"], moreComing: false, includeValidateBit: false),
            status
        ])
        #expect(trace.steps == [
            .waiting,
            .failure(domain: "dnssec", code: -1)
        ])
        #expect(trace.completionCount == 1)
    }

    /// A removal before finish invalidates Secure and drops those names.
    @Test("Removal before Secure status drops the removed names")
    func removalBeforeStatusDropsNames() {
        let trace = SecurityModelValidator._test_driveDNSSECCallbacks([
            .record(["dallas", "kailuakona"], moreComing: false, includeValidateBit: false),
            .removal(["dallas"]),
            .secureStatus(moreComing: false)
        ])
        #expect(trace.steps == [
            .waiting,
            .waiting,
            .success(["kailuakona"])
        ])
        #expect(trace.completionCount == 1)
    }

    /// Several TXT callbacks union before the status callback.
    @Test("Multiple TXT callbacks union before Secure status")
    func multipleRecordsUnion() {
        let trace = SecurityModelValidator._test_driveDNSSECCallbacks([
            .record(["dallas"], moreComing: true, includeValidateBit: false),
            .record(["kailuakona"], moreComing: false, includeValidateBit: false),
            .secureStatus(moreComing: false)
        ])
        #expect(trace.steps == [
            .waiting,
            .waiting,
            .success(["dallas", "kailuakona"])
        ])
        #expect(trace.completionCount == 1)
    }

    /// Transport errors finish immediately and a later callback cannot resume again.
    @Test("Transport error claims the session once")
    func transportErrorClaimsOnce() {
        let trace = SecurityModelValidator._test_driveDNSSECCallbacks([
            .transportError(-65568),
            .secureStatus(moreComing: false)
        ])
        #expect(trace.steps == [
            .failure(domain: "dnssd", code: -65568),
            .alreadyFinished
        ])
        #expect(trace.completionCount == 1)
    }

    /// The watchdog distinguishes silence from a timeout after callbacks, and from a session that already finished.
    @Test("Timeout kind is silence only when no callback arrived")
    func timeoutKindDistinguishesSilence() {
        #expect(SecurityModelValidator._test_timeoutKind(after: []) == .silence)
        #expect(SecurityModelValidator._test_timeoutKind(after: [
            .record(["kailuakona"], moreComing: false, includeValidateBit: false)
        ]) == .afterCallbacks)
        #expect(SecurityModelValidator._test_timeoutKind(after: [
            .record(["kailuakona"], moreComing: false, includeValidateBit: false),
            .secureStatus(moreComing: false)
        ]) == .alreadyFinished)
    }
}

// MARK: - Pure Parser Tests (safe to run in parallel)

@Suite("parseInlineTXTRecord (pure DNS TXT parser) Tests")
struct ParseInlineTXTRecordTests {
    
    private func block(_ string: String) -> Data {
        var data = Data()
        let bytes = Data(string.utf8)
        precondition(bytes.count <= 255, "TXT label too long for test")
        data.append(UInt8(bytes.count))
        data.append(bytes)
        return data
    }
    
    private func multiBlock(_ strings: [String]) -> Data {
        strings.reduce(into: Data()) { $0.append(block($1)) }
    }
    
    @Test("Empty or structurally invalid inputs produce empty set", arguments: [
        Data(), Data([0]), Data([3, 0x61, 0x62]), Data([10, 0x61, 0x62, 0x63])
    ])
    func emptyOrInvalidInputs(data: Data) {
        let result = SecurityModelValidator._test_parseInlineTXTRecord(data)
        #expect(result.isEmpty)
    }
    
    @Test("Single model (various casing and whitespace)", arguments: [
        ("fredericksburg", Set(["fredericksburg"])),
        ("FREDERICKSBURG", Set(["fredericksburg"])),
        ("  fredericksburg  ", Set(["fredericksburg"])),
        ("\tfredericksburg\n", Set(["fredericksburg"]))
    ])
    func singleModel(input: String, expected: Set<String>) {
        let data = block(input)
        #expect(SecurityModelValidator._test_parseInlineTXTRecord(data) == expected)
    }
    
    @Test("Comma-separated models in a single TXT string")
    func commaSeparatedSingleBlock() {
        let data = block("fredericksburg, brenham , landvetter")
        let result = SecurityModelValidator._test_parseInlineTXTRecord(data)
        #expect(result == Set(["fredericksburg", "brenham", "landvetter"]))
    }
    
    @Test("Multiple separate TXT strings (multi-block)")
    func multipleSeparateBlocks() {
        let data = multiBlock([
            "fredericksburg,brenham",
            "landvetter",
            "  other-model  "
        ])
        let result = SecurityModelValidator._test_parseInlineTXTRecord(data)
        #expect(result == Set(["fredericksburg", "brenham", "landvetter", "other-model"]))
    }
    
    @Test("Whitespace around commas and models is trimmed; empty segments dropped")
    func trimmingAndEmptySegments() {
        let data = block("  fredericksburg  ,  , , brenham ,  , landvetter  ")
        let result = SecurityModelValidator._test_parseInlineTXTRecord(data)
        #expect(result == Set(["fredericksburg", "brenham", "landvetter"]))
    }
    
    @Test("Only commas and whitespace produces empty set")
    func onlyCommasAndWhitespace() {
        let data = block("  , ,  ,   ")
        let result = SecurityModelValidator._test_parseInlineTXTRecord(data)
        #expect(result.isEmpty)
    }
    
    @Test("Mixed blocks with some only-whitespace are handled cleanly")
    func mixedValidAndEmptyBlocks() {
        let data = multiBlock([
            "fredericksburg",
            "   , ,  ",
            "brenham, landvetter"
        ])
        let result = SecurityModelValidator._test_parseInlineTXTRecord(data)
        #expect(result == Set(["fredericksburg", "brenham", "landvetter"]))
    }
    
    @Test("Duplicates across blocks are deduplicated (Set semantics)")
    func duplicateModelsAcrossBlocks() {
        let data = multiBlock([
            "fredericksburg,brenham",
            "fredericksburg",
            "brenham, landvetter"
        ])
        let result = SecurityModelValidator._test_parseInlineTXTRecord(data)
        #expect(result == Set(["fredericksburg", "brenham", "landvetter"]))
    }
    
    @Test("Non-UTF8 bytes in a block cause that block to be skipped (not crash)")
    func nonUTF8BlockIsSkipped() {
        var data = block("fredericksburg")
        data.append(0x03)
        data.append(0x80)
        data.append(0x81)
        data.append(0x82)
        let result = SecurityModelValidator._test_parseInlineTXTRecord(data)
        #expect(result == Set(["fredericksburg"]))
    }
    
    @Test("Maximum-length (255 byte) label is accepted")
    func maximumLengthLabel() {
        let longModel = String(repeating: "a", count: 255)
        let data = block(longModel)
        let result = SecurityModelValidator._test_parseInlineTXTRecord(data)
        #expect(result == Set([longModel]))
    }
    
    @Test("Label that would exceed 255 bytes is impossible (UInt8 length) but 255 is the effective max")
    func lengthByteMaxIs255() {
        let maxLabel = String(repeating: "x", count: 255)
        let data = block(maxLabel)
        #expect(SecurityModelValidator._test_parseInlineTXTRecord(data).count == 1)
    }
    
    @Test("Realistic multi-domain TXT record with mixed formatting")
    func realisticMixedFormatting() {
        let data = multiBlock([
            "fredericksburg , brenham",
            "landvetter,other",
            "  LEGACY-MODEL  "
        ])
        let result = SecurityModelValidator._test_parseInlineTXTRecord(data)
        #expect(result == Set(["fredericksburg", "brenham", "landvetter", "other", "legacy-model"]))
    }
    
    @Test("Empty model names after trimming are never emitted")
    func emptyModelNamesNeverEmitted() {
        let data = block(",,,   ,fredericksburg,,,")
        let result = SecurityModelValidator._test_parseInlineTXTRecord(data)
        #expect(result == Set(["fredericksburg"]))
    }
}
