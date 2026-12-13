//
//  VerifiedAddressHTTPParsingTests.swift
//  CoreTests
//
//  Created by Jari Lammi on 13.12.2026.
//
//  The verified-address retry parses HTTP/1.1 itself. These tests accept only
//  the chunk sizes and Content-Length values that parser keeps, and they feed
//  a bad chunk header through that reader without opening a connection.
//  A negative size used to trap. A negative Content-Length used to finish
//  with an empty body. Both are `URLError.cannotParseResponse`.
//
//  - SeeAlso: ``VerifiedAddressHTTPSProtocol/parseChunkSize(_:)``,
//    ``VerifiedAddressHTTPSProtocol/parseContentLength(_:)``,
//    ``<doc:Security-Invariants>``
//

import Foundation
import Testing
@testable import Core

@Suite("Verified-address HTTP body lengths")
struct VerifiedAddressHTTPParsingTests {

    @Test("Chunk size accepts hex within the cap, including zero and an extension")
    func acceptedChunkSizes() {
        let cap = VerifiedAddressHTTPSProtocol.maxChunkSize
        #expect(VerifiedAddressHTTPSProtocol.parseChunkSize("0") == 0)
        #expect(VerifiedAddressHTTPSProtocol.parseChunkSize("1a") == 0x1a)
        #expect(VerifiedAddressHTTPSProtocol.parseChunkSize("1A; ext=1") == 0x1a)
        #expect(VerifiedAddressHTTPSProtocol.parseChunkSize(" 10 ") == 0x10)
        #expect(VerifiedAddressHTTPSProtocol.parseChunkSize(String(cap, radix: 16)) == cap)
    }

    @Test("Chunk size rejects a sign, a prefix, and anything past eight digits or the cap")
    func rejectedChunkSizes() {
        let cap = VerifiedAddressHTTPSProtocol.maxChunkSize
        #expect(VerifiedAddressHTTPSProtocol.parseChunkSize("") == nil)
        #expect(VerifiedAddressHTTPSProtocol.parseChunkSize("-5") == nil)
        #expect(VerifiedAddressHTTPSProtocol.parseChunkSize("+5") == nil)
        #expect(VerifiedAddressHTTPSProtocol.parseChunkSize("0x10") == nil)
        #expect(VerifiedAddressHTTPSProtocol.parseChunkSize("g") == nil)
        #expect(VerifiedAddressHTTPSProtocol.parseChunkSize("000000001") == nil)
        #expect(VerifiedAddressHTTPSProtocol.parseChunkSize("7fffffffffffffff") == nil)
        #expect(VerifiedAddressHTTPSProtocol.parseChunkSize(String(cap + 1, radix: 16)) == nil)
    }

    @Test("Content-Length accepts decimal digits, including zero")
    func acceptedContentLengths() {
        #expect(VerifiedAddressHTTPSProtocol.parseContentLength("0") == 0)
        #expect(VerifiedAddressHTTPSProtocol.parseContentLength("1234") == 1234)
    }

    @Test("Content-Length rejects a sign, a fraction, and a value above Int.max")
    func rejectedContentLengths() {
        #expect(VerifiedAddressHTTPSProtocol.parseContentLength("-1") == nil)
        #expect(VerifiedAddressHTTPSProtocol.parseContentLength("+5") == nil)
        #expect(VerifiedAddressHTTPSProtocol.parseContentLength("1.0") == nil)
        #expect(VerifiedAddressHTTPSProtocol.parseContentLength("") == nil)
        #expect(VerifiedAddressHTTPSProtocol.parseContentLength("abc") == nil)
        let above = String(Int.max) + "0"
        #expect(VerifiedAddressHTTPSProtocol.parseContentLength(above) == nil)
    }

    @Test("A negative or oversized chunk header fails the body and does not finish")
    func badChunkHeaderFailsClosed() {
        let negative = feed("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n-5\r\n")
        #expect(negative.failedCode == .cannotParseResponse)
        #expect(negative.finished == false)

        let oversized = String(VerifiedAddressHTTPSProtocol.maxChunkSize + 1, radix: 16)
        let huge = feed("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n\(oversized)\r\n")
        #expect(huge.failedCode == .cannotParseResponse)
        #expect(huge.finished == false)
    }

    @Test("A negative Content-Length fails instead of finishing empty")
    func negativeContentLengthDoesNotFinish() {
        let recorder = feed("HTTP/1.1 200 OK\r\nContent-Length: -1\r\n\r\n")
        #expect(recorder.failedCode == .cannotParseResponse)
        #expect(recorder.finished == false)
        #expect(recorder.loaded.isEmpty)
    }

    @Test("Zero Content-Length and a final zero chunk still finish")
    func emptyBodiesStillFinish() {
        let empty = feed("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
        #expect(empty.finished == true)
        #expect(empty.failedCode == nil)

        let lastChunk = feed("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n")
        #expect(lastChunk.finished == true)
        #expect(lastChunk.failedCode == nil)

        let oneByte = feed("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1\r\nZ\r\n0\r\n\r\n")
        #expect(oneByte.finished == true)
        #expect(oneByte.failedCode == nil)
        #expect(oneByte.loaded == Data("Z".utf8))
    }

    @Test("Repeated Content-Length values must agree")
    func repeatedContentLength() {
        let agreed = feed("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nContent-Length: 0\r\n\r\n")
        #expect(agreed.finished == true)
        #expect(agreed.failedCode == nil)

        let disagreed = feed("HTTP/1.1 200 OK\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\n")
        #expect(disagreed.failedCode == .cannotParseResponse)
        #expect(disagreed.finished == false)
    }

    @Test("The chunk buffer stops growing once it is past the cap plus one read")
    func chunkBufferStopsAtTheCeiling() {
        // Headers go in first. A later `consume` is body bytes, so the 64 KiB header
        // cap is not what stops the size line. One receive is 16 KiB, the same maximum
        // the reader asks `NWConnection` for. The size line has no CRLF, so the reader
        // is still waiting when the extra byte arrives.
        let recorder = makeReader()
        recorder.reader.test_consumeResponse(Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n".utf8))
        #expect(recorder.client.failedCode == nil)
        #expect(recorder.client.finished == false)
        recorder.reader.test_consumeResponse(Data(repeating: 0x41, count: VerifiedAddressHTTPSProtocol.maxChunkSize))
        #expect(recorder.client.failedCode == nil)
        #expect(recorder.client.finished == false)
        recorder.reader.test_consumeResponse(Data(repeating: 0x41, count: 2 + (16 * 1024) + 1))
        #expect(recorder.client.failedCode == .cannotParseResponse)
        #expect(recorder.client.finished == false)
    }
}

/// One offline reader and the client that records how the response ended.
private struct OfflineReader {
    let reader: VerifiedAddressHTTPSProtocol
    let client: VerifiedAddressResponseRecorder
}

/// Builds a reader that never calls `startLoading`, so no connection opens.
private func makeReader() -> OfflineReader {
    let client = VerifiedAddressResponseRecorder()
    // The URL is stored and not resolved.
    let url = URL(string: "https://stream.siikkari.net/live")!
    let reader = VerifiedAddressHTTPSProtocol(request: URLRequest(url: url), cachedResponse: nil, client: client)
    return OfflineReader(reader: reader, client: client)
}

/// Feeds one complete response message through the offline reader.
private func feed(_ message: String) -> VerifiedAddressResponseRecorder {
    let offline = makeReader()
    offline.reader.test_consumeResponse(Data(message.utf8))
    return offline.client
}

/// Client for the offline body-length tests.
///
/// SAFETY: `test_consumeResponse` waits on the reader queue and calls these methods
/// before it returns. The test reads the stored fields only after that return.
/// A lock would not change the result, and `URLProtocolClient` requires a class.
private final class VerifiedAddressResponseRecorder: NSObject, URLProtocolClient, @unchecked Sendable {
    private(set) var finished = false
    private(set) var failedCode: URLError.Code?
    private(set) var loaded = Data()

    func urlProtocol(_ proto: URLProtocol, wasRedirectedTo request: URLRequest, redirectResponse: URLResponse) {}

    func urlProtocol(_ proto: URLProtocol, cachedResponseIsValid cachedResponse: CachedURLResponse) {}

    func urlProtocol(_ proto: URLProtocol, didReceive response: URLResponse, cacheStoragePolicy policy: URLCache.StoragePolicy) {}

    func urlProtocol(_ proto: URLProtocol, didLoad data: Data) {
        loaded.append(data)
    }

    func urlProtocolDidFinishLoading(_ proto: URLProtocol) {
        finished = true
    }

    func urlProtocol(_ proto: URLProtocol, didFailWithError error: Error) {
        failedCode = (error as? URLError)?.code
    }

    func urlProtocol(_ proto: URLProtocol, didReceive challenge: URLAuthenticationChallenge) {}

    func urlProtocol(_ proto: URLProtocol, didCancel challenge: URLAuthenticationChallenge) {}
}
