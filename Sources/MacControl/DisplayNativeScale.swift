import CoreGraphics
import Foundation
import ScreenCaptureKit

/// The pixel scale of a display whose mode this process cannot read.
///
/// macOS refreshes a process's display modes only in an app that runs the AppKit event loop, and this helper has
/// none. For a display connected after the helper started, `CGDisplayCopyDisplayMode` keeps answering nil (and
/// `NSScreen` leaves it out), although its bounds are current. ScreenCaptureKit asks the system each time.
struct DisplayNativeScaleCache {
    /// Geometry is checked many times for one action, and each question takes tens of milliseconds.
    static let lifetime: TimeInterval = 5
    private struct Entry {
        let bounds: CGRect
        let scale: CGFloat
        let readAt: TimeInterval
    }
    private var entries: [CGDirectDisplayID: Entry] = [:]

    /// A failed or unusable answer is not kept, so the next check asks again.
    mutating func scale(for id: CGDirectDisplayID, bounds: CGRect, now: TimeInterval,
                        read: () -> (size: CGSize, scale: CGFloat)?) -> CGFloat? {
        if let entry = entries[id], entry.bounds == bounds, now >= entry.readAt,
           now - entry.readAt < Self.lifetime { return entry.scale }
        entries[id] = nil
        guard let answer = read(), answer.scale.isFinite, answer.scale >= 1,
              abs(answer.size.width - bounds.width) <= 1, abs(answer.size.height - bounds.height) <= 1 else { return nil }
        entries[id] = Entry(bounds: bounds, scale: answer.scale, readAt: now)
        return answer.scale
    }
}

enum DisplayNativeScale {
    private static let lock = NSLock()
    private static var cache = DisplayNativeScaleCache()

    private final class Answer: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: (size: CGSize, scale: CGFloat)?
        var value: (size: CGSize, scale: CGFloat)? {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    static func scale(for id: CGDirectDisplayID, bounds: CGRect) -> CGFloat? {
        // Without Screen Recording permission the question would show a system prompt.
        guard CGPreflightScreenCaptureAccess() else { return nil }
        return lock.withLock {
            cache.scale(for: id, bounds: bounds, now: ProcessInfo.processInfo.systemUptime) { read(id) }
        }
    }

    private static func read(_ id: CGDirectDisplayID) -> (size: CGSize, scale: CGFloat)? {
        let done = DispatchSemaphore(value: 0)
        let answer = Answer()
        let task = Task.detached {
            defer { done.signal() }
            guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
                  let display = content.displays.first(where: { $0.displayID == id }) else { return }
            answer.value = (CGSize(width: display.width, height: display.height), scale(of: display))
        }
        guard done.wait(timeout: .now() + 2) == .success else {
            task.cancel()
            return nil
        }
        return answer.value
    }

    static func scale(of display: SCDisplay) -> CGFloat {
        CGFloat(SCContentFilter(display: display, excludingWindows: []).pointPixelScale)
    }

    /// Native pixels of a display ScreenCaptureKit listed, for when its mode cannot be read.
    static func pixelSize(of display: SCDisplay) -> (width: Int, height: Int) {
        let scale = scale(of: display)
        guard scale.isFinite, scale >= 1, scale <= 16 else { return (0, 0) }
        return (Int((CGFloat(display.width) * scale).rounded()), Int((CGFloat(display.height) * scale).rounded()))
    }
}
