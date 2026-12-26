import XCTest
@testable import Crackstreams

final class HLSProxyTests: XCTestCase {
    private let base = URL(string: "https://cdn.example/live/master.m3u8")!
    private let referer = "https://embed.example/"

    func testRewritesVariantSegmentsKeysAndInitializationMap() throws {
        let proxy = HLSProxy(port: 4321)
        let playlist = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=1000000
        video/720p.m3u8
        #EXT-X-KEY:METHOD=AES-128,URI="keys/key.bin",IV=0x1
        #EXT-X-MAP:URI="init.mp4"
        #EXTINF:4.0,
        segment-1.txt
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",URI="audio/en.m3u8"
        """
        let rewritten = proxy.rewrite(playlist: playlist, base: base, referer: referer)
        let urls = rewritten.split(separator: "\n").compactMap { line -> URL? in
            guard line.hasPrefix("http") else { return nil }
            return URL(string: String(line))
        } + rewritten.split(separator: "\n").compactMap { line -> URL? in
            guard let start = line.range(of: "URI=\"http")?.lowerBound else { return nil }
            let tail = line[start...].dropFirst(5)
            guard let end = tail.firstIndex(of: "\"") else { return nil }
            return URL(string: String(tail[..<end]))
        }
        XCTAssertEqual(urls.count, 5)
        XCTAssertTrue(rewritten.contains("/m.m3u8?"))
        XCTAssertTrue(rewritten.contains("/s.ts?"))
        XCTAssertTrue(rewritten.contains("/k.key?"))
        XCTAssertTrue(rewritten.contains("/i.mp4?"))
        for url in urls {
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let params = Dictionary(uniqueKeysWithValues: (components?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            XCTAssertEqual(components?.host, "127.0.0.1")
            XCTAssertEqual(components?.port, 4321)
            XCTAssertGreaterThan(params["t"]?.count ?? 0, 32)
            XCTAssertEqual(params["r"], referer)
            XCTAssertNotNil(params["u"])
        }
    }

    func testUnavailableLiveSegmentsBecomeGapsWithoutRenumbering() async throws {
        let proxy = HLSProxy(port: 4321)
        let origin = try XCTUnwrap(PackedSegment.referers.first)
        let missingURL = try XCTUnwrap(URL(string: "https://fallback.example/sh/cdn/hls/seg/b"))
        let playlist = """
        #EXTM3U
        #EXT-X-MEDIA-SEQUENCE:12
        #EXTINF:4,
        https://media.example/a.image
        #EXTINF:4,
        \(missingURL)
        #EXTINF:4,
        https://fallback.example/sh/cdn/hls/seg/c
        """
        let missing = await proxy.missingSegments(in: playlist, referer: origin) { url, referer in
            XCTAssertEqual(referer, origin)
            XCTAssertEqual(url.host, "fallback.example")
            return url == missingURL ? 403 : 200
        }
        XCTAssertEqual(missing, [missingURL])
        let output = proxy.rewrite(playlist: playlist, base: base, referer: origin, missing: missing)
        let lines = output.components(separatedBy: "\n")
        XCTAssertEqual(lines.filter { !$0.hasPrefix("http") }, [
            "#EXTM3U", "#EXT-X-MEDIA-SEQUENCE:12", "#EXTINF:4,", "#EXTINF:4,", "#EXT-X-GAP", "#EXTINF:4,"
        ])
        XCTAssertEqual(lines.filter { $0.hasPrefix("http://127.0.0.1:4321/") }.count, 3)
        let gapIndex = try XCTUnwrap(lines.firstIndex(of: "#EXT-X-GAP"))
        let segment = try XCTUnwrap(lines.dropFirst(gapIndex + 1).first)
        XCTAssertEqual(URLComponents(string: segment)?.queryItems?.first { $0.name == "u" }?.value,
                       missingURL.absoluteString)
        let cached = await proxy.missingSegments(in: playlist, referer: origin) { _, _ in
            XCTFail("Repeated live windows should reuse segment status")
            return nil
        }
        XCTAssertEqual(cached, missing)
    }

    func testGapDetectionIgnoresUnrelatedPlaylistsAndTransientErrors() async throws {
        let proxy = HLSProxy(port: 4321)
        let origin = try XCTUnwrap(PackedSegment.referers.first)
        let playlist = "#EXTM3U\n#EXTINF:4,\na.image\n#EXTINF:4,\nhttps://fallback.example/sh/cdn/hls/seg/b\n"
        for (text, source) in [(playlist, referer), (playlist + "#EXT-X-ENDLIST", origin),
                               (playlist + "#EXT-X-GAP", origin)] {
            let missing = await proxy.missingSegments(in: text, referer: source) { _, _ in
                XCTFail("Unexpected segment probe")
                return 403
            }
            XCTAssertTrue(missing.isEmpty)
        }
        let transient = await proxy.missingSegments(in: playlist, referer: origin) { _, _ in 503 }
        XCTAssertTrue(transient.isEmpty)
        let retry = await proxy.missingSegments(in: playlist, referer: origin) { _, _ in 410 }
        XCTAssertEqual(retry.count, 1)
    }

    func testLeavesInvalidAndNonMediaLinesUnchanged() {
        let proxy = HLSProxy(port: 4321)
        let playlist = "#EXTM3U\n#EXTINF:4,\njavascript:alert(1)\n"
        XCTAssertEqual(proxy.rewrite(playlist: playlist, base: base, referer: referer), playlist)
    }

    func testRangeParsing() {
        let data = Data(0..<10)
        XCTAssertEqual(HLSProxy.slice(data, range: "bytes=2-4")?.data, Data([2, 3, 4]))
        XCTAssertEqual(HLSProxy.slice(data, range: "bytes=7-")?.data, Data([7, 8, 9]))
        XCTAssertEqual(HLSProxy.slice(data, range: "bytes=-3")?.data, Data([7, 8, 9]))
        XCTAssertNil(HLSProxy.slice(data, range: "bytes=10-11"))
        XCTAssertNil(HLSProxy.slice(data, range: "bytes=-0"))
        XCTAssertNil(HLSProxy.slice(data, range: "bytes=0-2,5-7"))
        XCTAssertNil(HLSProxy.slice(data, range: "lines=0-2"))
    }

    func testUnpacksTransportStreamFromPNGWithoutChangingOrdinarySegments() throws {
        // A synthetic PNG carrying two transport packets. No live stream data.
        let fixture = "iVBORw0KGgoAAAANSUhEUgAAAAgAAAACCAIAAADq9gq6AAAAM0lEQVR4nGMI8fQO8fQOiGBgYJCR7+ZgYGBgYGD4X5zOILHrwNzCF0wM8TV85ysYGeAAACjqCttgwtNrAAAAAElFTkSuQmCC"
        let packed = try XCTUnwrap(Data(base64Encoded: fixture))
        let transport = Data([0x47] + Array(repeating: 0, count: 187) + [0x47] + Array(repeating: 1, count: 187))
        XCTAssertEqual(PackedSegment.unpack(packed), transport)
        XCTAssertEqual(PackedSegment.unpack(transport), transport)
        let truncated = Data(packed.prefix(38))
        XCTAssertEqual(PackedSegment.unpack(truncated), truncated)
    }

    func testUnpacksKWP1TransportStreamFromPNGPixels() throws {
        let fixture = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAIAAACQkWg2AAAAOElEQVR42mP0Dg94tnLDhQr3/527mYkAjOoamsykABYDAwM6aOj38ztErAZGI2OTQeYHhlEwKAAA7/8Q+qDU5foAAAAASUVORK5CYII="
        let packed = try XCTUnwrap(Data(base64Encoded: fixture))
        let transport = Data((0..<2).flatMap { packet in
            [UInt8(0x47)] + (0..<187).map { UInt8(truncatingIfNeeded: (packet * 7 + $0) % 251) }
        })
        XCTAssertEqual(PackedSegment.unpack(packed), transport)
        XCTAssertTrue(PackedSegment.referers.contains("https://kingdome.cx/"))
    }

    func testWebPAlphaRequiresACompleteChunkAndHonorsPadding() {
        var image = Data("RIFF".utf8) + Data([24, 0, 0, 0]) + Data("WEBP".utf8)
        image += Data("JUNK".utf8) + Data([1, 0, 0, 0, 42, 0])
        image += Data("ALPH".utf8) + Data([2, 0, 0, 0, 0, 1])
        XCTAssertTrue(PackedSegment.hasWebPAlpha(image))
        XCTAssertFalse(PackedSegment.hasWebPAlpha(image.dropLast()))
        image[26] = 255
        XCTAssertFalse(PackedSegment.hasWebPAlpha(image))
        XCTAssertFalse(PackedSegment.hasWebPAlpha(Data("ALPH".utf8)))
    }

    func testRejectsMissingOrUnrecognizedWebPDecoder() {
        XCTAssertThrowsError(try WebPDecoder.makeDecoder(script: ""))
        XCTAssertThrowsError(try WebPDecoder.makeDecoder(script: #"const DECODER_BINARY = ["AGFz","bQEAAAA="].join("");"#))
    }
}
