import AppKit

/// Shows the app in the Dock and in the app switcher while one of its windows is open, and only
/// then (owner decision 2026-11-30, ADR-0010). Sherpa is a menu bar app, but a person with its
/// chat or its status window open looks for it where every other window is found. The
/// confirmation panel does not count: it floats over everything, for half a minute at most.
@MainActor
final class WindowPresence {
    static let shared = WindowPresence()
    private var open: Set<ObjectIdentifier> = []
    private var observers: [ObjectIdentifier: any NSObjectProtocol] = [:]

    var hasOpenWindows: Bool { !open.isEmpty }

    /// Called before the window comes forward.
    func shown(_ window: NSWindow) {
        let id = ObjectIdentifier(window)
        if observers[id] == nil {
            observers[id] = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.closed(id) }
            }
        }
        if open.insert(id).inserted, open.count == 1 {
            NSApp.setActivationPolicy(.regular)
        }
    }

    private func closed(_ id: ObjectIdentifier) {
        guard open.remove(id) != nil, open.isEmpty else { return }
        NSApp.setActivationPolicy(.accessory)
    }
}
