import Foundation
import Testing
@testable import WireProtocol

@Suite struct ClipboardTests {
    @Test func shortTextIsOnePart() throws {
        let parts = try #require(ClipboardParts.split("hello", id: 7))
        #expect(parts.count == 1 && parts[0].parts == 1 && parts[0].text == "hello")
        #expect(try parts[0].envelopeFits())
    }

    @Test func longTextSplitsOnCharactersAndReassembles() throws {
        // Multi-byte characters straddle the part boundary without being cut.
        let text = String(repeating: "héllo wörld 🎉 ", count: 20_000)
        let parts = try #require(ClipboardParts.split(text, id: 9))
        #expect(parts.count > 1)
        for part in parts { #expect(try part.envelopeFits()) }
        var assembler = ClipboardAssembler()
        var result: String?
        for part in parts { result = assembler.add(part) ?? result }
        #expect(result == text)
    }

    @Test func overTheCapOrEmptyIsRefused() {
        #expect(ClipboardParts.split(String(repeating: "a", count: Wire.maxClipboardBytes + 1), id: 1) == nil)
        #expect(ClipboardParts.split("", id: 1) == nil)
    }

    @Test func aNewIdDropsAnUnfinishedText() throws {
        let long = try #require(ClipboardParts.split(String(repeating: "x", count: 100_000), id: 1))
        let short = try #require(ClipboardParts.split("new", id: 2))
        var assembler = ClipboardAssembler()
        let first = assembler.add(long[0])
        let replaced = assembler.add(short[0])
        let stale = assembler.add(long[1])
        #expect(first == nil && replaced == "new" && stale == nil)
    }

    @Test func receivedTextDoesNotEchoBack() {
        var echo = ClipboardEcho()
        echo.received("from the Mac")
        let back = echo.shouldSend("from the Mac")
        let typed = echo.shouldSend("typed here")
        let again = echo.shouldSend("typed here")
        #expect(!back && typed && !again)
    }
}

extension Farside_V1_ClipboardText {
    func envelopeFits() throws -> Bool {
        try Envelope(seq: 1, sentAtMicroseconds: 1, body: .clipboardText(self)).encoded().count <= Wire.maxEnvelopeBytes
    }
}
