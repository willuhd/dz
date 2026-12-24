//
//  Files.swift
//  dz
//
//  Remote file access for the other Mac's agents.
//
//  Everything is relative to one shared folder and nothing may escape it. The
//  containment check alone is not enough: a lexical path comparison is blind to
//  symlinks, so a link inside the folder pointing at "/" would pass the check
//  and then read or delete anything the user can. Every path is therefore
//  resolved through the filesystem before it is compared, the resolved path is
//  what gets opened, and the last component is opened with O_NOFOLLOW so a link
//  cannot be swapped in between the check and the use.
//
//  Reads also refuse anything that is not a regular file. A FIFO passes a size
//  check as zero bytes and then blocks forever, which used to wedge the queue
//  every other tool call shares.
//

import Foundation
import Darwin

enum Files {
    struct Entry {
        var path: String
        var directory: Bool
        var bytes: Int
        var modified: Date
    }

    enum Failure: Error, CustomStringConvertible {
        case noRoot
        case escaped(String)
        case missing(String)
        case tooLarge(Int)
        case notRegular(String)
        case io(String)

        var description: String {
            switch self {
            case .noRoot: return "no folder is shared yet; set one in the Remote tab"
            case .escaped(let p): return "path escapes the shared folder: " + p
            case .missing(let p): return "no such file: " + p
            case .tooLarge(let n): return "file is larger than the transfer limit: " + String(n) + " bytes"
            case .notRegular(let p): return "not a regular file: " + p
            case .io(let m): return m
            }
        }
    }

    /// A file comes back base64 encoded inside one control message, so the
    /// read limit has to leave room for that expansion under the message cap.
    static var maxReadBytes: Int { ControlFraming.maxFrameBytes / 2 }

    /// The shared folder with every symlink in its own path resolved, so the
    /// containment check compares real locations rather than spellings.
    static var root: URL? {
        guard let folder = MCPServer.shareFolder, !folder.isEmpty else { return nil }
        let expanded = (folder as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded).resolvingSymlinksInPath().standardizedFileURL
    }

    private static func isInside(_ path: String, root: URL) -> Bool {
        if root.path == "/" { return path.hasPrefix("/") }
        return path == root.path || path.hasPrefix(root.path + "/")
    }

    /// Resolves a caller's path to a real location inside the shared folder.
    ///
    /// Existing components are resolved through the filesystem, so a symlink
    /// that leaves the folder is caught here rather than after the open.
    static func resolve(_ relative: String) throws -> URL {
        guard let root else { throw Failure.noRoot }
        let trimmed = relative.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return root }
        // Lexical containment first: `..` may not climb out even before the
        // filesystem is consulted.
        let lexical = root.appendingPathComponent(trimmed).standardizedFileURL
        guard isInside(lexical.path, root: root) else {
            throw Failure.escaped(relative)
        }
        // Resolve the deepest part of the path that exists. Foundation's
        // resolvingSymlinksInPath leaves a symlinked ancestor unresolved when
        // the final component does not exist yet, which let a write or mkdir
        // through such a link escape the shared folder. The existing prefix is
        // resolved completely, so a link pointing outside is caught before
        // anything is created under it.
        var existing = lexical
        var missing: [String] = []
        while existing.path != root.path && !FileManager.default.fileExists(atPath: existing.path) {
            missing.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        // A dangling symlink makes fileExists false but still exists as a
        // directory entry: refuse it rather than creating through it.
        var probe = existing
        for part in missing {
            probe.appendPathComponent(part)
            var info = Darwin.stat()
            if lstat(probe.path, &info) == 0 { throw Failure.escaped(relative) }
        }
        var real = existing.resolvingSymlinksInPath().standardizedFileURL
        guard isInside(real.path, root: root) else {
            throw Failure.escaped(relative)
        }
        for part in missing { real.appendPathComponent(part) }
        real = real.standardizedFileURL
        guard isInside(real.path, root: root) else {
            throw Failure.escaped(relative)
        }
        return real
    }

    /// Paths are reported relative to the root so a caller never has to know
    /// where the folder lives on the other machine.
    static func display(_ url: URL) -> String {
        guard let root else { return url.path }
        if root.path == "/" { return url.path }
        var path = url.path
        if path.hasPrefix(root.path) { path = String(path.dropFirst(root.path.count)) }
        return path.isEmpty ? "/" : path
    }

    private static func entry(for url: URL) -> Entry {
        var info = Darwin.stat()
        guard lstat(url.path, &info) == 0 else {
            return Entry(path: display(url), directory: false, bytes: 0, modified: Date())
        }
        let directory = (info.st_mode & S_IFMT) == S_IFDIR
        let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
            + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000)
        return Entry(path: display(url), directory: directory,
                     bytes: Int(info.st_size), modified: modified)
    }

    static func list(_ relative: String) throws -> [Entry] {
        let target = try resolve(relative)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { throw Failure.missing(relative) }
        let children = (try? FileManager.default.contentsOfDirectory(at: target, includingPropertiesForKeys: nil)) ?? []
        return children.sorted { $0.lastPathComponent < $1.lastPathComponent }.map { entry(for: $0) }
    }

    /// Opens a resolved path as a regular file, refusing symlinks and anything
    /// that is not a normal file.
    ///
    /// Opened non-blocking, because opening a FIFO for reading waits for a
    /// writer and would hang before there is any descriptor to inspect. The flag
    /// is cleared again once the file is known to be regular.
    private static func openRegular(_ url: URL, flags: Int32, mode: mode_t = 0) throws -> Int32 {
        let fd = open(url.path, flags | O_NOFOLLOW | O_NONBLOCK, mode)
        guard fd >= 0 else {
            if errno == ELOOP { throw Failure.escaped(url.lastPathComponent) }
            if errno == ENOENT { throw Failure.missing(url.lastPathComponent) }
            throw Failure.io("could not open " + url.path + ": " + String(cString: strerror(errno)))
        }
        var info = Darwin.stat()
        guard fstat(fd, &info) == 0 else {
            close(fd)
            throw Failure.io("could not stat " + url.path)
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
            throw Failure.notRegular(url.lastPathComponent)
        }
        let current = fcntl(fd, F_GETFL, 0)
        if current >= 0 { _ = fcntl(fd, F_SETFL, current & ~O_NONBLOCK) }
        return fd
    }

    static func read(_ relative: String) throws -> Data {
        let target = try resolve(relative)
        let fd = try openRegular(target, flags: O_RDONLY)
        defer { close(fd) }

        var info = Darwin.stat()
        guard fstat(fd, &info) == 0 else { throw Failure.io("could not stat " + target.path) }
        let size = Int(info.st_size)
        guard size <= maxReadBytes else { throw Failure.tooLarge(size) }

        var data = Data()
        data.reserveCapacity(size)
        var chunk = [UInt8](repeating: 0, count: 256 * 1024)
        while true {
            let n = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n > 0 {
                data.append(contentsOf: chunk[0..<n])
                // The file may have grown since it was measured.
                if data.count > maxReadBytes { throw Failure.tooLarge(data.count) }
                continue
            }
            if n == 0 { break }
            if errno == EINTR { continue }
            throw Failure.io("read failed: " + String(cString: strerror(errno)))
        }
        return data
    }

    /// Mutating operations may not resolve to the shared folder itself: writing
    /// would put a temp file beside the root, and removing would delete the
    /// folder every lease shares.
    private static func rejectRoot(_ target: URL, _ relative: String) throws {
        guard let root = root, target.path != root.path else { throw Failure.escaped(relative) }
    }

    static func write(_ relative: String, data: Data) throws {
        let target = try resolve(relative)
        try rejectRoot(target, relative)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        // Written beside the target and renamed, so a reader never sees half a
        // file and a failure cannot truncate one that was already there.
        let temporary = target.deletingLastPathComponent()
            .appendingPathComponent("." + target.lastPathComponent + ".dz-tmp-" + String(getpid()))
        unlink(temporary.path)
        let fd = try openRegular(temporary, flags: O_WRONLY | O_CREAT | O_EXCL, mode: 0o644)
        var written = 0
        let bytes = [UInt8](data)
        while written < bytes.count {
            let n = bytes.withUnsafeBytes { buffer in
                Darwin.write(fd, buffer.baseAddress!.advanced(by: written), bytes.count - written)
            }
            if n > 0 { written += n; continue }
            if n < 0 && errno == EINTR { continue }
            close(fd)
            unlink(temporary.path)
            throw Failure.io("write failed: " + String(cString: strerror(errno)))
        }
        close(fd)
        guard rename(temporary.path, target.path) == 0 else {
            unlink(temporary.path)
            throw Failure.io("could not replace " + target.path)
        }
    }

    static func makeDirectory(_ relative: String) throws {
        let target = try resolve(relative)
        try rejectRoot(target, relative)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    }

    static func remove(_ relative: String) throws {
        guard let root else { throw Failure.noRoot }
        let trimmed = relative.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { throw Failure.escaped(relative) }
        let parts = URL(fileURLWithPath: trimmed)
        let name = parts.lastPathComponent
        guard !name.isEmpty, name != ".", name != ".." else { throw Failure.escaped(relative) }
        let parentPath = parts.deletingLastPathComponent().path
        let parent = try resolve(parentPath == "." ? "" : parentPath)
        let target = parent.appendingPathComponent(name).standardizedFileURL
        guard target.path != root.path, isInside(target.path, root: root) else {
            throw Failure.escaped(relative)
        }
        var info = Darwin.stat()
        guard lstat(target.path, &info) == 0 else { throw Failure.missing(relative) }
        do {
            if (info.st_mode & S_IFMT) == S_IFLNK {
                if unlink(target.path) != 0 {
                    throw Failure.io("could not remove " + target.path + ": " + String(cString: strerror(errno)))
                }
            } else {
                try FileManager.default.removeItem(at: target)
            }
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure.io(String(describing: error))
        }
    }

    static func stat(_ relative: String) throws -> Entry {
        let target = try resolve(relative)
        guard FileManager.default.fileExists(atPath: target.path) else { throw Failure.missing(relative) }
        return entry(for: target)
    }
}
