import Cocoa
let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.GeminiMacOS").first!
app.activate(options: [])
usleep(300_000)
let src = CGEventSource(stateID: .hidSystemState)
(CGEvent(keyboardEventSource: src, virtualKey: 53, keyDown: true))?.postToPid(app.processIdentifier)
(CGEvent(keyboardEventSource: src, virtualKey: 53, keyDown: false))?.postToPid(app.processIdentifier)
usleep(500_000)
print("frontmost:", NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")
