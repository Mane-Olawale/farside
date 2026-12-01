import CryptoKit
import Foundation

/// The clipboard rules both sides share (plan section 10, clipboard): text only, at most 1 MB,
/// split into parts under the envelope limit, and never echoed back to the side it came from.
public enum ClipboardParts {
    /// Text per part, in UTF-8 bytes. Leaves room for the envelope's own fields.
    public static let partBytes = 48 * 1024

    /// The messages for `text`, or nil when it is empty or over the 1 MB cap.
    public static func split(_ text: String, id: UInt64) -> [Farside_V1_ClipboardText]? {
        guard !text.isEmpty, text.utf8.count <= Wire.maxClipboardBytes else { return nil }
        var pieces: [String] = []
        var current = ""
        var bytes = 0
        for character in text {
            let size = character.utf8.count
            if bytes + size > partBytes, !current.isEmpty {
                pieces.append(current)
                current = ""
                bytes = 0
            }
            current.append(character)
            bytes += size
        }
        pieces.append(current)
        return pieces.enumerated().map { index, piece in
            .with {
                $0.id = id
                $0.text = piece
                $0.part = UInt32(index)
                $0.parts = UInt32(pieces.count)
            }
        }
    }
}

/// Puts parts back together. Parts arrive in order on the reliable control channel; a part for a
/// new id drops an unfinished one.
public struct ClipboardAssembler: Sendable {
    private var id: UInt64?
    private var pieces: [String] = []
    private var bytes = 0

    public init() {}

    /// The whole text once the last part is in, else nil.
    public mutating func add(_ message: Farside_V1_ClipboardText) -> String? {
        let parts = max(Int(message.parts), 1)
        if message.id != id || Int(message.part) != pieces.count {
            id = message.id
            pieces = []
            bytes = 0
            guard message.part == 0 else { return nil }
        }
        bytes += message.text.utf8.count
        guard bytes <= Wire.maxClipboardBytes else {
            id = nil
            pieces = []
            bytes = 0
            return nil
        }
        pieces.append(message.text)
        guard pieces.count == parts else { return nil }
        defer {
            id = nil
            pieces = []
            bytes = 0
        }
        return pieces.joined()
    }
}

/// Remembers what this side last received or sent, so a synced value never goes back.
public struct ClipboardEcho: Sendable {
    private var last: SHA256.Digest?

    public init() {}

    /// Text arrived from the other side and was written here.
    public mutating func received(_ text: String) { last = Self.hash(text) }

    /// Whether `text`, read from this side's pasteboard, is new to the other side. Marks it sent.
    public mutating func shouldSend(_ text: String) -> Bool {
        let hash = Self.hash(text)
        guard hash != last else { return false }
        last = hash
        return true
    }

    static func hash(_ text: String) -> SHA256.Digest { SHA256.hash(data: Data(text.utf8)) }
}
