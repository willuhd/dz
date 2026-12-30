//
//  FrameChange.swift
//  dz
//
//  Decides whether a captured luma plane differs from the last one encoded.
//

import Foundation
import CoreVideo

/// Compares only the visible luma pixels of a captured frame.
///
/// The plane's bytesPerRow is padded for alignment, and that padding is not
/// screen content: comparing the full stride let allocator reuse churn the
/// padding and mark every captured frame changed, which encoded a still screen
/// at capture rate while the wire carried almost nothing. Comparing only each
/// row's visible width still catches a caret or one glyph, and touches less
/// memory than the old padded full-plane memcmp.
struct LumaChangeDetector {
    private var previous: [UInt8] = []
    private var previousSize = 0

    mutating func reset() {
        previous.removeAll()
        previousSize = 0
    }

    /// Whether the visible luma pixels in a CVPixelBuffer differ from the last
    /// frame. A buffer whose layout cannot be read is treated as changed, so a
    /// frame is never silently skipped.
    mutating func differs(buffer: CVPixelBuffer) -> Bool {
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return true }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return true }
        return differs(base: base.assumingMemoryBound(to: UInt8.self),
                       width: CVPixelBufferGetWidthOfPlane(buffer, 0),
                       height: CVPixelBufferGetHeightOfPlane(buffer, 0),
                       stride: CVPixelBufferGetBytesPerRowOfPlane(buffer, 0))
    }

    /// The layout-level comparison, split out so padding and visible-width
    /// behavior can be verified without a capture stream.
    mutating func differs(base: UnsafePointer<UInt8>, width: Int, height: Int, stride: Int) -> Bool {
        guard width > 0, height > 0, stride >= width else { return true }
        let visibleBytes = width * height
        if visibleBytes == previousSize, !previous.isEmpty,
           previous.withUnsafeBytes({ stored in
               guard let prior = stored.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
               for row in 0..<height {
                   let currentRow = base.advanced(by: row * stride)
                   let priorRow = prior.advanced(by: row * width)
                   if memcmp(currentRow, priorRow, width) != 0 { return false }
               }
               return true
           }) {
            return false
        }
        if previous.count != visibleBytes { previous = [UInt8](repeating: 0, count: visibleBytes) }
        previous.withUnsafeMutableBytes { stored in
            guard let destination = stored.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for row in 0..<height {
                memcpy(destination.advanced(by: row * width), base.advanced(by: row * stride), width)
            }
        }
        previousSize = visibleBytes
        return true
    }
}
