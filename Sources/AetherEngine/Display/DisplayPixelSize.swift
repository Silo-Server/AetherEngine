import CoreGraphics
#if os(tvOS) || os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Main display's native pixel size used as the upscale target bound (#846).
enum DisplayPixelSize {
    @MainActor static func current() -> CGSize? {
        #if os(tvOS) || os(iOS)
        // `nativeBounds` is portrait-up on iOS regardless of orientation; video fills landscape.
        let n = UIScreen.main.nativeBounds.size
        let size = CGSize(width: max(n.width, n.height), height: min(n.width, n.height))
        return size.width > 0 && size.height > 0 ? size : nil
        #elseif os(macOS)
        guard let s = NSScreen.main else { return nil }
        let size = CGSize(width: s.frame.width * s.backingScaleFactor, height: s.frame.height * s.backingScaleFactor)
        return size.width > 0 && size.height > 0 ? size : nil
        #else
        return nil
        #endif
    }
}
