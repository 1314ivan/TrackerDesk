import AppKit

final class Panel: NSPanel {
    override var canBecomeKey: Bool { true }
    var pinned = false
    var sizing = ""
    var desktop: NSWindow.Level {
        .init(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
    }
    override func becomeKey() {
        super.becomeKey()
        level = pinned ? .floating : .normal
    }
    override func resignKey() {
        super.resignKey()
        level = pinned ? .floating : desktop
    }

    static func behavior(allSpaces: Bool) -> NSWindow.CollectionBehavior {
        [allSpaces ? .canJoinAllSpaces : .moveToActiveSpace, .stationary, .ignoresCycle, .fullScreenAuxiliary]
    }

    func reveal(on destination: NSScreen?) {
        let source = screen?.visibleFrame
        if isVisible && !isOnActiveSpace { orderOut(nil) }
        if let destination {
            let next = Self.placement(of: frame, from: source, to: destination.visibleFrame)
            if next != frame { setFrame(next, display: true) }
        }
        level = pinned ? .floating : .normal
        orderFrontRegardless()
    }

    static func placement(of frame: NSRect, from source: NSRect?, to target: NSRect) -> NSRect {
        if target.contains(frame) { return frame }
        let width = min(frame.width, target.width)
        let height = min(frame.height, target.height)
        // Preserve the relative position within the space available for dragging the panel.
        func fraction(_ offset: CGFloat, _ travel: CGFloat) -> CGFloat {
            guard travel > 0 else { return 0.5 }
            return min(1, max(0, offset / travel))
        }
        let origin = source ?? target
        let x = fraction(frame.minX - origin.minX, origin.width - frame.width)
        let y = fraction(frame.minY - origin.minY, origin.height - frame.height)
        return NSRect(x: target.minX + (x * (target.width - width)).rounded(),
                      y: target.minY + (y * (target.height - height)).rounded(),
                      width: width, height: height)
    }
}
