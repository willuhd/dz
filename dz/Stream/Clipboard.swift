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

final class ClipboardSync {
    /// Called when the local pasteboard changed for a reason we did not cause.
    var onCopy: ((ClipboardPayload) -> Void)?

    private let pasteboard = NSPasteboard.general
    private var timer: DispatchSourceTimer?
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

    func start(interval: TimeInterval = 0.1) {
        guard timer == nil else { return }
        lastSeenChange = pasteboard.changeCount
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
        let change = pasteboard.changeCount
        guard change != lastSeenChange else { return }
        lastSeenChange = change
        let item = read()
        if let blocked = item.blocked {
            NSLog("dz: clipboard holds %@; it is not synced", blocked)
            return
        }
        guard let payload = item.payload else { return }
        // Our own write, or the same clip from the other machine's writer.
        guard payload.digest != knownDigest else { return }
        knownDigest = payload.digest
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
        let estimated = (payload.text?.utf8.count ?? 0) + (payload.imagePNG?.count ?? 0) * 4 / 3
        guard estimated < ControlFraming.maxFrameBytes / 2 else {
            NSLog("dz: clipboard item is %d bytes, too large to sync", estimated)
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
        queue.async { [weak self] in
            guard let self else { return }
            let item = self.read()
            if let blocked = item.blocked {
                NSLog("dz: clipboard holds %@; the remote clip was left alone", blocked)
                return
            }
            // Universal Control usually gets there first. Writing the same bytes
            // again would bump the counter for nothing and hand the peer
            // something to send straight back.
            if let current = item.payload, current.digest == payload.digest {
                self.knownDigest = payload.digest
                self.lastSeenChange = self.pasteboard.changeCount
                return
            }
            self.pasteboard.clearContents()
            if let text = payload.text {
                self.pasteboard.setString(text, forType: .string)
            } else if let png = payload.imagePNG {
                self.pasteboard.setData(png, forType: .png)
            }
            self.knownDigest = payload.digest
            self.lastSeenChange = self.pasteboard.changeCount
        }
    }
}
