import AppKit
import OSLog

/// Owns CleanMenuBar's status items and drives the collapse/expand behaviour.
///
/// ## Why this is not the classic technique
///
/// Every menu bar hider used to give one status item an enormous length. The bar
/// packs icons right-to-left, so an oversized item shoved everything to its left
/// past the screen edge. macOS 27 ended that: the bar no longer reflows around an
/// oversized item, and any item whose length reaches **half the display width** is
/// dropped outright. Measured on macOS 27.0 (1512pt display, cliff at 756pt):
///
///   * length 10000 — renders 5016pt wide, yields its slot, moves no neighbour.
///   * length 730 — not drawn anywhere, but icons to its left do disappear.
///   * length 500 — draws, and icons to its left move into the system's native
///     overflow, but the item sprawls across the bar and the push is far weaker.
///
/// So the item that pushes can never be the item you click. The pusher has to be
/// separate and expendable, and the arrow has to sit to its right:
///
///     [ always-hidden ] [ ahPusher ] [ hidden ] [ pusher ] [ arrow ] [ visible ]
///
/// Items are created right-to-left, so the arrow is created first.
@MainActor
final class StatusBarController {
    enum State: Equatable {
        case collapsed     // both sections hidden
        case expanded      // the normal hidden section is showing
        case allRevealed   // the always-hidden section is showing too
    }

    private let logger = Logger(subsystem: "com.monobit.CleanMenuBar", category: "StatusBar")
    private let preferences: Preferences

    private var toggleItem: NSStatusItem
    private var pusherItem: NSStatusItem
    private var alwaysHiddenPusherItem: NSStatusItem

    private var autoCollapseTimer: Timer?
    /// Not `lazy`: a lazy property initialises on first read, which here is
    /// inside preferencesChanged() — after the value it is meant to remember has
    /// already changed. It would always start out equal to the new value and the
    /// comparison could never fire.
    private var wasAlwaysHiddenEnabled: Bool
    private var hoverMonitor: Any?
    private var hoverDwellTimer: Timer?

    private(set) var state: State = .expanded {
        didSet { if oldValue != state { applyState() } }
    }

    /// macOS 27 drops an item once its length reaches half the display width.
    /// Size against the *narrowest* attached display — that is the one that
    /// decides whether the item survives — and stay clear of the cliff.
    private var shoveLength: CGFloat {
        if let forced = ProcessInfo.processInfo.environment["CMB_FORCE_LEN"],
           let value = Double(forced) {
            return CGFloat(value)
        }
        let narrowest = NSScreen.screens.map(\.frame.width).min() ?? 1512
        // Clamped low because `length` has sentinels: -1 is variableLength and -2
        // is squareLength, so a narrow enough display would turn the shove into
        // "size yourself normally" and silently stop hiding anything.
        return max(120, (narrowest / 2) - 20)
    }

    init(preferences: Preferences = .shared) {
        self.preferences = preferences
        self.wasAlwaysHiddenEnabled = preferences.alwaysHiddenSectionEnabled
        let bar = NSStatusBar.system
        toggleItem = bar.statusItem(withLength: NSStatusItem.variableLength)
        pusherItem = bar.statusItem(withLength: NSStatusItem.variableLength)
        alwaysHiddenPusherItem = bar.statusItem(withLength: NSStatusItem.variableLength)

        // The `_v27` suffix keeps these clear of any position table written by a
        // build that used the pre-27 technique.
        toggleItem.autosaveName = "CleanMenuBar.toggle_v27"
        pusherItem.autosaveName = "CleanMenuBar.pusher_v27"
        alwaysHiddenPusherItem.autosaveName = "CleanMenuBar.alwaysHiddenPusher_v27"

        configureButtons()
        restoreRemovedItems()
        // Swift does not call property observers for assignments made inside the
        // declaring type's initialiser, so `state = .collapsed` here does NOT run
        // applyState(). Leaving it to didSet left the app holding .collapsed over
        // a bar that was still expanded: the first click then "un-collapsed" an
        // already-expanded bar and appeared to do nothing, and auto-collapse never
        // fired because set(.collapsed) was a no-op. Apply it explicitly instead.
        if preferences.restoreLastState, preferences.lastStateCollapsed {
            state = .collapsed
        }
        applyState()
        installHoverMonitorIfEnabled()

        NotificationCenter.default.addObserver(
            self, selector: #selector(screenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        MainActor.assumeIsolated {
            hoverDwellTimer?.invalidate()
            autoCollapseTimer?.invalidate()
            if let hoverMonitor { NSEvent.removeMonitor(hoverMonitor) }
        }
    }

    /// ⌘-dragging a status item off the bar is persisted by macOS via its autosave
    /// name, which leaves the app running with no way to reach it. These items are
    /// the app's only UI, so bring them back at launch.
    private func restoreRemovedItems() {
        toggleItem.isVisible = true
        pusherItem.isVisible = true
    }

    // MARK: - Appearance

    /// A missing SF Symbol yields a nil image, which leaves a zero-width, invisible
    /// status item the user can neither find nor drag — so always fall back to a
    /// glyph we draw ourselves.
    private static func symbol(_ name: String, _ description: String) -> NSImage {
        NSImage(systemSymbolName: name, accessibilityDescription: description) ?? handleImage()
    }

    /// The drag handle for a pusher — a thin vertical bar, drawn rather than looked
    /// up (`line.3.vertical` does not exist on macOS 27).
    ///
    /// It has to stay visible during setup because an invisible status item cannot
    /// be ⌘-dragged into position. `Preferences.separatorsHidden` takes it away
    /// once the user is done arranging things.
    private static func handleImage(translucent: Bool = false) -> NSImage {
        let image = NSImage(size: NSSize(width: 5, height: 13), flipped: false) { rect in
            NSColor.black.setFill()
            let x = rect.midX - 1
            guard translucent else {
                // The normal separator: one continuous stroke.
                NSBezierPath(roundedRect: NSRect(x: x, y: rect.minY, width: 2, height: rect.height),
                             xRadius: 1, yRadius: 1).fill()
                return true
            }
            // The always-hidden separator: dotted, so it reads as a different
            // kind of marker rather than a dimmer copy of the normal one.
            // Opacity alone is too weak a signal — on a light menu bar it looks
            // like a rendering artefact.
            //
            // Four dots of 2pt with 1.67pt gaps fills 13pt exactly. Fewer, larger
            // dots would read as debris at this size; more would blur together.
            let dot: CGFloat = 2
            let count = 4
            let gap = (rect.height - dot * CGFloat(count)) / CGFloat(count - 1)
            for i in 0..<count {
                let y = rect.minY + (dot + gap) * CGFloat(i)
                NSBezierPath(ovalIn: NSRect(x: x, y: y, width: dot, height: dot)).fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    private func configureToggleButton() {
        if let b = toggleItem.button {
            b.target = self
            b.action = #selector(toggleClicked)
            b.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
    }

    private func configureButtons() {
        configureToggleButton()
        // A separator is the obvious thing to click when you want to configure
        // the app, so either button opens the menu — no hunting for right-click.
        // ⌘-dragging is unaffected: macOS handles that before the action fires,
        // so the item stays positionable.
        configureSeparatorButtons()
        updateAppearance()
    }

    private func configureSeparatorButtons() {
        for item in [pusherItem, alwaysHiddenPusherItem] {
            item.button?.target = self
            item.button?.action = #selector(separatorClicked)
            item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
    }

    private func updateAppearance() {
        // The arrow is the only way back from a collapsed bar, so re-assert it on
        // every pass, the way the pusher below already is. restoreRemovedItems()
        // only runs at launch, which left a ⌘-drag off the bar — the very gesture
        // this app asks people to perform — removing the arrow for the rest of the
        // session, with no Dock icon and no window to reach the app by.
        toggleItem.isVisible = true

        toggleItem.button?.image = Self.symbol(
            state == .collapsed ? "chevron.left" : "chevron.right",
            state == .collapsed
                ? String(localized: "Expand hidden menu bar items")
                : String(localized: "Collapse menu bar items"))

        // Never set `isVisible = false` on a pusher. That removes the item from
        // the menu bar altogether, and an item that is not in the bar cannot
        // push — so "Hide the separators" silently turned hiding off entirely.
        // Hiding a separator means clearing its glyph, not removing the item.
        //
        // The glyph also has to go while a pusher is inflated: a status item
        // button centres its image in the item's width, so leaving the handle in
        // place paints it in the middle of a 736pt-wide item, which lands over by
        // Spotlight and reads as a stray mark in the menu bar.
        let hideGlyphs = preferences.separatorsHidden

        pusherItem.isVisible = true
        pusherItem.button?.image =
            (isInflated(pusherItem) || hideGlyphs) ? nil : Self.handleImage()

        // The always-hidden pusher is the one that may legitimately leave the
        // bar: with its section switched off it has nothing to push.
        alwaysHiddenPusherItem.isVisible = preferences.alwaysHiddenSectionEnabled
        alwaysHiddenPusherItem.button?.image =
            (isInflated(alwaysHiddenPusherItem) || hideGlyphs)
                ? nil : Self.handleImage(translucent: true)
    }

    private func isInflated(_ item: NSStatusItem) -> Bool {
        item.length > 100
    }

    /// Where the arrow sits relative to the pusher, in screen coordinates.
    ///
    /// The whole technique depends on this order:
    ///
    ///     [ always-hidden ] [ ahPusher ] [ hidden ] [ pusher ] [ arrow ]
    ///
    /// Inflating the pusher shoves everything to its **left** out of the bar. If
    /// the arrow is to its left, the shove takes the arrow with it — the app's
    /// only control disappears, and with no Dock icon and no window there is
    /// nothing left to click. Creation order does not guarantee the layout:
    /// macOS restores each item's place from its `autosaveName`, and a ⌘-drag —
    /// the gesture this app asks people to perform — reorders them for good.
    private var arrowIsRightOfPusher: Bool {
        guard let arrowX = toggleItem.button?.window?.frame.minX,
              let pusherX = pusherItem.button?.window?.frame.minX else { return true }
        return arrowX > pusherX
    }

    /// Counts rebuilds so each new pusher gets an `autosaveName` macOS holds no
    /// saved place for. Reusing the old name would restore the very position
    /// being escaped.
    private var pusherRebuildCount = 0

    /// Put the pushers back to the arrow's left by replacing them with fresh
    /// status items under unused autosave names.
    ///
    /// There is no public API to reorder status items, and the saved order is
    /// not in this app's defaults — macOS keeps it per item, keyed by autosave
    /// name, and hands it back whenever an item with that name appears. A name
    /// it has never seen gets the default placement instead.
    ///
    /// That default is the *leftmost* slot this app holds, not the rightmost —
    /// measured, after rebuilding the arrow instead and watching it move from
    /// x=1117 to x=964, further left than where it started. The bar fills
    /// right-to-left, so the item created last sits furthest left. Hence the
    /// pushers are the ones to rebuild: recreated in this order they land left
    /// of the arrow, and the always-hidden pusher lands left of the normal one,
    /// which is the layout the shove needs.
    private func restoreItemOrder() {
        guard !arrowIsRightOfPusher else { return }
        pusherRebuildCount += 1
        let bar = NSStatusBar.system
        let wasAlwaysHiddenVisible = alwaysHiddenPusherItem.isVisible

        bar.removeStatusItem(pusherItem)
        bar.removeStatusItem(alwaysHiddenPusherItem)
        pusherItem = bar.statusItem(withLength: NSStatusItem.variableLength)
        alwaysHiddenPusherItem = bar.statusItem(withLength: NSStatusItem.variableLength)
        pusherItem.autosaveName = "CleanMenuBar.pusher_v27.r\(pusherRebuildCount)"
        alwaysHiddenPusherItem.autosaveName =
            "CleanMenuBar.alwaysHiddenPusher_v27.r\(pusherRebuildCount)"
        pusherItem.isVisible = true
        alwaysHiddenPusherItem.isVisible = wasAlwaysHiddenVisible
        configureSeparatorButtons()
        logger.notice("arrow was left of the pusher; rebuilt the pushers (round \(self.pusherRebuildCount))")
    }

    // MARK: - State

    private func applyState() {
        // Both of these only matter when something is about to be inflated, and
        // both have to happen before the lengths are set.
        if state != .allRevealed { restoreItemOrder() }

        let length = shoveLength
        let alwaysHiddenEnabled = preferences.alwaysHiddenSectionEnabled
        // Last line of defence. Collapsing while the arrow sits left of the
        // pusher shoves the arrow off the bar along with everything else, and an
        // accessory app with no Dock icon and no window is then unreachable —
        // the only way out is Activity Monitor. Staying expanded is a visible
        // failure; this would be a silent, unrecoverable one.
        let safeToShove = arrowIsRightOfPusher
        if !safeToShove {
            logger.error("refusing to collapse: arrow is still left of the pusher")
        }

        switch state {
        case .collapsed:
            pusherItem.length = safeToShove ? length : NSStatusItem.variableLength
            alwaysHiddenPusherItem.length =
                (alwaysHiddenEnabled && safeToShove) ? length : NSStatusItem.variableLength
        case .expanded:
            pusherItem.length = NSStatusItem.variableLength
            alwaysHiddenPusherItem.length =
                (alwaysHiddenEnabled && safeToShove) ? length : NSStatusItem.variableLength
        case .allRevealed:
            pusherItem.length = NSStatusItem.variableLength
            alwaysHiddenPusherItem.length = NSStatusItem.variableLength
        }

        // Recorded on every change rather than at quit, so a crash or a force
        // quit does not lose it.
        if state != .allRevealed { preferences.lastStateCollapsed = (state == .collapsed) }
        applyFullStatusBarPolicy()
        updateAppearance()
        scheduleAutoCollapseIfNeeded()
        logger.debug("state=\(String(describing: self.state)) pusher=\(self.pusherItem.length) ah=\(self.alwaysHiddenPusherItem.length)")
    }

    /// "Use the full menu bar when expanding": becoming the active regular app
    /// would replace the frontmost app's menus with CleanMenuBar's near-empty
    /// one, freeing the width those menus occupy.
    ///
    /// It does not work on macOS 27. The activation policy changes, but the
    /// system refuses the activation itself — measured with a real click, not
    /// just a scripted one: `activationPolicy=0 isActive=false frontmost=Safari`.
    /// Apple restricted background apps from taking focus, and without being
    /// frontmost there is nothing to shrink. Kept switched off and listed under
    /// Planned rather than removed, so the intent survives if a supported way
    /// appears.
    private func applyFullStatusBarPolicy() {
        guard preferences.useFullStatusBarOnExpand else { return }
        if state == .collapsed {
            NSApp.setActivationPolicy(.accessory)
            NSApp.deactivate()
        } else {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func set(_ newState: State) { state = newState }

    func toggle() {
        state = (state == .collapsed) ? .expanded : .collapsed
    }

    func toggleAlwaysHiddenSection() {
        state = (state == .allRevealed) ? .expanded : .allRevealed
    }

    @objc private func toggleClicked() {
        guard let event = NSApp.currentEvent else { toggle(); return }
        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            popUpMenu(on: toggleItem)
        } else {
            toggle()
        }
    }

    @objc private func separatorClicked() {
        popUpMenu(on: pusherItem)
    }

    @objc private func screenParametersChanged() {
        // Display layout changed, so the drop threshold moved with it.
        applyState()
    }

    // MARK: - Hover to expand

    private func installHoverMonitorIfEnabled() {
        if let hoverMonitor {
            NSEvent.removeMonitor(hoverMonitor)
            self.hoverMonitor = nil
        }
        hoverDwellTimer?.invalidate()
        hoverDwellTimer = nil
        guard preferences.hoverToExpand else { return }

        // Mouse-moved global monitors need no Accessibility permission — only
        // keyboard ones do — so this stays sandbox-safe.
        hoverMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
            MainActor.assumeIsolated { self?.hoverMoved() }
        }
    }

    private func hoverMoved() {
        guard state == .collapsed, isMouseInMenuBar else {
            hoverDwellTimer?.invalidate()
            hoverDwellTimer = nil
            return
        }
        guard hoverDwellTimer == nil else { return }
        // A short dwell, so a pointer merely passing through does not expand.
        hoverDwellTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.hoverDwellTimer = nil
                if self.state == .collapsed, self.isMouseInMenuBar { self.set(.expanded) }
            }
        }
    }

    /// True while the pointer sits in any screen's menu bar band — the strip
    /// between `visibleFrame.maxY` and `frame.maxY`. On fullscreen spaces the bar
    /// is hidden and the band collapses to nothing, so this is false there, which
    /// is what we want: no visible bar, no hover.
    private var isMouseInMenuBar: Bool {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.contains { screen in
            mouse.x >= screen.frame.minX && mouse.x <= screen.frame.maxX
                && mouse.y >= screen.visibleFrame.maxY && mouse.y <= screen.frame.maxY
        }
    }

    // MARK: - Auto collapse

    private func scheduleAutoCollapseIfNeeded() {
        autoCollapseTimer?.invalidate()
        autoCollapseTimer = nil
        guard preferences.autoCollapse, state != .collapsed else { return }
        autoCollapseTimer = Timer.scheduledTimer(withTimeInterval: preferences.autoCollapseDelay,
                                                 repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.autoCollapseFired() }
        }
    }

    private func autoCollapseFired() {
        // Don't yank the bar shut mid-interaction, and don't deactivate the app
        // out from under someone editing settings.
        guard !isMouseInMenuBar, !SettingsWindowController.shared.isVisible else {
            scheduleAutoCollapseIfNeeded()
            return
        }
        set(.collapsed)
    }

    // MARK: - Menu

    /// Mirrors Hidden Bar's status item menu (MIT, see NOTICE).
    private func contextMenu() -> NSMenu {
        let menu = NSMenu()

        let preferencesItem = NSMenuItem(title: String(localized: "Preferences..."),
                                         action: #selector(openPreferences), keyEquivalent: ",")
        preferencesItem.target = self
        menu.addItem(preferencesItem)

        let autoCollapseItem = NSMenuItem(
            title: preferences.autoCollapse
                ? String(localized: "Disable Auto Collapse")
                : String(localized: "Enable Auto Collapse"),
            action: #selector(toggleAutoCollapse), keyEquivalent: "t")
        autoCollapseItem.target = self
        menu.addItem(autoCollapseItem)

        if preferences.alwaysHiddenSectionEnabled {
            let alwaysHiddenItem = NSMenuItem(
                title: state == .allRevealed
                    ? String(localized: "Hide Always-Hidden Items")
                    : String(localized: "Show Always-Hidden Items"),
                action: #selector(toggleAlwaysHidden), keyEquivalent: "h")
            alwaysHiddenItem.target = self
            menu.addItem(alwaysHiddenItem)
        }

        menu.addItem(.separator())

        let aboutItem = NSMenuItem(title: String(localized: "About CleanMenuBar"),
                                   action: #selector(openAbout), keyEquivalent: "")
        aboutItem.target = self
        menu.addItem(aboutItem)

        menu.addItem(NSMenuItem(title: String(localized: "Quit"),
                                action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        return menu
    }

    /// Attaching the menu makes the next click open it; detach right afterwards so
    /// a plain left click keeps toggling instead of reopening the menu.
    private func popUpMenu(on item: NSStatusItem) {
        item.menu = contextMenu()
        item.button?.performClick(nil)
        item.menu = nil
    }

    @objc private func openPreferences() { SettingsWindowController.shared.show() }

    @objc private func openAbout() {
        // Our own About tab rather than the standard panel, so the credits live
        // in one place instead of being split between the two.
        SettingsWindowController.shared.show(tab: .about)
    }

    @objc private func toggleAutoCollapse() {
        preferences.autoCollapse.toggle()
        scheduleAutoCollapseIfNeeded()
    }

    @objc private func toggleAlwaysHidden() { toggleAlwaysHiddenSection() }

    /// What is actually in effect right now, for end-to-end verification of the
    /// settings — real item lengths and visibility, not stored preference values.
    func diagnostics() -> String {
        func describe(_ name: String, _ item: NSStatusItem) -> String {
            // Window geometry, not just the item's own idea of itself: an item can
            // report visible with an image and still be painted over by a sibling.
            let window = item.button?.window
            let frame = window?.frame ?? .zero
            return String(format: "%@(len=%.0f visible=%@ hasImage=%@ x=%.0f w=%.0f lvl=%ld mouse=%@)",
                          name, item.length, item.isVisible ? "Y" : "N",
                          item.button?.image == nil ? "N" : "Y", frame.minX, frame.width,
                          window?.level.rawValue ?? 0,
                          (window?.ignoresMouseEvents ?? false) ? "ignored" : "taken")
        }
        return [
            "state=\(state)",
            "arrowRightOfPusher=\(arrowIsRightOfPusher)",
            "shoveLength=\(Int(shoveLength))",
            describe("toggle", toggleItem),
            describe("pusher", pusherItem),
            describe("alwaysHiddenPusher", alwaysHiddenPusherItem),
            "hoverMonitor=\(hoverMonitor == nil ? "off" : "on")",
            "mouseInMenuBar=\(isMouseInMenuBar)",
            "mouseLoc=\(Int(NSEvent.mouseLocation.x)),\(Int(NSEvent.mouseLocation.y))",
            "menuBarBand=\(Int(NSScreen.main?.visibleFrame.maxY ?? 0))..\(Int(NSScreen.main?.frame.maxY ?? 0))",
            "autoCollapseTimer=\(autoCollapseTimer == nil ? "off" : "armed")",
        ].joined(separator: " ")
    }

    /// Re-read preferences that change what is on screen or which monitors run.
    func preferencesChanged() {
        installHoverMonitorIfEnabled()

        // Switching the always-hidden section on reveals it, because otherwise
        // nothing visible happens: its separator is inflated whenever the
        // section is doing its job, and an inflated item draws no glyph. The
        // user would be told to drag icons past a separator they cannot see.
        let enabled = preferences.alwaysHiddenSectionEnabled
        if enabled, !wasAlwaysHiddenEnabled {
            state = .allRevealed
        } else if !enabled, state == .allRevealed {
            state = .expanded
        }
        wasAlwaysHiddenEnabled = enabled

        applyState()
    }
}
