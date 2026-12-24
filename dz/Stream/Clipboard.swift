//
//  Clipboard.swift
//  dz
//
//  Clipboard sync between the two ends.
//
//  macOS has no change notification for the pasteboard, so this polls the
//  change counter. That is the only mechanism that exists; the interval is a
//  tenth of a second and the cost is an integer read, so it is not a busy loop
//  in any meaningful sense. It also only runs while a session is live.
//
//  Identity is the content, not that counter. Universal Control shares the
//  pasteboard between nearby Macs and rewrites it whenever the other side
//  copies anything, so the same bytes come back with a new count; a
//  counter-based echo guard sends them straight out again and the two machines
//  copy the same thing at each other for ever. A digest of what was last sent
//  or applied recognises them instead, and writing nothing when the board
//  already holds the clip keeps this side from being a third writer.
//
//  What travels is text or an image. A file copy is a promise on the
//  pasteboard rather than data, so it cannot cross the wire, and replacing it
//  would throw away what the user just copied.
//
//  How it travels is packed, as itself, behind what the peer says it reads. The
//  payload used to cross as base64 inside a Codable message - an encoding that
//  was only there because the clipboard shared a stream with input - and an 8 MB
//  screenshot paid 2,796,204 bytes of alphabet for it. The JSON form is still
//  what a peer from before this reads, and is still what an unpacked send
//  writes; what is packed is the same clip, so the digest and the cap are
//  untouched.
//

import Cocoa

/// What travels: one pasteboard, at most one flavour at a time.
struct ClipboardPayload: Codable, Equatable {
    var text: String?
    var imagePNG: Data?
    var stamp: UInt64

    var isEmpty: Bool { (text?.isEmpty ?? true) && (imagePNG?.isEmpty ?? true) }

    /// Identifies the clip within this process, which is all it has to do: it is
    /// compared with what this side last sent or applied, never sent over.
    var digest: Int {
        var hasher = Hasher()
        if let text, !text.isEmpty {
            hasher.combine(0)
            hasher.combine(text)
        } else if let imagePNG, !imagePNG.isEmpty {
            hasher.combine(1)
            hasher.combine(imagePNG)
        }
        return hasher.finalize()
    }
}

// MARK: – packed wire format

/// The payload as the wire carries it: magic, flags, stamp, then whichever of
/// the two flavours it holds, each given its length.
///
/// The JSON form is a Codable message with the image base64 inside it. That is a
/// third of the alphabet on top of every byte of the image, and it is there for
/// a reason that stopped being true when the clipboard got a connection of its
/// own: it made the payload something a message stream could carry. An 8 MB
/// screenshot framed as JSON is 11,184,874 bytes, of which 2,796,204 is base64
/// and 58 is key names and quotes; packed it is 8,388,626, of which 14 is the
/// header that replaces them and 4 is the frame length both forms carry.
///
/// What is written is exactly what the struct holds - the same text, the same
/// PNG, the same stamp - so the digest that identifies a clip and the cap in
/// front of it are unchanged. Only the alphabet and the keys around it are.
extension ClipboardPayload {
    /// Marks a frame as one packed payload. JSON always starts with '{'.
    static let packedMagic: UInt8 = 0xB3
    /// Magic, flags and stamp, before the first length.
    static let packedHeader = 10
    /// The header and one length: what a payload costs before its own bytes.
    static let packedOverhead = packedHeader + 4

    private static let textFlag: UInt8 = 1 << 0
    private static let imageFlag: UInt8 = 1 << 1

    /// The payload, without a frame around it.
    ///
    /// Both flavours are length-prefixed rather than ordered by presence alone,
    /// so a body that is not one stops parsing where a field ends instead of
    /// reading an image out of the middle of the text. The lengths are 32-bit
    /// and the cap in front of this is 12 MB, so nothing truncates silently.
    var packed: Data {
        let textBytes: Data? = text.map { Data($0.utf8) }
        let imageBytes = imagePNG
        var flags: UInt8 = 0
        if textBytes != nil { flags |= Self.textFlag }
        if imageBytes != nil { flags |= Self.imageFlag }
        var out = Data(capacity: Self.packedOverhead
                       + (textBytes?.count ?? 0) + (imageBytes?.count ?? 0))
        out.append(Self.packedMagic)
        out.append(flags)
        Self.store(stamp, into: &out)
        for part in [textBytes, imageBytes].compactMap({ $0 }) {
            Self.store(UInt32(part.count), into: &out)
            out.append(part)
        }
        return out
    }

    /// Reads back what the packed form wrote, or nil for a body that is not one.
    ///
    /// A body that does not parse is skipped by the reader rather than ending
    /// the connection, which is the same treatment every message kind gets when
    /// a peer cannot read it. The shortest valid body is the header alone - a
    /// clip holding neither flavour, which the pasteboard read never produces
    /// but the format should still carry rather than lose - and a flag that
    /// promises bytes the body does not have ends the parse instead of reading
    /// past it.
    init?(packed body: Data) {
        let start = body.startIndex
        let end = body.endIndex
        guard body.count >= Self.packedHeader, body[start] == Self.packedMagic else { return nil }
        let flags = body[start + 1]
        guard flags & ~(Self.textFlag | Self.imageFlag) == 0 else { return nil }
        var stamp: UInt64 = 0
        for offset in 0..<8 { stamp = stamp << 8 | UInt64(body[start + 2 + offset]) }
        var cursor = start + Self.packedHeader
        // The next length and the bytes it names, or nil if the body stops short.
        func take() -> Data? {
            guard end - cursor >= 4 else { return nil }
            var length = 0
            for offset in 0..<4 { length = length << 8 | Int(body[cursor + offset]) }
            cursor += 4
            guard end - cursor >= length else { return nil }
            defer { cursor += length }
            return body.subdata(in: cursor..<(cursor + length))
        }
        var text: String?
        var image: Data?
        if flags & Self.textFlag != 0 {
            guard let bytes = take(), let string = String(data: bytes, encoding: .utf8) else { return nil }
            text = string
        }
        if flags & Self.imageFlag != 0 {
            guard let bytes = take() else { return nil }
            image = bytes
        }
        self.init(text: text, imagePNG: image, stamp: stamp)
    }

    private static func store(_ value: UInt64, into out: inout Data) {
        for shift in stride(from: 56, through: 0, by: -8) {
            out.append(UInt8(truncatingIfNeeded: value >> UInt64(shift)))
        }
    }

    private static func store(_ value: UInt32, into out: inout Data) {
        for shift in stride(from: 24, through: 0, by: -8) {
            out.append(UInt8(truncatingIfNeeded: value >> UInt32(shift)))
        }
    }
}

extension ClipboardPayload {
    /// The JSON-escaped width of a string, matching JSONEncoder: quotes,
    /// backslashes and slashes double, control characters become `\u00XX`, and
    /// everything else is emitted as UTF-8.
    private static func jsonEscapedCount(_ text: String) -> Int {
        var count = 0
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x22, 0x5C, 0x2F: count += 2
            case 0x08, 0x0C, 0x0A, 0x0D, 0x09: count += 2
            case 0x00..<0x20: count += 6
            case 0x00..<0x80: count += 1
            case 0x80..<0x800: count += 2
            case 0x800..<0x10000: count += 3
            default: count += 4
            }
        }
        return count
    }

    /// What this clip costs the JSON form, which is the size the cap is about.
    /// Escaping is counted at its encoded width so a clip of control characters
    /// cannot pass a raw-byte estimate and then encode past the frame cap.
    var jsonEstimate: Int {
        let textBytes = text.map(Self.jsonEscapedCount) ?? 0
        let imageBytes = imagePNG.map { 4 * (($0.count + 2) / 3) } ?? 0
        // Envelope keys, stamp, quotes and the four-byte frame length.
        return textBytes + imageBytes + 128
    }

    /// Whether the clip is offered to the peer at all.
    ///
    /// Half the frame cap, and deliberately still measured on the JSON form: the
    /// packed wire is a third smaller, so a cap read from it would take clips
    /// this one refuses, and this is a change to how the bytes travel rather
    /// than to which clips sync.
    var fitsTheChannel: Bool { jsonEstimate < ControlFraming.maxFrameBytes / 2 }
}

final class ClipboardSync {
    /// Called when the local pasteboard changed for a reason we did not cause.
    var onCopy: ((ClipboardPayload) -> Void)?

    /// True for remote peers. A client connected on the local network sets
    /// this false so dz does not race Apple's native Universal Clipboard.
    let automatic: Bool

    init(automatic: Bool = true) {
        self.automatic = automatic
    }

    private let pasteboard = NSPasteboard.general
    private var timer: DispatchSourceTimer?
    private let stateLock = NSLock()
    private var lastSeenChange = -1
    /// The clip last announced or applied, either way.
    private var knownDigest: Int?
    /// What this cannot carry. A board holding one of these belongs to the user
    /// in the middle of a copy, and writing over it is what loses a folder.
    private static let unwritable: Set<NSPasteboard.PasteboardType> = [
        .fileURL,
        NSPasteboard.PasteboardType("NSFilenamesPboardType"),
        NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-url"),
        NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-content-type"),
    ]
    private let queue = DispatchQueue(label: "dz.clipboard")

    /// NSPasteboard is not documented thread-safe; every read and write goes
    /// through the main thread, where the rest of the app touches it.
    private func onMain<T>(_ body: () -> T) -> T {
        if Thread.isMainThread { return body() }
        return DispatchQueue.main.sync(execute: body)
    }

    func start(interval: TimeInterval = 0.1) {
        guard automatic else { return }
        guard timer == nil else { return }
        let change = onMain { pasteboard.changeCount }
        stateLock.lock(); lastSeenChange = change; stateLock.unlock()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in self?.poll() }
        timer.resume()
        self.timer = timer
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    private func poll() {
        let change = onMain { pasteboard.changeCount }
        stateLock.lock()
        let seen = lastSeenChange
        if change != seen { lastSeenChange = change }
        stateLock.unlock()
        guard change != seen else { return }
        let item = onMain { read() }
        if let blocked = item.blocked {
            NSLog("dz: clipboard holds %@; it is not synced", blocked)
            return
        }
        guard let payload = item.payload else { return }
        // Our own write, or the same clip from the other machine's writer.
        guard !isEcho(payload) else { return }
        remember(payload)
        onCopy?(payload)
    }

    /// What the pasteboard holds now, or why it holds nothing that can travel.
    private func read() -> (payload: ClipboardPayload?, blocked: String?) {
        if pasteboard.types?.contains(where: { Self.unwritable.contains($0) }) == true {
            return (nil, "a file copy, which does not cross machines")
        }
        var payload = ClipboardPayload(stamp: DispatchTime.now().uptimeNanoseconds / 1000)
        if let text = pasteboard.string(forType: .string), !text.isEmpty {
            payload.text = text
        } else if let png = imagePNG() {
            payload.imagePNG = png
        } else {
            return (nil, nil)
        }
        // Sending more than the channel will carry is worse than not syncing:
        // the peer treats an oversized frame as a broken stream.
        guard payload.fitsTheChannel else {
            NSLog("dz: clipboard item is %d bytes, too large to sync", payload.jsonEstimate)
            return (nil, nil)
        }
        return (payload, nil)
    }

    /// A screenshot lands on the pasteboard as TIFF, so taking only PNG meant
    /// the common case never left this Mac.
    private func imagePNG() -> Data? {
        if let png = pasteboard.data(forType: .png), !png.isEmpty { return png }
        guard let tiff = pasteboard.data(forType: .tiff), !tiff.isEmpty,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else { return nil }
        return png.isEmpty ? nil : png
    }

    /// Writes a remote clip without sending it back out again.
    func apply(_ payload: ClipboardPayload) {
        guard automatic, !payload.isEmpty, payload.fitsTheChannel else { return }
        queue.async { [weak self] in
            guard let self else { return }
            let item = self.onMain { self.read() }
            if let blocked = item.blocked {
                NSLog("dz: clipboard holds %@; the remote clip was left alone", blocked)
                return
            }
            // Universal Control usually gets there first. Writing the same bytes
            // again would bump the counter for nothing and hand the peer
            // something to send straight back.
            if let current = item.payload, current.digest == payload.digest {
                self.remember(payload)
                let change = self.onMain { self.pasteboard.changeCount }
                self.stateLock.lock(); self.lastSeenChange = change; self.stateLock.unlock()
                return
            }
            let change = self.onMain {
                self.pasteboard.clearContents()
                if let text = payload.text {
                    self.pasteboard.setString(text, forType: .string)
                } else if let png = payload.imagePNG {
                    self.pasteboard.setData(png, forType: .png)
                }
                return self.pasteboard.changeCount
            }
            self.remember(payload)
            self.stateLock.lock(); self.lastSeenChange = change; self.stateLock.unlock()
        }
    }

    /// Whether this clip is the one this side last announced or applied.
    ///
    /// The echo guard, in the one place both directions read it: the poll skips
    /// what it says was already announced, and nothing about written out here is
    /// about which form the clip crossed in - the digest is over the bytes, and
    /// the packed wire carries the same bytes.
    func isEcho(_ payload: ClipboardPayload) -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return payload.digest == knownDigest
    }

    /// The clip this side last announced or applied, whichever it was.
    func remember(_ payload: ClipboardPayload) {
        stateLock.lock(); knownDigest = payload.digest; stateLock.unlock()
    }
}
