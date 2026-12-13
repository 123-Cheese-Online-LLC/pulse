import AppKit
import SwiftUI

@MainActor
final class PulsePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { orderOut(nil) }
    /// While hidden, the built SwiftUI view is detached (so it does no work) but kept for an instant reopen.
    private(set) var parked: NSView?
    var onHide: (() -> Void)?
    override func orderOut(_ sender: Any?) { super.orderOut(sender); park(); onHide?() }
    func park() { if let view = contentView { parked = view; contentView = nil } }
    func unpark() { if let view = parked { contentView = view; parked = nil } }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var panel: PulsePanel!
    private let model = MonitorModel()
    private var captureStarted = false
    private let isCapturing = CommandLine.arguments.contains("--capture")
    private var outsideClick: Any?
    private var localClick: Any?
    private let hoverTracker = HoverTracker()
    // Pin/unpin bounce for menu bar dials: ids animating in or out, with their start time.
    private var shownDials: [String] = []
    private var dialMotion: [String: (start: Date, appearing: Bool)] = [:]
    private var dialTimer: Timer?
    private var drewDials = false
    private var statusWidth: CGFloat = 0
    private var hasDrawnStatus = false
    private var lastDrawnLayoutKey = ""
    private var lastAccessibilityLabel = ""
    // Notch fit: when macOS hides Pulse for lack of menu bar room, drop the graphs and the second readout.
    // 0 full · 1 no graphs, both readouts · 2 dials + first readout only
    private var compactLevel = 0
    private var frontmostBundleID: String?
    private var lastFrontApp: String?
    private var compactSince = Date.distantPast
    private var hoverPanel: NSPanel!
    private var hoverWork: DispatchWorkItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // One-time settings migration from earlier bundle IDs. Each change was a way out of macOS 26's menu bar
        // blocked list (see the duplicate-copy check below); newest first, so the latest settings win.
        if !UserDefaults.standard.bool(forKey: "migratedPrefsToPulsebar") {
            for old in ["co.123cheese.pulse", "local.koz46.pulse"] {
                guard let legacy = UserDefaults(suiteName: old)?.dictionaryRepresentation() else { continue }
                for key in ["claudeOnboardingDone", "cursorConnected", "menuReadout", "notifiedUpdate", "panelPinned", "pinnedProviders", "showUnits", "autoUpdate"] {
                    if UserDefaults.standard.object(forKey: key) == nil, let value = legacy[key] {
                        UserDefaults.standard.set(value, forKey: key)
                    }
                }
            }
            UserDefaults.standard.set(true, forKey: "migratedPrefsToPulsebar")
        }
        UserDefaults.standard.register(defaults: ["panelPinned": true])
        NSApplication.shared.setActivationPolicy(.accessory)
        // macOS 26 puts an app on its menu bar blocked list when two copies with the same bundle ID both add
        // a menu bar item, and that block outlives both. So: a second copy quits, and screenshot runs use a
        // private status bar that never reaches the real menu bar.
        if !isCapturing, let me = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: me).contains(where: { $0 != .current }) {
            NSApplication.shared.terminate(nil)
            return
        }
        statusItem = (isCapturing ? NSStatusBar() : NSStatusBar.system).statusItem(withLength: 160)
        if let button = statusItem.button {
            button.imagePosition = .imageOnly
            button.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            button.target = self
            button.action = #selector(togglePopover)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: hoverTracker))
        }
        hoverPanel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        hoverPanel.level = .popUpMenu
        hoverPanel.isOpaque = false
        hoverPanel.backgroundColor = .clear
        hoverPanel.hasShadow = true
        hoverPanel.ignoresMouseEvents = true
        hoverPanel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        hoverTracker.onChange = { [weak self] inside in self?.hover(inside) }
        panel = PulsePanel(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.level = .popUpMenu
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.onHide = { [weak self] in self?.model.setPanelVisible(false) }
        outsideClick = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.cancelHover()
            if !UserDefaults.standard.bool(forKey: "panelPinned") { self?.panel.orderOut(nil) }
        }
        // Cancel any pending hover card the moment a click starts (before mouseUp opens the main panel).
        localClick = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            self?.cancelHover()
            return event
        }
        NotificationCenter.default.addObserver(self, selector: #selector(displayChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        frontmostBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(frontAppChanged(_:)), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        model.onUpdate = { [weak self] in
            self?.updateStatus()
            self?.captureIfReady()
        }
        if CommandLine.arguments.contains("--show") || isCapturing {
            model.forceProcessSampling = true
        }
        updateStatus()
        model.start()
        // Pre-build the panel so the first click opens instantly too.
        if let screen = placedScreen() ?? NSScreen.main ?? NSScreen.screens.first {
            let anchor = statusAnchor(on: screen)
            buildPanelContent(panelFrame(anchor: anchor, visibleFrame: screen.visibleFrame).size)
            panel.park()
        }
        if CommandLine.arguments.contains("--show") || isCapturing {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.togglePopover() }
        }
    }

    private func captureIfReady() {
        guard !captureStarted, model.cpuHistory.values.count >= 3 else { return }
        if let index = CommandLine.arguments.firstIndex(of: "--capture"), CommandLine.arguments.count > index + 1 {
            captureStarted = true
            let path = CommandLine.arguments[index + 1]
            // --detail captures the busiest quittable app's detail view instead of the list.
            // --detail [name]: capture that app's detail card (default: the busiest quittable app).
            if let flag = CommandLine.arguments.firstIndex(of: "--detail") {
                let name = CommandLine.arguments.dropFirst(flag + 1).first.flatMap { $0.hasPrefix("-") ? nil : $0 }
                let apps = model.snapshot?.apps.sorted { $0.cpu > $1.cpu } ?? []
                model.selectedAppID = (name.flatMap { n in apps.first { $0.name == n } } ?? apps.first { model.canQuit($0) })?.id
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                guard let view = self.panel.contentView,
                      let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(2) }
                view.cacheDisplay(in: view.bounds, to: bitmap)
                guard let data = bitmap.representation(using: .png, properties: [:]) else { exit(2) }
                do {
                    try data.write(to: URL(fileURLWithPath: path))
                    if let data = self.statusItem.button?.image?.tiffRepresentation,
                       let rep = NSBitmapImageRep(data: data),
                       let png = rep.representation(using: .png, properties: [:]) {
                        try png.write(to: URL(fileURLWithPath: path + ".menubar.png"))
                    }
                    let providers = self.model.accountUsage
                    let renderer = ImageRenderer(content: UsageHoverCard(providers: providers, machine: self.model.menuTitle))
                    renderer.scale = 2
                    if let hover = renderer.nsImage?.tiffRepresentation, let rep = NSBitmapImageRep(data: hover),
                       let png = rep.representation(using: .png, properties: [:]) {
                        try png.write(to: URL(fileURLWithPath: path + ".hover.png"))
                    }
                    // The + Add popover, drawn on its own (popovers aren't part of the panel's view).
                    let add = NSHostingView(rootView: AddKeysView(model: self.model).background(Color(nsColor: .windowBackgroundColor)))
                    add.frame.size = add.fittingSize
                    if let rep = add.bitmapImageRepForCachingDisplay(in: add.bounds) {
                        add.cacheDisplay(in: add.bounds, to: rep)
                        try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path + ".add.png"))
                    }
                    let frame = self.panel.frame
                    let screen = self.panel.screen?.visibleFrame ?? .zero
                    let report = "window=\(frame)\nvisibleScreen=\(screen)\nfullyVisible=\(screen.contains(frame))\n"
                    try report.write(toFile: path + ".txt", atomically: true, encoding: .utf8)
                } catch { exit(2) }
                NSApplication.shared.terminate(nil)
            }
        }
    }

    /// The screen whose menu bar currently holds Pulse's status item, or nil when macOS hides/blocks it
    /// (on macOS 26 a blocked status item's backing window sits at y = 0 instead of the top menu bar).
    private func placedScreen() -> NSScreen? {
        guard statusItem.isVisible, let w = statusItem.button?.window, w.frame.width > 1 else { return nil }
        return NSScreen.screens.first { $0.frame.intersects(w.frame) && w.frame.minY >= $0.frame.maxY - 80 }
    }

    private func isStatusItemPlaced() -> Bool { placedScreen() != nil }

    private func statusAnchor(on screen: NSScreen) -> NSRect {
        if placedScreen() != nil, let button = statusItem.button, let window = button.window {
            return window.convertToScreen(button.convert(button.bounds, to: nil))
        }
        return NSRect(x: screen.visibleFrame.maxX - 60, y: screen.visibleFrame.maxY, width: 40, height: 22)
    }

    /// frameOnly: an animation frame. Redraw the image and nothing else (no hover card, no accessibility text).
    func updateStatus(frameOnly: Bool = false) {
        if !frameOnly { fitMenuBar() }
        // If macOS is hiding Pulse (blocked in Menu Bar settings or no room even after shrinking),
        // skip redundant 3s redraws unless layout width inputs (compactLevel / readout / pins) changed.
        let layoutKey = "\(compactLevel)|\(model.menuReadout)|\(model.pinned.prefix(3).joined(separator: ","))"
        if hasDrawnStatus && !isCapturing && dialMotion.isEmpty && layoutKey == lastDrawnLayoutKey && !isStatusItemPlaced() {
            if hoverPanel?.isVisible == true { hoverPanel.orderOut(nil) }
            return
        }
        let providers = model.accountUsage
        // Pinned tools (max 3) become dials; everything after them shifts to fit.
        let pinned = Array(model.pinned.prefix(3))
        trackPinChanges(pinned)
        let slots = shownDials.map { id in (id: id, scale: dialScale(id)) }
        let dials = slots.map { slot in
            (image: providerDial(slot.id, used: providers.first(where: { $0.id == slot.id })?.limiting?.usedPercent), scale: slot.scale)
        }
        // A dial's slot grows and shrinks with it, so neighbours slide rather than jump.
        let dialsWidth = dials.reduce(CGFloat(0)) { $0 + 28 * min(1, $1.scale) }
        let start = dialsWidth + (dialsWidth > 0.5 ? 2 : 0)
        let firstGraphValues = Array((model.menuMetric == .cpu ? model.cpuHistory.values : model.memoryHistory.values).suffix(20))
        let firstGraphIsCPU = model.menuMetric == .cpu
        let memoryGraphValues = Array(model.memoryHistory.values.suffix(20))
        let title = model.menuTitle
        let labels = title.components(separatedBy: "  ")
        // Decide the layout once, here; the image draws later, so it must use these values, not live state.
        let showGraphs = compactLevel == 0
        let both = model.menuReadout == "both" && compactLevel < 2
        let graphGap: CGFloat = showGraphs ? 37 : 0
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.labelColor]
        let first = (labels.first ?? title) as NSString, second = (labels.last ?? "MEM —") as NSString
        // Lay the memory readout right after the CPU text instead of at a fixed x, so there's no gap.
        let memoryX = start + graphGap + first.size(withAttributes: attributes).width + (showGraphs ? 8 : 12)
        let width = ceil(both ? memoryX + graphGap + second.size(withAttributes: attributes).width : start + graphGap + first.size(withAttributes: attributes).width) + 2
        // While dials move, keep the item at its widest so the menu bar never re-lays out mid-animation;
        // content is right-aligned in that space, so the CPU readout stays put and only the dial moves.
        let fullWidth = width + CGFloat(shownDials.count) * 28 - dialsWidth + (dialsWidth > 0.5 || shownDials.isEmpty ? 0 : 2)
        let itemWidth = dialMotion.isEmpty ? width : max(width, ceil(fullWidth), statusWidth)
        if itemWidth != statusWidth { statusItem.length = itemWidth + 8; statusWidth = itemWidth }
        let offset = itemWidth - width
        let image = NSImage(size: NSSize(width: itemWidth, height: 24), flipped: false) { _ in
            NSGraphicsContext.current?.cgContext.translateBy(x: offset, y: 0)
            var x: CGFloat = 0
            for dial in dials {
                let size = 24 * dial.scale
                if size > 0.5 { dial.image.draw(in: NSRect(x: x + 12 * min(1, dial.scale) - size / 2, y: 12 - size / 2, width: size, height: size)) }
                x += 28 * min(1, dial.scale)
            }
            if showGraphs { Self.drawMenuGraph(values: firstGraphValues, isCPU: firstGraphIsCPU, in: NSRect(x: start, y: 3, width: 32, height: 18)) }
            first.draw(at: NSPoint(x: start + graphGap, y: 5), withAttributes: attributes)
            if both {
                if showGraphs { Self.drawMenuGraph(values: memoryGraphValues, isCPU: false, in: NSRect(x: memoryX, y: 3, width: 32, height: 18)) }
                second.draw(at: NSPoint(x: memoryX + graphGap, y: 5), withAttributes: attributes)
            }
            return true
        }
        image.isTemplate = false
        statusItem.button?.title = ""
        statusItem.button?.image = image
        hasDrawnStatus = true
        lastDrawnLayoutKey = layoutKey
        if frameOnly { return }
        let summary = (["Pulse · " + title] + providers.map(\.summary)).joined(separator: "\n")
        // The hover card replaces the slow system tooltip; VoiceOver still gets the summary.
        if summary != lastAccessibilityLabel {
            lastAccessibilityLabel = summary
            statusItem.button?.setAccessibilityLabel(summary)
        }
        if hoverPanel?.isVisible == true { showHoverCard() }
    }

    @objc private func frontAppChanged(_ notification: Notification) {
        frontmostBundleID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
    }

    /// macOS hides menu bar items that don't fit beside the notch (busy app menus, a screen-share
    /// indicator…). If that happens, go compact; when the menu bar changes, try full size again.
    private func fitMenuBar() {
        warnIfHidden()
        guard let window = statusItem.button?.window else { return }
        let hidden = !window.occlusionState.contains(.visible)
            || (window.screen?.auxiliaryTopRightArea).map { window.frame.minX < $0.minX - 1 } == true
        let front = frontmostBundleID
        defer { lastFrontApp = front }
        if hidden && compactLevel < 2 {
            // Shrink one step at a time: drop the graphs first, then the second readout.
            compactLevel += 1
            compactSince = Date()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.updateStatus() }
        } else if !hidden && compactLevel > 0 && (front != lastFrontApp || Date().timeIntervalSince(compactSince) > 60) {
            compactSince = Date()
            compactLevel = 0
            // Check the full size actually fits; if not, back to compact without waiting for the next sample.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.updateStatus() }
        }
    }

    /// macOS can hide Pulse entirely (System Settings → Menu Bar → Allow in the Menu Bar, or no room even when compact).
    /// If it stays hidden for 3 minutes, say where to turn it back on.
    private var hiddenSince: Date?
    private func warnIfHidden() {
        // Only the hard signal: no on-screen place at all. Occlusion alone also happens with a full-screen app,
        // a sleeping display or a locked screen, which aren't problems.
        let hidden = !isStatusItemPlaced()
        guard hidden else { hiddenSince = nil; return }
        if hiddenSince == nil { hiddenSince = Date() }
        if let since = hiddenSince, Date().timeIntervalSince(since) > 180 {
            Notifier.post(id: "hidden", title: "Pulse is hidden from your menu bar",
                          body: "Turn it on in System Settings → Menu Bar → Allow in the Menu Bar.")
        }
    }

    /// Starts an in/out bounce for any dial whose pin changed, and keeps leaving dials drawn until they're gone.
    private func trackPinChanges(_ pinned: [String]) {
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let added = pinned.filter { !shownDials.contains($0) }
        let removed = shownDials.filter { !pinned.contains($0) && dialMotion[$0]?.appearing != false }
        if !drewDials { drewDials = true; shownDials = pinned; return } // first draw at launch: no bounce
        for id in added { dialMotion[id] = still ? nil : (Date(), true) }
        // Re-pinned while still leaving: turn around and bounce back in.
        for id in pinned where dialMotion[id]?.appearing == false { dialMotion[id] = (Date(), true) }
        for id in removed { if still { shownDials.removeAll { $0 == id } } else { dialMotion[id] = (Date(), false) } }
        // Keep pinned order, with leaving dials staying where they were.
        var order = shownDials.filter { pinned.contains($0) || dialMotion[$0]?.appearing == false }
        for id in pinned where !order.contains(id) { order.insert(id, at: min(pinned.firstIndex(of: id) ?? order.count, order.count)) }
        shownDials = order
        if !dialMotion.isEmpty && dialTimer == nil {
            // Redraw only while something is moving (~0.4 s), then stop.
            dialTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateStatus(frameOnly: true) }
            }
        }
    }

    /// Back-easing: in overshoots to ~1.1 then settles; out pops a touch then shrinks to nothing.
    private func dialScale(_ id: String) -> CGFloat {
        guard let motion = dialMotion[id] else { return 1 }
        let duration = motion.appearing ? 0.45 : 0.30
        let t = min(1, Date().timeIntervalSince(motion.start) / duration)
        let c1 = 1.7, c3 = c1 + 1
        let scale = motion.appearing ? 1 + c3 * pow(t - 1, 3) + c1 * pow(t - 1, 2) : 1 - (c3 * t * t * t - c1 * t * t)
        if t >= 1 {
            dialMotion[id] = nil
            if !motion.appearing { shownDials.removeAll { $0 == id } }
            if dialMotion.isEmpty {
                dialTimer?.invalidate(); dialTimer = nil
                DispatchQueue.main.async { [weak self] in self?.updateStatus() } // settle to the final width once
            }
            return motion.appearing ? 1 : 0
        }
        return max(0, CGFloat(scale))
    }

    private func cancelHover() {
        hoverWork?.cancel()
        hoverWork = nil
        hoverPanel?.orderOut(nil)
    }

    private func hover(_ inside: Bool) {
        hoverWork?.cancel()
        guard inside, !panel.isVisible else { hoverPanel.orderOut(nil); return }
        // Wait long enough that moving to click Pulse never flashes the hover card alongside the panel.
        let work = DispatchWorkItem { [weak self] in self?.showHoverCard() }
        hoverWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55, execute: work)
    }

    private func showHoverCard() {
        guard !panel.isVisible, NSEvent.pressedMouseButtons == 0,
              let button = statusItem.button, let window = button.window,
              let screen = window.screen ?? NSScreen.main else { hoverPanel.orderOut(nil); return }
        let providers = model.accountUsage
        let hosting = NSHostingView(rootView: UsageHoverCard(providers: providers, machine: model.menuTitle))
        let size = hosting.fittingSize
        let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
        let visible = screen.visibleFrame
        let x = min(max(anchor.minX, visible.minX + 8), visible.maxX - size.width - 8)
        hosting.frame = NSRect(origin: .zero, size: size)
        hoverPanel.contentView = hosting
        hoverPanel.setFrame(NSRect(x: x, y: anchor.minY - size.height - 6, width: size.width, height: size.height), display: true)
        hoverPanel.orderFront(nil)
    }

    private static func drawMenuGraph(values: [Double], isCPU: Bool, in rect: NSRect) {
        let scaleX = rect.width / 38
        let scaleY = rect.height / 18
        guard let last = values.last else {
            NSColor.secondaryLabelColor.setFill()
            NSBezierPath(roundedRect: NSRect(x: rect.minX + 2 * scaleX, y: rect.minY + 8 * scaleY,
                                             width: 34 * scaleX, height: 2 * scaleY), xRadius: 1, yRadius: 1).fill()
            return
        }
        let color: NSColor = isCPU ? (last >= 85 ? .systemOrange : .systemTeal) : .systemBlue
        let line = NSBezierPath()
        let denom = Double(max(1, values.count - 1))
        var firstPoint = NSPoint.zero
        var lastPoint = NSPoint.zero
        for (index, value) in values.enumerated() {
            let pt = NSPoint(x: rect.minX + (2 + 34 * Double(index) / denom) * scaleX,
                             y: rect.minY + (2 + 14 * min(100, max(0, value)) / 100) * scaleY)
            if index == 0 { firstPoint = pt; line.move(to: pt) } else { line.line(to: pt) }
            lastPoint = pt
        }
        let area = line.copy() as! NSBezierPath
        area.line(to: NSPoint(x: lastPoint.x, y: rect.minY + 1 * scaleY))
        area.line(to: NSPoint(x: firstPoint.x, y: rect.minY + 1 * scaleY))
        area.close()
        color.withAlphaComponent(0.18).setFill(); area.fill()
        color.setStroke(); line.lineWidth = 1.6 * min(scaleX, scaleY); line.lineJoinStyle = .round; line.stroke()
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: lastPoint.x - 1.5 * scaleX, y: lastPoint.y - 1.5 * scaleY,
                                    width: 3 * scaleX, height: 3 * scaleY)).fill()
    }

    @objc func togglePopover() {
        hoverWork?.cancel()
        hoverPanel.orderOut(nil)
        if panel.isVisible { panel.orderOut(nil); return }
        showPanel()
    }

    private func showPanel() {
        // If macOS is hiding the menu bar icon, open under the top-right corner instead, so opening
        // Pulse from Spotlight or Applications always shows the panel.
        guard let screen = placedScreen() ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let anchor = statusAnchor(on: screen)
        let frame = panelFrame(anchor: anchor, visibleFrame: screen.visibleFrame)
        model.setPanelVisible(true)
        // Built once and reused so clicks open instantly; rebuilt only if the display size changes.
        panel.unpark()
        if panel.contentView == nil || panel.frame.size != frame.size { buildPanelContent(frame.size) }
        panel.setFrame(frame, display: true)
        NSApplication.shared.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        model.panelOpens += 1
    }

    private func buildPanelContent(_ size: CGSize) {
        let hosting = NSHostingView(rootView: PopoverView(model: model, panelSize: size))
        hosting.sizingOptions = []
        panel.contentView = hosting
        panel.setContentSize(size)
    }

    @objc private func displayChanged() {
        if panel.isVisible { showPanel() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPanel()
        return true
    }
}

@main
struct PulseMain {
    @MainActor static func main() {
        if CommandLine.arguments.contains("--diagnose") {
            let sampler = Sampler()
            _ = sampler.sample()
            Thread.sleep(forTimeInterval: 3)
            let result = sampler.sample()
            let data: [String: Any] = [
                "cpu": result.cpu as Any? ?? NSNull(),
                "memoryUsed": result.memoryUsed as Any? ?? NSNull(),
                "memoryTotal": result.memoryTotal,
                "pressure": result.pressure,
                "swapUsed": result.swapUsed as Any? ?? NSNull(),
                "groups": result.apps.count,
                "processes": result.apps.reduce(0) { $0 + $1.pids.count },
                "skipped": result.skipped,
                "processError": result.processError,
                "topCPU": result.apps.sorted { $0.cpu > $1.cpu }.prefix(6).map { ["name": $0.name, "cpu": $0.cpu, "memory": $0.memory] as [String: Any] }
            ]
            if let json = try? JSONSerialization.data(withJSONObject: data, options: [.prettyPrinted, .sortedKeys]), let text = String(data: json, encoding: .utf8) { print(text) }
            exit(result.cpu != nil && result.memoryUsed != nil && !result.apps.isEmpty ? 0 : 1)
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
