//
//  ProcessedActionIdOrderTests.swift
//  Lutheran RadioTests
//
//  ``processedActionIds`` keeps insertion order. After twelve inserts, the
//  first two ids are gone and the last ten remain, in that order. A repeat of
//  an id still in the list is ignored. This test does not start audio.
//
//  - SeeAlso: ``RadioPlayerCoordinator/recordProcessedActionId(_:)``,
//    ``RadioPlayerCoordinator/boundProcessedActionIdsToNewest()``,
//    ``RadioPlayerCoordinator/processedActionIds``,
//    CODING_AGENT.md (Test documentation).
//
//  Created by Jari Lammi on 11.12.2026.
//

import XCTest
@testable import Lutheran_Radio

/// Widget action-id dedup keeps the newest ids in the order they were recorded.
final class ProcessedActionIdOrderTests: XCTestCase {

    /// Inserting twelve action ids keeps the last ten in insertion order.
    ///
    /// The first two ids are dropped. A later insert of an id still in the
    /// list does not grow the list. No playback, network, or widget drain runs.
    ///
    /// - SeeAlso: ``RadioPlayerCoordinator/recordProcessedActionId(_:)``,
    ///   ``RadioPlayerCoordinator/boundProcessedActionIdsToNewest()``
    @MainActor
    func testProcessedActionIdsKeepTheLastTenInInsertionOrder() {
        let coordinator = RadioPlayerCoordinator(
            backgroundImageController: BackgroundImageController(),
            streamingPlayer: DirectStreamingPlayer.shared
        )
        let ids = (0..<12).map { "action-\($0)" }
        for id in ids {
            XCTAssertTrue(
                coordinator.recordProcessedActionId(id),
                "A new id must be recorded"
            )
        }
        let kept = Array(ids.suffix(10))
        XCTAssertEqual(coordinator.processedActionIds, kept)
        XCTAssertFalse(coordinator.processedActionIds.contains(ids[0]))
        XCTAssertFalse(coordinator.processedActionIds.contains(ids[1]))
        XCTAssertFalse(
            coordinator.recordProcessedActionId(ids[11]),
            "An id still in the last 10 must stay a dedup hit"
        )
        XCTAssertEqual(coordinator.processedActionIds, kept)
    }
}
