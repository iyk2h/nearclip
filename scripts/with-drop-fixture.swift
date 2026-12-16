// Keep the isolated 100x100 WebKit fixture clear of the menu bar and Dock.
// Never click, acquire control of another app, or move a user's active drag.
import AppKit
import Darwin

@main
struct DropFixtureRunner {
    static func main() throws {
        guard CommandLine.arguments.count == 2,
              let original = CGEvent(source: nil)?.location,
              let primary = NSScreen.screens.first,
              NSEvent.pressedMouseButtons == 0 else { exit(1) }
        let visible = primary.visibleFrame
        let safe = CGRect(x: visible.minX, y: primary.frame.maxY - visible.maxY,
                          width: visible.width, height: visible.height).insetBy(dx: 64, dy: 64)
        guard !safe.isEmpty else { exit(1) }
        let testPoint = CGPoint(x: safe.midX, y: safe.midY)
        let park = !safe.contains(original)
        if park {
            guard CGWarpMouseCursorPosition(testPoint) == .success else { exit(1) }
        }
        let status: Int32
        do {
            defer {
                // Respect any user movement while tests ran.
                if park, NSEvent.pressedMouseButtons == 0, let end = CGEvent(source: nil)?.location,
                   hypot(end.x - testPoint.x, end.y - testPoint.y) < 3 {
                    CGWarpMouseCursorPosition(original)
                }
            }
            let test = Process()
            test.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            test.arguments = ["python3", "scripts/check-file-drops.py", CommandLine.arguments[1]]
            try test.run()
            test.waitUntilExit()
            status = test.terminationStatus
        }
        exit(status)
    }
}
