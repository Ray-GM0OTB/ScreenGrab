// ScreenGrab — a menu bar screen grabber for macOS 14+
//
// How it stays out of the way:
//   1. A global hotkey fires (Carbon hotkeys don't activate this app or steal focus).
//   2. Every display is captured IMMEDIATELY at full native (Retina) pixel resolution,
//      before any window of ours appears — so open menus, drop-downs, tooltips and hover
//      states are frozen into the shot exactly as they were.
//   3. Only then is a non-activating overlay shown, displaying that frozen image, for you
//      to drag a selection on. The frontmost app never loses focus.

import AppKit
import AVFoundation
@preconcurrency import Carbon.HIToolbox
@preconcurrency import ScreenCaptureKit
import ServiceManagement
import UniformTypeIdentifiers

// MARK: - Hotkeys (edit here to change them)

enum Keys {
    static let modifiers = UInt32(controlKey | shiftKey)          // ⌃⇧
    static let menuModifiers: NSEvent.ModifierFlags = [.control, .shift]
    static let fullToFile = (code: UInt32(kVK_ANSI_3), char: "3")   // ⌃⇧3
    static let areaToClipboard = (code: UInt32(kVK_ANSI_4), char: "4") // ⌃⇧4
    static let areaToFile = (code: UInt32(kVK_ANSI_5), char: "5")   // ⌃⇧5
    static let recordArea = (code: UInt32(kVK_ANSI_6), char: "6")   // ⌃⇧6  (press again to stop)
    static let recordFull = (code: UInt32(kVK_ANSI_7), char: "7")   // ⌃⇧7  (press again to stop)
}

// MARK: - Model & settings

enum Destination { case clipboard, file }

struct Grab {
    let image: CGImage
    let scale: CGFloat          // pixels per point (2 on Retina) — used for DPI metadata
    var sizeText: String { "\(image.width) × \(image.height) px" }
}

enum ImageFormat: String, CaseIterable {
    case png, jpeg, tiff
    var title: String {
        switch self {
        case .png: "PNG (lossless)"
        case .jpeg: "JPEG (smaller files)"
        case .tiff: "TIFF (lossless)"
        }
    }
    var utType: UTType {
        switch self {
        case .png: .png
        case .jpeg: .jpeg
        case .tiff: .tiff
        }
    }
    var ext: String {
        switch self {
        case .png: "png"
        case .jpeg: "jpg"
        case .tiff: "tiff"
        }
    }
}

enum Settings {
    private static var d: UserDefaults { .standard }
    private static func bool(_ key: String, _ def: Bool) -> Bool {
        d.object(forKey: key) == nil ? def : d.bool(forKey: key)
    }

    static var format: ImageFormat {
        get { ImageFormat(rawValue: d.string(forKey: "format") ?? "") ?? .png }
        set { d.set(newValue.rawValue, forKey: "format") }
    }
    static var saveFolder: URL {
        get {
            if let p = d.string(forKey: "saveFolder") { return URL(fileURLWithPath: p, isDirectory: true) }
            return FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Pictures/Screen Grabs", isDirectory: true)
        }
        set { d.set(newValue.path, forKey: "saveFolder") }
    }
    static var askWhereToSave: Bool { get { bool("askWhere", false) } set { d.set(newValue, forKey: "askWhere") } }
    static var copyWhenSaving: Bool { get { bool("copyWhenSaving", false) } set { d.set(newValue, forKey: "copyWhenSaving") } }
    static var showCursor: Bool { get { bool("showCursor", false) } set { d.set(newValue, forKey: "showCursor") } }
    static var playSound: Bool { get { bool("playSound", true) } set { d.set(newValue, forKey: "playSound") } }
    static var showPreview: Bool { get { bool("showPreview", true) } set { d.set(newValue, forKey: "showPreview") } }
    static var videoFormat: VideoFormat {
        get { VideoFormat(rawValue: d.string(forKey: "videoFormat") ?? "") ?? .mp4 }
        set { d.set(newValue.rawValue, forKey: "videoFormat") }
    }
    static var recordFPS: Int {
        get { let v = d.integer(forKey: "recordFPS"); return v > 0 ? v : 60 }
        set { d.set(newValue, forKey: "recordFPS") }
    }
    static var recordSystemAudio: Bool { get { bool("recSysAudio", false) } set { d.set(newValue, forKey: "recSysAudio") } }
    static var recordMicrophone: Bool { get { bool("recMic", false) } set { d.set(newValue, forKey: "recMic") } }
    static var showClicks: Bool { get { bool("recClicks", true) } set { d.set(newValue, forKey: "recClicks") } }
    static var recordCountdown: Bool { get { bool("recCountdown", true) } set { d.set(newValue, forKey: "recCountdown") } }
    static var openRecording: Bool { get { bool("recOpen", false) } set { d.set(newValue, forKey: "recOpen") } }
    static var showLoupe: Bool { get { bool("showLoupe", true) } set { d.set(newValue, forKey: "showLoupe") } }
    static var delay: Int {
        get { let v = d.integer(forKey: "delay"); return v > 0 ? v : 5 }
        set { d.set(newValue, forKey: "delay") }
    }
}

// MARK: - Capture

struct FrozenScreen {
    let screen: NSScreen
    let image: CGImage
    let scale: CGFloat
}

enum CaptureError: LocalizedError {
    case noDisplays
    var errorDescription: String? { "No displays could be captured." }
}

@MainActor
enum Capturer {
    static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
            .map { CGDirectDisplayID($0.uint32Value) }
    }

    static func screenUnderMouse() -> NSScreen? {
        let m = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(m, $0.frame, false) } ?? NSScreen.main
    }

    /// Captures each screen at its full backing-pixel resolution.
    static func capture(_ screens: [NSScreen], excluding excludeIDs: Set<CGWindowID> = []) async throws -> [FrozenScreen] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let excluded = content.windows.filter { excludeIDs.contains($0.windowID) }
        var out: [FrozenScreen] = []
        for screen in screens {
            guard let id = displayID(of: screen),
                  let display = content.displays.first(where: { $0.displayID == id }) else { continue }
            let filter = SCContentFilter(display: display, excludingWindows: excluded)
            let scale = max(CGFloat(filter.pointPixelScale), screen.backingScaleFactor)
            let config = SCStreamConfiguration()
            config.width = Int((screen.frame.width * scale).rounded())
            config.height = Int((screen.frame.height * scale).rounded())
            config.captureResolution = .best
            config.scalesToFit = false
            config.showsCursor = Settings.showCursor
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            out.append(FrozenScreen(screen: screen, image: image, scale: scale))
        }
        if out.isEmpty { throw CaptureError.noDisplays }
        return out
    }
}

// MARK: - Output (clipboard / file)

@MainActor
enum Output {
    static func encode(_ image: CGImage, as type: UTType, scale: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        let dpi = 72 * scale
        var props: [CFString: Any] = [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi]
        if type == .jpeg { props[kCGImageDestinationLossyCompressionQuality] = 0.95 }
        if type == .tiff { props[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFCompression: 5] } // LZW
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    static func copy(_ g: Grab) {
        let pb = NSPasteboard.general
        pb.clearContents()
        if let png = encode(g.image, as: .png, scale: g.scale) { pb.setData(png, forType: .png) }
        if let tiff = encode(g.image, as: .tiff, scale: g.scale) { pb.setData(tiff, forType: .tiff) }
    }

    static func write(_ g: Grab, to url: URL, format: ImageFormat) throws {
        guard let data = encode(g.image, as: format.utType, scale: g.scale) else {
            throw NSError(domain: "ScreenGrab", code: 1, userInfo: [NSLocalizedDescriptionKey: "Couldn't encode the image."])
        }
        try data.write(to: url, options: .atomic)
    }

    static func baseName(prefix: String = "Screen Grab") -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return "\(prefix) \(f.string(from: Date()))"
    }

    static func uniqueURL(in folder: URL, base: String, ext: String) -> URL {
        var url = folder.appendingPathComponent("\(base).\(ext)")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(base) (\(n)).\(ext)")
            n += 1
        }
        return url
    }

    static let shutter: NSSound? = {
        let p = "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/Screen Capture.aif"
        return NSSound(contentsOfFile: p, byReference: true) ?? NSSound(named: "Tink")
    }()

    static func playShutter() {
        guard Settings.playSound, let s = shutter else { return }
        s.stop()
        s.play()
    }
}

// MARK: - Confirmation bubble (thumbnail + message, fades in and out)

@MainActor
enum HUD {
    private static var panel: NSPanel?
    private static var hideTask: Task<Void, Never>?

    static func show(_ title: String, detail: String? = nil, symbol: String = "checkmark.circle.fill",
                     tint: NSColor = .systemGreen, thumbnail: CGImage? = nil, duration: Double = 2.2) {
        _ = hideNow()
        guard let screen = Capturer.screenUnderMouse() else { return }

        // Leading visual: a thumbnail of the grab, or an SF Symbol.
        let leading = NSImageView()
        if let thumbnail {
            let w = CGFloat(thumbnail.width), h = CGFloat(thumbnail.height)
            let k = min(76 / max(w, 1), 48 / max(h, 1))
            leading.image = NSImage(cgImage: thumbnail, size: NSSize(width: w * k, height: h * k))
            leading.imageScaling = .scaleProportionallyUpOrDown
            leading.frame.size = NSSize(width: max(w * k, 20), height: max(h * k, 20))
            leading.wantsLayer = true
            leading.layer?.cornerRadius = 5
            leading.layer?.masksToBounds = true
            leading.layer?.borderWidth = 0.5
            leading.layer?.borderColor = NSColor.white.withAlphaComponent(0.25).cgColor
        } else {
            leading.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            leading.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 22, weight: .regular)
            leading.contentTintColor = tint
            leading.frame.size = NSSize(width: 28, height: 28)
        }

        let titleField = NSTextField(labelWithString: title)
        titleField.font = .systemFont(ofSize: 13, weight: .semibold)
        titleField.textColor = .labelColor
        titleField.lineBreakMode = .byTruncatingMiddle
        titleField.sizeToFit()
        let detailField = NSTextField(labelWithString: detail ?? "")
        detailField.font = .systemFont(ofSize: 11.5)
        detailField.textColor = .secondaryLabelColor
        detailField.lineBreakMode = .byTruncatingMiddle
        detailField.sizeToFit()

        let hasDetail = detail != nil
        let textW = min(max(titleField.frame.width, hasDetail ? detailField.frame.width : 0), 380)
        let lh = leading.frame.size
        let h = max(lh.height + 20, hasDetail ? 56 : 44)
        let w = 14 + lh.width + 12 + textW + 22
        let vf = screen.visibleFrame
        let frame = NSRect(x: vf.midX - w / 2, y: vf.maxY - h - 14, width: w, height: h)

        let p = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.level = .statusBar
        p.ignoresMouseEvents = true
        p.hasShadow = true
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let fx = NSVisualEffectView(frame: NSRect(origin: .zero, size: frame.size))
        fx.material = .hudWindow
        fx.state = .active
        fx.blendingMode = .behindWindow
        fx.wantsLayer = true
        fx.layer?.cornerRadius = min(h / 2, 16)
        fx.layer?.masksToBounds = true
        fx.layer?.borderWidth = 0.5
        fx.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

        leading.frame.origin = NSPoint(x: 14, y: (h - lh.height) / 2)
        fx.addSubview(leading)
        let tx = 14 + lh.width + 12
        if hasDetail {
            titleField.frame = NSRect(x: tx, y: h / 2 + 1, width: textW, height: titleField.frame.height)
            detailField.frame = NSRect(x: tx, y: h / 2 - detailField.frame.height - 1, width: textW,
                                       height: detailField.frame.height)
            fx.addSubview(detailField)
        } else {
            titleField.frame = NSRect(x: tx, y: (h - titleField.frame.height) / 2, width: textW,
                                      height: titleField.frame.height)
        }
        fx.addSubview(titleField)
        p.contentView = fx

        p.alphaValue = 0
        p.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            p.animator().alphaValue = 1
        }, completionHandler: nil)
        panel = p

        hideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(duration))
            if Task.isCancelled { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.35
                p.animator().alphaValue = 0
            }, completionHandler: nil)
            try? await Task.sleep(for: .milliseconds(400))
            if Task.isCancelled { return }
            if panel === p { _ = hideNow() }
        }
    }

    /// Returns true if a bubble was on screen.
    static func hideNow() -> Bool {
        hideTask?.cancel()
        hideTask = nil
        let was = panel != nil
        panel?.orderOut(nil)
        panel = nil
        return was
    }
}

/// Plain C callback for Carbon hotkeys (file scope, no captures, no actor isolation).
private let hotKeyHandler: EventHandlerUPP = { _, event, _ -> OSStatus in
    var hk = EventHotKeyID()
    let err = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                EventParamType(typeEventHotKeyID), nil,
                                MemoryLayout<EventHotKeyID>.size, nil, &hk)
    if err != noErr { return err }
    let id = hk.id
    Task { @MainActor in HotKeyCenter.shared.fire(id) }
    return noErr
}

// MARK: - Global hotkeys (Carbon: no Accessibility permission needed, never steals focus)

@MainActor
final class HotKeyCenter {
    static let shared = HotKeyCenter()
    private var handlers: [UInt32: () -> Void] = [:]
    private var refs: [EventHotKeyRef] = []
    private var nextID: UInt32 = 1
    private var installed = false

    @discardableResult
    func register(keyCode: UInt32, modifiers: UInt32, handler: @escaping () -> Void) -> Bool {
        installIfNeeded()
        let id = nextID
        nextID += 1
        var ref: EventHotKeyRef?
        let hkID = EventHotKeyID(signature: OSType(0x5347_5242), id: id) // 'SGRB'
        let status = RegisterEventHotKey(keyCode, modifiers, hkID, GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else {
            NSLog("ScreenGrab: could not register hotkey \(keyCode) (status \(status)) — another app may own it")
            return false
        }
        refs.append(ref)
        handlers[id] = handler
        return true
    }

    func fire(_ id: UInt32) { handlers[id]?() }

    private func installIfNeeded() {
        guard !installed else { return }
        installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), hotKeyHandler, 1, &spec, nil, nil)
    }
}

// MARK: - Selection overlay

final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class SelectionSession {
    private var panels: [OverlayPanel] = []
    private var views: [SelectionView] = []
    private let onFinish: (Grab?) -> Void
    private let onRecord: ((NSScreen, NSRect?) -> Void)?
    private var finished = false

    /// With `onRecord`, the selection picks an area to record instead of grabbing an image.
    init(frozen: [FrozenScreen], onFinish: @escaping (Grab?) -> Void,
         onRecord: ((NSScreen, NSRect?) -> Void)? = nil) {
        self.onFinish = onFinish
        self.onRecord = onRecord
        for f in frozen {
            let frame = f.screen.frame
            let panel = OverlayPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                     backing: .buffered, defer: false)
            panel.setFrame(frame, display: false)
            panel.level = .screenSaver
            panel.isOpaque = true
            panel.backgroundColor = .black
            panel.hasShadow = false
            panel.isFloatingPanel = true
            panel.hidesOnDeactivate = false
            panel.becomesKeyOnlyIfNeeded = false
            panel.isReleasedWhenClosed = false
            panel.animationBehavior = .none
            panel.acceptsMouseMovedEvents = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

            // Frozen screenshot as the background (GPU-composited, so redraws stay cheap).
            let bounds = NSRect(origin: .zero, size: frame.size)
            let container = NSView(frame: bounds)
            container.wantsLayer = true
            container.layer?.contents = f.image
            container.layer?.contentsGravity = .resize
            container.layer?.contentsScale = f.scale

            let view = SelectionView(frame: bounds, image: f.image, scale: f.scale)
            view.autoresizingMask = [.width, .height]
            view.onDone = { [weak self] grab in self?.finish(grab) }
            if onRecord != nil {
                let screen = f.screen
                view.recordMode = true
                view.onRecordRect = { [weak self] rect in self?.finishRecord(screen, rect) }
            }
            container.addSubview(view)
            panel.contentView = container

            panels.append(panel)
            views.append(view)
        }
    }

    func show() {
        let mouse = NSEvent.mouseLocation
        for p in panels { p.orderFrontRegardless() }
        let idx = panels.firstIndex { NSMouseInRect(mouse, $0.frame, false) } ?? 0
        guard panels.indices.contains(idx) else { return }
        panels[idx].makeKey()
        panels[idx].makeFirstResponder(views[idx])
        views[idx].primeMouse()
        NSCursor.crosshair.set()
    }

    func finishRecord(_ screen: NSScreen, _ rect: NSRect?) {
        guard !finished else { return }
        finished = true
        for p in panels { p.orderOut(nil) }
        NSCursor.arrow.set()
        let old = (panels, views)
        Task { @MainActor in _ = old }
        panels = []
        views = []
        onRecord?(screen, rect)
    }

    func finish(_ grab: Grab?) {
        guard !finished else { return }
        finished = true
        for p in panels { p.orderOut(nil) }
        NSCursor.arrow.set()
        // Release the windows on the next turn — we may be inside one of their event handlers.
        let old = (panels, views)
        Task { @MainActor in _ = old }
        panels = []
        views = []
        onFinish(grab)
    }
}

final class SelectionView: NSView {
    var onDone: ((Grab?) -> Void)?
    var recordMode = false
    var onRecordRect: ((NSRect?) -> Void)?      // nil rect = whole screen
    private let image: CGImage
    private let scale: CGFloat
    private var start: NSPoint?
    private var current: NSPoint?
    private var mouse: NSPoint?

    init(frame: NSRect, image: CGImage, scale: CGFloat) {
        self.image = image
        self.scale = scale
        super.init(frame: frame)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var isFlipped: Bool { false }

    private var sx: CGFloat { CGFloat(image.width) / max(bounds.width, 1) }
    private var sy: CGFloat { CGFloat(image.height) / max(bounds.height, 1) }

    func primeMouse() {
        guard let w = window else { return }
        let p = w.convertPoint(fromScreen: NSEvent.mouseLocation)
        mouse = convert(p, from: nil)
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds,
                                       options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    private func clamp(_ e: NSEvent) -> NSPoint {
        let p = convert(e.locationInWindow, from: nil)
        return NSPoint(x: min(max(p.x, 0), bounds.width), y: min(max(p.y, 0), bounds.height))
    }

    private var selectionRect: NSRect? {
        guard let s = start, let c = current else { return nil }
        let r = NSRect(x: min(s.x, c.x), y: min(s.y, c.y), width: abs(s.x - c.x), height: abs(s.y - c.y))
        return (r.width < 1 && r.height < 1) ? nil : r
    }

    /// View rect (points, bottom-left origin) → image rect (pixels, top-left origin), snapped outward to whole pixels.
    private func pixelRect(_ r: NSRect) -> CGRect {
        let H = bounds.height
        let x0 = (r.minX * sx).rounded(.down), x1 = (r.maxX * sx).rounded(.up)
        let y0 = ((H - r.maxY) * sy).rounded(.down), y1 = ((H - r.minY) * sy).rounded(.up)
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
            .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }

    // Mouse

    override func mouseEntered(with e: NSEvent) { mouse = clamp(e); NSCursor.crosshair.set(); needsDisplay = true }
    override func mouseExited(with e: NSEvent) { if start == nil { mouse = nil; needsDisplay = true } }
    override func mouseMoved(with e: NSEvent) { mouse = clamp(e); NSCursor.crosshair.set(); needsDisplay = true }

    override func mouseDown(with e: NSEvent) {
        let p = clamp(e)
        start = p; current = p; mouse = p
        needsDisplay = true
    }

    override func mouseDragged(with e: NSEvent) {
        let p = clamp(e)
        if start == nil { start = p }   // in case the mouse-down went to a menu that was closing
        current = p; mouse = p
        needsDisplay = true
    }

    override func mouseUp(with e: NSEvent) {
        guard let s = start else { return }
        let p = clamp(e)
        let r = NSRect(x: min(s.x, p.x), y: min(s.y, p.y), width: abs(s.x - p.x), height: abs(s.y - p.y))
        start = nil; current = nil
        if recordMode {
            let snapped = NSRect(x: r.minX.rounded(), y: r.minY.rounded(), width: r.width.rounded(), height: r.height.rounded())
            onRecordRect?((r.width < 3 && r.height < 3) || snapped.width < 16 || snapped.height < 16 ? nil : snapped)
            return
        }
        if r.width < 3 && r.height < 3 {
            onDone?(Grab(image: image, scale: scale))                 // simple click → whole screen
        } else {
            let px = pixelRect(r)
            if !px.isEmpty, let cropped = image.cropping(to: px) {
                onDone?(Grab(image: cropped, scale: scale))
            } else {
                onDone?(nil)
            }
        }
    }

    override func rightMouseDown(with e: NSEvent) { onDone?(nil) }

    // Keyboard

    override func keyDown(with e: NSEvent) {
        switch Int(e.keyCode) {
        case kVK_Escape: onDone?(nil)
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if recordMode { onRecordRect?(nil) } else { onDone?(Grab(image: image, scale: scale)) }
        default: super.keyDown(with: e)
        }
    }
    override func cancelOperation(_ sender: Any?) { onDone?(nil) }

    // Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let sel = selectionRect

        // Dim everything except the selection.
        let dim = NSBezierPath(rect: bounds)
        if let sel { dim.appendRect(sel); dim.windingRule = .evenOdd }
        NSColor.black.withAlphaComponent(sel == nil ? 0.22 : 0.5).setFill()
        dim.fill()

        if let sel {
            // Dark hairline outside + white line inside: visible on any background.
            let outer = NSBezierPath(rect: sel.insetBy(dx: -1.5, dy: -1.5))
            outer.lineWidth = 1
            NSColor.black.withAlphaComponent(0.4).setStroke()
            outer.stroke()
            let inner = NSBezierPath(rect: sel.insetBy(dx: -0.5, dy: -0.5))
            inner.lineWidth = 1
            NSColor.white.setStroke()
            inner.stroke()
            handles(for: sel)

            let px = pixelRect(sel)
            let text = "\(Int(px.width)) × \(Int(px.height))"
            let sz = pillSize(text, size: 12)
            var y = sel.maxY + 8
            if y + sz.height > bounds.height - 4 { y = sel.maxY - sz.height - 8 }
            pill(text, at: NSPoint(x: sel.minX, y: y))
        } else if let m = mouse {
            crosshair(at: m)
            hint()
        }

        if let m = mouse, Settings.showLoupe { loupe(at: m, ctx: ctx) }
    }

    private func handles(for r: NSRect) {
        let pts = [NSPoint(x: r.minX, y: r.minY), NSPoint(x: r.maxX, y: r.minY),
                   NSPoint(x: r.minX, y: r.maxY), NSPoint(x: r.maxX, y: r.maxY),
                   NSPoint(x: r.midX, y: r.minY), NSPoint(x: r.midX, y: r.maxY),
                   NSPoint(x: r.minX, y: r.midY), NSPoint(x: r.maxX, y: r.midY)]
        NSGraphicsContext.saveGraphicsState()
        let sh = NSShadow()
        sh.shadowColor = NSColor.black.withAlphaComponent(0.45)
        sh.shadowBlurRadius = 3
        sh.shadowOffset = NSSize(width: 0, height: -0.5)
        sh.set()
        NSColor.white.setFill()
        let rad: CGFloat = (r.width < 40 || r.height < 40) ? 2.5 : 3.5
        for (i, p) in pts.enumerated() where i < 4 || (r.width > 60 && r.height > 60) {
            NSBezierPath(ovalIn: NSRect(x: p.x - rad, y: p.y - rad, width: rad * 2, height: rad * 2)).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    private func crosshair(at m: NSPoint) {
        let gap: CGFloat = 12
        let x = m.x.rounded(.down) + 0.5, y = m.y.rounded(.down) + 0.5
        let l = NSBezierPath()
        l.move(to: NSPoint(x: 0, y: y)); l.line(to: NSPoint(x: x - gap, y: y))
        l.move(to: NSPoint(x: x + gap, y: y)); l.line(to: NSPoint(x: bounds.width, y: y))
        l.move(to: NSPoint(x: x, y: 0)); l.line(to: NSPoint(x: x, y: y - gap))
        l.move(to: NSPoint(x: x, y: y + gap)); l.line(to: NSPoint(x: x, y: bounds.height))
        NSGraphicsContext.saveGraphicsState()
        let sh = NSShadow()
        sh.shadowColor = NSColor.black.withAlphaComponent(0.6)
        sh.shadowBlurRadius = 1.5
        sh.shadowOffset = .zero
        sh.set()
        l.lineWidth = 1
        NSColor.white.withAlphaComponent(0.85).setStroke()
        l.stroke()
        NSGraphicsContext.restoreGraphicsState()
    }

    private func hint() {
        let text = recordMode
            ? "Drag the area to record   ·   Click to record the whole screen   ·   Esc to cancel"
            : "Drag to select   ·   Click for whole screen   ·   Esc to cancel"
        let sz = pillSize(text, size: 13, weight: .medium, mono: false)
        pill(text, at: NSPoint(x: bounds.midX - sz.width / 2, y: 36), size: 13, weight: .medium, mono: false)
    }

    private func font(_ size: CGFloat, _ weight: NSFont.Weight, mono: Bool) -> NSFont {
        mono ? .monospacedDigitSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)
    }

    private func pillSize(_ text: String, size: CGFloat, weight: NSFont.Weight = .semibold, mono: Bool = true,
                          swatch: Bool = false) -> NSSize {
        let s = (text as NSString).size(withAttributes: [.font: font(size, weight, mono: mono)])
        return NSSize(width: ceil(s.width) + 20 + (swatch ? 16 : 0), height: ceil(s.height) + 10)
    }

    /// Dark translucent capsule label.
    private func pill(_ text: String, at point: NSPoint, size: CGFloat = 12, weight: NSFont.Weight = .semibold,
                      mono: Bool = true, swatch: NSColor? = nil) {
        let f = font(size, weight, mono: mono)
        let str = NSAttributedString(string: text, attributes: [.font: f, .foregroundColor: NSColor.white])
        let sz = pillSize(text, size: size, weight: weight, mono: mono, swatch: swatch != nil)
        var r = NSRect(origin: point, size: sz)
        r.origin.x = min(max(r.origin.x, 6), bounds.width - r.width - 6)
        r.origin.y = min(max(r.origin.y, 6), bounds.height - r.height - 6)
        let path = NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2)

        NSGraphicsContext.saveGraphicsState()
        let sh = NSShadow()
        sh.shadowColor = NSColor.black.withAlphaComponent(0.35)
        sh.shadowBlurRadius = 8
        sh.shadowOffset = NSSize(width: 0, height: -2)
        sh.set()
        NSColor(calibratedWhite: 0.1, alpha: 0.85).setFill()
        path.fill()
        NSGraphicsContext.restoreGraphicsState()
        path.lineWidth = 1
        NSColor.white.withAlphaComponent(0.14).setStroke()
        path.stroke()

        var tx = r.minX + 10
        if let swatch {
            let d: CGFloat = 10
            let c = NSBezierPath(ovalIn: NSRect(x: tx, y: r.midY - d / 2, width: d, height: d))
            swatch.setFill()
            c.fill()
            NSColor.white.withAlphaComponent(0.6).setStroke()
            c.lineWidth = 1
            c.stroke()
            tx += d + 6
        }
        str.draw(at: NSPoint(x: tx, y: r.minY + 5))
    }

    private func pixelColor(x: Int, y: Int) -> (color: NSColor, hex: String)? {
        guard x >= 0, y >= 0, x < image.width, y < image.height,
              let one = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)),
              let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var px: [UInt8] = [0, 0, 0, 0]
        let ok = px.withUnsafeMutableBytes { buf -> Bool in
            guard let c = CGContext(data: buf.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                    space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            c.draw(one, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard ok else { return nil }
        let color = NSColor(srgbRed: CGFloat(px[0]) / 255, green: CGFloat(px[1]) / 255, blue: CGFloat(px[2]) / 255, alpha: 1)
        return (color, String(format: "#%02X%02X%02X", px[0], px[1], px[2]))
    }

    /// Circular pixel magnifier with pixel grid, plus position and colour readout.
    private func loupe(at m: NSPoint, ctx: CGContext) {
        let cells = 15
        let cell: CGFloat = 9
        let size = CGFloat(cells) * cell
        let half = cells / 2
        let cx = Int((m.x * sx).rounded(.down))
        let cy = Int(((bounds.height - m.y) * sy).rounded(.down))
        let src = CGRect(x: cx - half, y: cy - half, width: cells, height: cells)
        let imgRect = CGRect(x: 0, y: 0, width: image.width, height: image.height)

        var box = NSRect(x: m.x + 28, y: m.y - 28 - size, width: size, height: size)
        if box.maxX > bounds.width - 8 { box.origin.x = m.x - 28 - size }
        if box.minY < 44 { box.origin.y = m.y + 28 }
        let circle = CGPath(ellipseIn: box, transform: nil)

        // Drop shadow
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -3), blur: 12, color: NSColor.black.withAlphaComponent(0.5).cgColor)
        ctx.addPath(circle)
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(circle)
        ctx.clip()
        let inter = src.intersection(imgRect)
        if !inter.isNull, !inter.isEmpty, let piece = image.cropping(to: inter) {
            let dest = CGRect(x: box.minX + (inter.minX - src.minX) * cell,
                              y: box.maxY - (inter.maxY - src.minY) * cell,
                              width: inter.width * cell, height: inter.height * cell)
            ctx.interpolationQuality = .none
            ctx.draw(piece, in: dest)
        }
        // Pixel grid
        ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.12).cgColor)
        ctx.setLineWidth(0.5)
        for i in 1..<cells {
            let o = CGFloat(i) * cell
            ctx.move(to: CGPoint(x: box.minX + o, y: box.minY)); ctx.addLine(to: CGPoint(x: box.minX + o, y: box.maxY))
            ctx.move(to: CGPoint(x: box.minX, y: box.minY + o)); ctx.addLine(to: CGPoint(x: box.maxX, y: box.minY + o))
        }
        ctx.strokePath()
        // Centre pixel
        let center = CGRect(x: box.minX + CGFloat(half) * cell, y: box.maxY - CGFloat(half + 1) * cell,
                            width: cell, height: cell)
        ctx.setLineWidth(1)
        ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.8).cgColor)
        ctx.stroke(center.insetBy(dx: -1.5, dy: -1.5))
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.stroke(center.insetBy(dx: -0.5, dy: -0.5))
        ctx.restoreGState()

        // Ring
        ctx.saveGState()
        ctx.addPath(CGPath(ellipseIn: box.insetBy(dx: 1.5, dy: 1.5), transform: nil))
        ctx.setLineWidth(3)
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.strokePath()
        ctx.addPath(CGPath(ellipseIn: box.insetBy(dx: -0.5, dy: -0.5), transform: nil))
        ctx.setLineWidth(1)
        ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.35).cgColor)
        ctx.strokePath()
        ctx.restoreGState()

        // Readout
        let pc = pixelColor(x: cx, y: cy)
        let text = "\(cx), \(cy)" + (pc.map { "   \($0.hex)" } ?? "")
        let sz = pillSize(text, size: 11, swatch: pc != nil)
        pill(text, at: NSPoint(x: box.midX - sz.width / 2, y: box.minY - sz.height - 8), size: 11, swatch: pc?.color)
    }
}

// MARK: - Screen recording (ScreenCaptureKit recording output, macOS 15+)

enum VideoFormat: String, CaseIterable {
    case mp4, hevc
    var title: String {
        switch self {
        case .mp4: "MP4 (H.264) — plays everywhere"
        case .hevc: "MOV (HEVC) — smaller files, up to 8K"
        }
    }
    var ext: String { self == .mp4 ? "mp4" : "mov" }
}

@available(macOS 15.0, *)
final class RecordingRelay: NSObject, SCStreamDelegate, SCRecordingOutputDelegate {
    var onStreamStopped: (@Sendable (Error) -> Void)?
    var onFinished: (@Sendable () -> Void)?
    var onFailed: (@Sendable (Error) -> Void)?

    func stream(_ stream: SCStream, didStopWithError error: Error) { onStreamStopped?(error) }
    func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) { onFailed?(error) }
    func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) { onFinished?() }
}

@available(macOS 15.0, *)
@MainActor
final class ScreenRecorder {
    private var stream: SCStream?
    private var output: SCRecordingOutput?
    private let relay = RecordingRelay()
    private var finished = false
    private(set) var failure: Error?
    private(set) var url: URL?
    var onUnexpectedStop: ((Error) -> Void)?

    /// `sourceRect` is in the display's own points with a top-left origin; nil records the whole display.
    func start(screen: NSScreen, sourceRect: CGRect?, excluding ids: Set<CGWindowID>, to url: URL) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let id = Capturer.displayID(of: screen),
              let display = content.displays.first(where: { $0.displayID == id }) else { throw CaptureError.noDisplays }
        let excluded = content.windows.filter { ids.contains($0.windowID) }
        let filter = SCContentFilter(display: display, excludingWindows: excluded)
        let scale = max(CGFloat(filter.pointPixelScale), screen.backingScaleFactor)
        let src = sourceRect ?? CGRect(origin: .zero, size: screen.frame.size)

        // Full native resolution, capped to what the encoder supports.
        let fmt = Settings.videoFormat
        var w = src.width * scale, h = src.height * scale
        let maxDim: CGFloat = fmt == .mp4 ? 4096 : 8192
        let fit = min(1, maxDim / max(w, 1), maxDim / max(h, 1))
        w *= fit
        h *= fit

        let cfg = SCStreamConfiguration()
        if sourceRect != nil { cfg.sourceRect = src }
        cfg.width = max(2, Int(w) & ~1)
        cfg.height = max(2, Int(h) & ~1)
        cfg.captureResolution = .best
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(Settings.recordFPS))
        cfg.queueDepth = 8
        cfg.showsCursor = true
        cfg.showMouseClicks = Settings.showClicks
        cfg.capturesAudio = Settings.recordSystemAudio
        cfg.excludesCurrentProcessAudio = true
        cfg.captureMicrophone = Settings.recordMicrophone

        let rc = SCRecordingOutputConfiguration()
        rc.outputURL = url
        rc.outputFileType = fmt == .mp4 ? .mp4 : .mov
        rc.videoCodecType = fmt == .mp4 ? .h264 : .hevc

        relay.onFinished = { Task { @MainActor in self.finished = true } }
        relay.onFailed = { e in Task { @MainActor in self.failure = e; self.finished = true } }
        relay.onStreamStopped = { e in Task { @MainActor in self.failure = e; self.onUnexpectedStop?(e) } }

        let s = SCStream(filter: filter, configuration: cfg, delegate: relay)
        let o = SCRecordingOutput(configuration: rc, delegate: relay)
        try s.addRecordingOutput(o)
        try await s.startCapture()
        stream = s
        output = o
        self.url = url
    }

    /// Stops, waits for the file to be finalised, and returns its URL.
    func stop() async -> URL? {
        if let s = stream {
            stream = nil
            try? await s.stopCapture()
            for _ in 0..<80 where !finished { try? await Task.sleep(for: .milliseconds(100)) }
        }
        output = nil
        relay.onFinished = nil
        relay.onFailed = nil
        relay.onStreamStopped = nil
        onUnexpectedStop = nil
        return url
    }
}

/// Big 3-2-1 before a recording starts.
@MainActor
enum Countdown {
    static func run(on screen: NSScreen, seconds: Int = 3) async {
        let d: CGFloat = 150
        let f = screen.frame
        let p = NSPanel(contentRect: NSRect(x: f.midX - d / 2, y: f.midY - d / 2, width: d, height: d),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.level = .screenSaver
        p.ignoresMouseEvents = true
        p.hasShadow = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let fx = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: d, height: d))
        fx.material = .hudWindow
        fx.state = .active
        fx.blendingMode = .behindWindow
        fx.wantsLayer = true
        fx.layer?.cornerRadius = d / 2
        fx.layer?.masksToBounds = true
        let label = NSTextField(labelWithString: "\(seconds)")
        label.font = .monospacedDigitSystemFont(ofSize: 68, weight: .semibold)
        label.alignment = .center
        label.sizeToFit()
        label.frame = NSRect(x: 0, y: (d - label.frame.height) / 2 + 8, width: d, height: label.frame.height)
        let sub = NSTextField(labelWithString: "Recording in")
        sub.font = .systemFont(ofSize: 12, weight: .medium)
        sub.textColor = .secondaryLabelColor
        sub.alignment = .center
        sub.sizeToFit()
        sub.frame = NSRect(x: 0, y: 30, width: d, height: sub.frame.height)
        fx.addSubview(label)
        fx.addSubview(sub)
        p.contentView = fx
        p.orderFrontRegardless()
        for i in stride(from: seconds, through: 1, by: -1) {
            label.stringValue = "\(i)"
            try? await Task.sleep(for: .seconds(1))
        }
        p.orderOut(nil)
        try? await Task.sleep(for: .milliseconds(80))
    }
}

/// Dashed red outline shown around the area being recorded (click-through, excluded from the video).
final class RecordingBorderView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(rect: bounds.insetBy(dx: 1.5, dy: 1.5))
        path.lineWidth = 3
        let dash: [CGFloat] = [10, 6]
        path.setLineDash(dash, count: 2, phase: 0)
        NSColor.systemRed.setStroke()
        path.stroke()
    }
}

@MainActor
func makeRecordingBorder(screen: NSScreen, rect: NSRect) -> NSPanel {
    let global = NSRect(x: screen.frame.minX + rect.minX, y: screen.frame.minY + rect.minY,
                        width: rect.width, height: rect.height).insetBy(dx: -4, dy: -4)
    let p = NSPanel(contentRect: global, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    p.isOpaque = false
    p.backgroundColor = .clear
    p.ignoresMouseEvents = true
    p.hasShadow = false
    p.level = .statusBar
    p.isReleasedWhenClosed = false
    p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    p.contentView = RecordingBorderView(frame: NSRect(origin: .zero, size: global.size))
    return p
}

// MARK: - Preview window with crop & markup

enum EditTool: Int { case pointer = 0, crop, marker, highlighter }

struct Stroke {
    var points: [CGPoint]          // image pixel coordinates (top-left origin)
    var color: NSColor
    var width: CGFloat             // image pixels
    var highlighter: Bool

    var strokeColor: CGColor { (highlighter ? color.withAlphaComponent(0.4) : color).cgColor }

    /// Smoothed path through the points (quadratic curves through midpoints).
    var path: CGPath {
        let p = CGMutablePath()
        guard let first = points.first else { return p }
        p.move(to: first)
        if points.count == 1 { p.addLine(to: first); return p }
        if points.count == 2 { p.addLine(to: points[1]); return p }
        for i in 1..<points.count {
            let a = points[i - 1], b = points[i]
            p.addQuadCurve(to: CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2), control: a)
        }
        p.addLine(to: points[points.count - 1])
        return p
    }
}

/// Dark capsule label, used for hints and sizes on the canvas.
@MainActor
func drawCanvasPill(_ text: String, centerX: CGFloat, y: CGFloat, in bounds: NSRect, size: CGFloat = 12) {
    let font = NSFont.systemFont(ofSize: size, weight: .medium)
    let str = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.white])
    let s = str.size()
    var r = NSRect(x: centerX - (s.width + 20) / 2, y: y, width: ceil(s.width) + 20, height: ceil(s.height) + 10)
    r.origin.x = min(max(r.origin.x, bounds.minX + 6), bounds.maxX - r.width - 6)
    r.origin.y = min(max(r.origin.y, bounds.minY + 6), bounds.maxY - r.height - 6)
    let path = NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2)
    NSGraphicsContext.saveGraphicsState()
    let sh = NSShadow()
    sh.shadowColor = NSColor.black.withAlphaComponent(0.3)
    sh.shadowBlurRadius = 6
    sh.shadowOffset = NSSize(width: 0, height: -1)
    sh.set()
    NSColor(calibratedWhite: 0.1, alpha: 0.82).setFill()
    path.fill()
    NSGraphicsContext.restoreGraphicsState()
    str.draw(at: NSPoint(x: r.minX + 10, y: r.minY + 5))
}

final class CanvasOverlay: NSView {
    weak var canvas: EditorCanvas?
    override func draw(_ dirtyRect: NSRect) { canvas?.drawOverlay() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with e: NSEvent) { canvas?.mouseDownAt(convert(e.locationInWindow, from: nil), event: e) }
    override func mouseDragged(with e: NSEvent) { canvas?.mouseDraggedAt(convert(e.locationInWindow, from: nil), event: e) }
    override func mouseUp(with e: NSEvent) { canvas?.mouseUpAt(convert(e.locationInWindow, from: nil), event: e) }
    override func resetCursorRects() { canvas?.addCursorRects(to: self) }
}

/// The editable image: crop rectangle + marker/highlighter strokes, with undo/redo.
final class EditorCanvas: NSView, NSDraggingSource {
    private enum Edit {
        case stroke(Stroke)
        case crop(from: CGRect, to: CGRect)
    }
    private struct Edges: OptionSet {
        let rawValue: Int
        static let left = Edges(rawValue: 1), right = Edges(rawValue: 2), top = Edges(rawValue: 4), bottom = Edges(rawValue: 8)
    }
    private enum CropDrag {
        case create(CGPoint, previous: CGRect)
        case move(offset: CGPoint, start: CGRect)
        case resize(Edges, start: CGRect)
    }

    static let palette: [(name: String, color: NSColor)] = [
        ("Red", NSColor(srgbRed: 1.00, green: 0.23, blue: 0.19, alpha: 1)),
        ("Orange", NSColor(srgbRed: 1.00, green: 0.58, blue: 0.00, alpha: 1)),
        ("Yellow", NSColor(srgbRed: 1.00, green: 0.84, blue: 0.00, alpha: 1)),
        ("Green", NSColor(srgbRed: 0.20, green: 0.78, blue: 0.35, alpha: 1)),
        ("Blue", NSColor(srgbRed: 0.00, green: 0.48, blue: 1.00, alpha: 1)),
        ("Black", NSColor(srgbRed: 0.05, green: 0.05, blue: 0.05, alpha: 1)),
        ("White", NSColor(srgbRed: 1.00, green: 1.00, blue: 1.00, alpha: 1)),
    ]
    static let markerWidths: [CGFloat] = [2, 4, 8]          // points (× Retina scale = pixels)
    static let highlighterWidths: [CGFloat] = [12, 20, 32]

    let base: CGImage
    let scale: CGFloat
    private let full: CGRect
    private(set) var tool: EditTool = .pointer
    var colorIndex: [EditTool: Int] = [.marker: 0, .highlighter: 2]
    var sizeIndex: [EditTool: Int] = [.marker: 1, .highlighter: 1]
    private(set) var cropRect: CGRect
    private var pendingCrop: CGRect?
    private var cropDrag: CropDrag?
    private var strokes: [Stroke] = []
    private var live: Stroke?
    private var undoStack: [Edit] = []
    private var redoStack: [Edit] = []
    var onChange: (() -> Void)?
    var fileProvider: (() -> URL?)?

    private let host = NSView()
    private let overlay = CanvasOverlay()
    private let shadowLayer = CALayer()
    private let imageLayer = CALayer()
    private let strokesLayer = CALayer()
    private let liveLayer = CAShapeLayer()
    private var shownRegion: CGRect = .null

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    var isEdited: Bool { !strokes.isEmpty || cropRect != full }
    var isCropping: Bool { pendingCrop != nil }
    var outputSize: CGSize { (pendingCrop ?? cropRect).size }

    init(frame: NSRect, image: CGImage, scale: CGFloat) {
        base = image
        self.scale = scale
        full = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        cropRect = full
        super.init(frame: frame)

        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        host.wantsLayer = true
        addSubview(host)
        overlay.frame = bounds
        overlay.autoresizingMask = [.width, .height]
        overlay.canvas = self
        addSubview(overlay)

        shadowLayer.backgroundColor = NSColor.black.cgColor
        shadowLayer.shadowColor = NSColor.black.cgColor
        shadowLayer.shadowOpacity = 0.28
        shadowLayer.shadowRadius = 14
        shadowLayer.shadowOffset = CGSize(width: 0, height: -4)
        imageLayer.contentsGravity = .resize
        imageLayer.minificationFilter = .trilinear
        imageLayer.borderWidth = 0.5
        imageLayer.borderColor = NSColor.black.withAlphaComponent(0.2).cgColor
        strokesLayer.masksToBounds = true
        liveLayer.fillColor = nil
        liveLayer.lineCap = .round
        liveLayer.lineJoin = .round
        host.layer?.addSublayer(shadowLayer)
        host.layer?.addSublayer(imageLayer)
        host.layer?.addSublayer(strokesLayer)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    // Geometry

    private var region: CGRect { pendingCrop != nil ? full : cropRect }

    var imageRect: NSRect {
        let reg = region
        let pt = NSSize(width: reg.width / scale, height: reg.height / scale)
        let avail = bounds.insetBy(dx: 28, dy: 22)
        let k = min(1, avail.width / max(pt.width, 1), avail.height / max(pt.height, 1))
        let w = max((pt.width * k).rounded(), 1), h = max((pt.height * k).rounded(), 1)
        return NSRect(x: (bounds.midX - w / 2).rounded(), y: (bounds.midY - h / 2).rounded(), width: w, height: h)
    }

    private var k: CGFloat { imageRect.width / max(region.width, 1) }

    /// image pixels → this view's coordinates
    private var toView: CGAffineTransform {
        let r = imageRect, reg = region
        return CGAffineTransform(translationX: r.minX, y: r.maxY)
            .scaledBy(x: k, y: -k).translatedBy(x: -reg.minX, y: -reg.minY)
    }
    private func pixelPoint(_ p: NSPoint) -> CGPoint { p.applying(toView.inverted()) }
    private func viewRect(_ r: CGRect) -> CGRect { r.applying(toView).standardized }
    private func clamp(_ p: CGPoint) -> CGPoint {
        CGPoint(x: min(max(p.x, 0), full.width), y: min(max(p.y, 0), full.height))
    }

    override func layout() {
        super.layout()
        refresh()
    }

    func refresh() {
        let r = imageRect, reg = region
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if reg != shownRegion {
            imageLayer.contents = base.cropping(to: reg)
            shownRegion = reg
        }
        imageLayer.contentsScale = window?.backingScaleFactor ?? 2
        imageLayer.frame = r
        shadowLayer.frame = r
        shadowLayer.shadowPath = CGPath(rect: CGRect(origin: .zero, size: r.size), transform: nil)
        strokesLayer.frame = r
        strokesLayer.sublayers?.forEach { $0.removeFromSuperlayer() }
        for s in strokes { strokesLayer.addSublayer(shapeLayer(for: s)) }
        strokesLayer.addSublayer(liveLayer)
        updateLiveLayer()
        CATransaction.commit()
        overlay.needsDisplay = true
        window?.invalidateCursorRects(for: overlay)
    }

    /// image pixels → strokesLayer's own coordinates
    private var layerTransform: CGAffineTransform {
        let r = imageRect, reg = region
        return CGAffineTransform(translationX: 0, y: r.height).scaledBy(x: k, y: -k).translatedBy(x: -reg.minX, y: -reg.minY)
    }

    private func shapeLayer(for s: Stroke) -> CAShapeLayer {
        let l = CAShapeLayer()
        var t = layerTransform
        l.frame = strokesLayer.bounds
        l.path = s.path.copy(using: &t)
        l.fillColor = nil
        l.strokeColor = s.strokeColor
        l.lineWidth = s.width * k
        l.lineCap = .round
        l.lineJoin = .round
        return l
    }

    private func updateLiveLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        liveLayer.frame = strokesLayer.bounds
        if let s = live {
            var t = layerTransform
            liveLayer.path = s.path.copy(using: &t)
            liveLayer.strokeColor = s.strokeColor
            liveLayer.lineWidth = s.width * k
        } else {
            liveLayer.path = nil
        }
        CATransaction.commit()
    }

    // Tools

    func setTool(_ t: EditTool) {
        if t == tool { return }
        if tool == .crop { applyCrop(switchTo: t); return }
        tool = t
        if t == .crop { pendingCrop = cropRect }
        refresh()
        onChange?()
    }

    func applyCrop(switchTo next: EditTool = .pointer) {
        guard let p = pendingCrop else { return }
        pendingCrop = nil
        cropDrag = nil
        let r = p.integral.intersection(full)
        if r.width >= 2, r.height >= 2, r != cropRect {
            let old = cropRect
            cropRect = r
            push(.crop(from: old, to: r))
        }
        tool = next
        if next == .crop { pendingCrop = cropRect }
        refresh()
        onChange?()
    }

    func cancelCrop() {
        pendingCrop = nil
        cropDrag = nil
        tool = .pointer
        refresh()
        onChange?()
    }

    // History

    private func push(_ e: Edit) {
        undoStack.append(e)
        redoStack.removeAll()
    }

    func undo() {
        if isCropping { cancelCrop(); return }
        guard let e = undoStack.popLast() else { return }
        switch e {
        case .stroke: if !strokes.isEmpty { strokes.removeLast() }
        case .crop(let from, _): cropRect = from
        }
        redoStack.append(e)
        refresh()
        onChange?()
    }

    func redo() {
        guard !isCropping, let e = redoStack.popLast() else { return }
        switch e {
        case .stroke(let s): strokes.append(s)
        case .crop(_, let to): cropRect = to
        }
        undoStack.append(e)
        refresh()
        onChange?()
    }

    func revert() {
        pendingCrop = nil
        cropDrag = nil
        live = nil
        strokes = []
        cropRect = full
        undoStack = []
        redoStack = []
        tool = .pointer
        refresh()
        onChange?()
    }

    // Mouse (forwarded from the overlay)

    func mouseDownAt(_ p: NSPoint, event: NSEvent) {
        switch tool {
        case .pointer:
            guard imageRect.contains(p), let url = fileProvider?() else { return }
            startDrag(url, at: p, event: event)
        case .crop:
            guard let r = pendingCrop else { return }
            if event.clickCount == 2, viewRect(r).contains(p) { applyCrop(); return }
            let pp = clamp(pixelPoint(p))
            let tol = 10 / max(k, 0.0001)
            let inY = pp.y > r.minY - tol && pp.y < r.maxY + tol
            let inX = pp.x > r.minX - tol && pp.x < r.maxX + tol
            var e: Edges = []
            if inY && abs(pp.x - r.minX) < tol { e.insert(.left) }
            if inY && abs(pp.x - r.maxX) < tol { e.insert(.right) }
            if inX && abs(pp.y - r.minY) < tol { e.insert(.top) }
            if inX && abs(pp.y - r.maxY) < tol { e.insert(.bottom) }
            if !e.isEmpty {
                cropDrag = .resize(e, start: r)
            } else if r.contains(pp) {
                cropDrag = .move(offset: CGPoint(x: pp.x - r.minX, y: pp.y - r.minY), start: r)
            } else {
                cropDrag = .create(pp, previous: r)
                pendingCrop = CGRect(origin: pp, size: .zero)
            }
            overlay.needsDisplay = true
        case .marker, .highlighter:
            guard imageRect.insetBy(dx: -30, dy: -30).contains(p) else { return }
            let hl = tool == .highlighter
            let widths = hl ? Self.highlighterWidths : Self.markerWidths
            let ci = colorIndex[tool] ?? 0, si = sizeIndex[tool] ?? 1
            live = Stroke(points: [pixelPoint(p)], color: Self.palette[ci].color,
                          width: widths[min(si, widths.count - 1)] * scale, highlighter: hl)
            updateLiveLayer()
        }
    }

    func mouseDraggedAt(_ p: NSPoint, event: NSEvent) {
        switch tool {
        case .pointer:
            break
        case .crop:
            guard let d = cropDrag else { return }
            let pp = clamp(pixelPoint(p))
            let minS: CGFloat = 8
            var r: CGRect
            switch d {
            case .create(let o, previous: _):
                r = CGRect(x: min(o.x, pp.x), y: min(o.y, pp.y), width: abs(pp.x - o.x), height: abs(pp.y - o.y))
            case .move(offset: let off, start: let s):
                let x = min(max(pp.x - off.x, 0), full.width - s.width)
                let y = min(max(pp.y - off.y, 0), full.height - s.height)
                r = CGRect(x: x, y: y, width: s.width, height: s.height)
            case .resize(let e, start: let s):
                var minX = s.minX, maxX = s.maxX, minY = s.minY, maxY = s.maxY
                if e.contains(.left) { minX = min(pp.x, maxX - minS) }
                if e.contains(.right) { maxX = max(pp.x, minX + minS) }
                if e.contains(.top) { minY = min(pp.y, maxY - minS) }
                if e.contains(.bottom) { maxY = max(pp.y, minY + minS) }
                r = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            }
            pendingCrop = r.integral.intersection(full)
            overlay.needsDisplay = true
            onChange?()
        case .marker, .highlighter:
            guard var s = live else { return }
            let pp = pixelPoint(p)
            if event.modifierFlags.contains(.shift) {
                s.points = [s.points[0], pp]                       // straight line
            } else if let last = s.points.last, hypot(pp.x - last.x, pp.y - last.y) * k < 1 {
                return
            } else {
                s.points.append(pp)
            }
            live = s
            updateLiveLayer()
        }
    }

    func mouseUpAt(_ p: NSPoint, event: NSEvent) {
        switch tool {
        case .pointer:
            break
        case .crop:
            if case .create(_, previous: let prev)? = cropDrag, let r = pendingCrop, r.width < 4 || r.height < 4 {
                pendingCrop = prev
            }
            cropDrag = nil
            overlay.needsDisplay = true
            onChange?()
        case .marker, .highlighter:
            guard let s = live else { return }
            live = nil
            strokes.append(s)
            push(.stroke(s))
            refresh()
            onChange?()
        }
    }

    func addCursorRects(to v: NSView) {
        v.addCursorRect(imageRect, cursor: tool == .pointer ? .openHand : .crosshair)
    }

    // Crop overlay

    func drawOverlay() {
        guard let pc = pendingCrop else { return }
        let ir = imageRect
        let vr = viewRect(pc)

        let dim = NSBezierPath(rect: ir)
        dim.appendRect(vr)
        dim.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.55).setFill()
        dim.fill()

        if vr.width > 30 && vr.height > 30 {
            let g = NSBezierPath()
            for i in 1...2 {
                let f = CGFloat(i) / 3
                g.move(to: NSPoint(x: vr.minX + vr.width * f, y: vr.minY))
                g.line(to: NSPoint(x: vr.minX + vr.width * f, y: vr.maxY))
                g.move(to: NSPoint(x: vr.minX, y: vr.minY + vr.height * f))
                g.line(to: NSPoint(x: vr.maxX, y: vr.minY + vr.height * f))
            }
            g.lineWidth = 0.5
            NSColor.white.withAlphaComponent(0.4).setStroke()
            g.stroke()
        }

        let border = NSBezierPath(rect: vr.insetBy(dx: 0.5, dy: 0.5))
        border.lineWidth = 1
        NSColor.white.setStroke()
        border.stroke()

        // Corner brackets
        let L = max(min(20, vr.width / 3, vr.height / 3), 6)
        let t: CGFloat = 4
        let corners: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
            (vr.minX, vr.minY, 1, 1), (vr.maxX, vr.minY, -1, 1), (vr.minX, vr.maxY, 1, -1), (vr.maxX, vr.maxY, -1, -1),
        ]
        let br = NSBezierPath()
        br.lineWidth = t
        br.lineCapStyle = .round
        br.lineJoinStyle = .round
        for (x, y, dx, dy) in corners {
            br.move(to: NSPoint(x: x + dx * L, y: y + dy * t / 2))
            br.line(to: NSPoint(x: x + dx * t / 2, y: y + dy * t / 2))
            br.line(to: NSPoint(x: x + dx * t / 2, y: y + dy * L))
        }
        NSGraphicsContext.saveGraphicsState()
        let sh = NSShadow()
        sh.shadowColor = NSColor.black.withAlphaComponent(0.5)
        sh.shadowBlurRadius = 3
        sh.shadowOffset = .zero
        sh.set()
        NSColor.white.setStroke()
        br.stroke()
        NSGraphicsContext.restoreGraphicsState()

        drawCanvasPill("\(Int(pc.width)) × \(Int(pc.height))", centerX: vr.midX, y: vr.maxY + 8, in: bounds)
        drawCanvasPill("Drag to adjust   ·   ⏎ or double-click to apply   ·   Esc to cancel",
                       centerX: bounds.midX, y: bounds.minY + 6, in: bounds, size: 11.5)
    }

    // Output

    func renderedImage() -> CGImage {
        let r = cropRect.integral.intersection(full)
        guard let cropped = base.cropping(to: r) else { return base }
        if strokes.isEmpty { return cropped }
        let w = Int(r.width), h = Int(r.height)
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: base.colorSpace ?? srgb, bitmapInfo: info)
                ?? CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                             space: srgb, bitmapInfo: info) else { return cropped }
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: w, height: h))
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        ctx.translateBy(x: -r.minX, y: -r.minY)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        for s in strokes {
            ctx.addPath(s.path)
            ctx.setStrokeColor(s.strokeColor)
            ctx.setLineWidth(s.width)
            ctx.strokePath()
        }
        return ctx.makeImage() ?? cropped
    }

    func renderedGrab() -> Grab { Grab(image: renderedImage(), scale: scale) }

    // Drag to share

    private func startDrag(_ url: URL, at p: NSPoint, event: NSEvent) {
        let r = imageRect
        let thumb = NSImage(cgImage: renderedImage(), size: r.size)
        let f = min(1, 200 / max(r.width, r.height, 1))
        let sz = NSSize(width: r.width * f, height: r.height * f)
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        item.setDraggingFrame(NSRect(x: p.x - sz.width / 2, y: p.y - sz.height / 2, width: sz.width, height: sz.height),
                              contents: thumb)
        overlay.beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
}

final class PreviewPanel: NSPanel {
    var keyHandler: ((NSEvent) -> Bool)?
    override var canBecomeKey: Bool { true }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if keyHandler?(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }
    override func keyDown(with event: NSEvent) {
        if keyHandler?(event) != true { super.keyDown(with: event) }
    }
    override func cancelOperation(_ sender: Any?) {}   // Esc is handled by keyHandler
}

@MainActor
final class PreviewController: NSObject, NSWindowDelegate, NSToolbarDelegate {
    var onCopy: ((Grab) -> Void)?
    var onSave: ((Grab) -> Void)?
    var onSaveAs: ((Grab) -> Bool)?
    var onClosed: (() -> Void)?
    let panel: PreviewPanel
    private let preferred: Destination
    private let canvas: EditorCanvas
    private var dragURL: URL?
    private let sizeLabel = NSTextField(labelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "")
    private let toolControl = NSSegmentedControl()
    private let colorControl = NSSegmentedControl()
    private let sizeControl = NSSegmentedControl()
    private let historyControl = NSSegmentedControl()

    private static let toolsID = NSToolbarItem.Identifier("tools")
    private static let colorsID = NSToolbarItem.Identifier("colors")
    private static let sizesID = NSToolbarItem.Identifier("sizes")
    private static let historyID = NSToolbarItem.Identifier("history")

    init(grab: Grab, preferred: Destination) {
        self.preferred = preferred
        let ptSize = NSSize(width: CGFloat(grab.image.width) / grab.scale,
                            height: CGFloat(grab.image.height) / grab.scale)
        let vf = Capturer.screenUnderMouse()?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let barH: CGFloat = 64, padV: CGFloat = 44, padH: CGFloat = 56, toolbarH: CGFloat = 52
        let fit = min(1, (vf.width * 0.75 - padH) / max(ptSize.width, 1),
                      (vf.height * 0.78 - toolbarH - barH - padV) / max(ptSize.height, 1))
        let contentW = max(ptSize.width * fit + padH, 760)
        let contentH = max(ptSize.height * fit + padV, 220) + barH
        let rect = NSRect(x: vf.midX - contentW / 2, y: vf.midY - (contentH + toolbarH) / 2,
                          width: contentW, height: contentH)
        panel = PreviewPanel(contentRect: rect, styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        canvas = EditorCanvas(frame: NSRect(x: 0, y: barH, width: contentW, height: contentH - barH),
                              image: grab.image, scale: grab.scale)
        super.init()

        panel.title = "Screen Grab"
        panel.titleVisibility = .hidden
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .documentWindow
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.contentMinSize = NSSize(width: 760, height: 300)
        panel.delegate = self
        panel.keyHandler = { [weak self] e in self?.handleKey(e) ?? false }

        setUpControls()
        let tb = NSToolbar(identifier: "ScreenGrabPreview")
        tb.delegate = self
        tb.displayMode = .iconOnly
        tb.allowsUserCustomization = false
        panel.toolbar = tb
        panel.toolbarStyle = .unified

        let root = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: contentW, height: contentH))
        root.material = .underWindowBackground
        root.blendingMode = .behindWindow
        root.state = .active

        canvas.autoresizingMask = [.width, .height]
        canvas.onChange = { [weak self] in self?.updateUI() }
        canvas.fileProvider = { [weak self] in self?.dragFileURL() }
        root.addSubview(canvas)

        // Bottom bar
        let bar = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: contentW, height: barH))
        bar.material = .titlebar
        bar.blendingMode = .withinWindow
        bar.state = .active
        bar.autoresizingMask = [.width]
        let line = NSBox(frame: NSRect(x: 0, y: barH - 1, width: contentW, height: 1))
        line.boxType = .separator
        line.autoresizingMask = [.width, .minYMargin]
        bar.addSubview(line)

        let icon = NSImageView(image: NSImage(systemSymbolName: "photo.on.rectangle.angled", accessibilityDescription: nil)
                               ?? NSImage())
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 20, weight: .regular)
        icon.contentTintColor = .secondaryLabelColor
        icon.frame = NSRect(x: 18, y: (barH - 26) / 2, width: 28, height: 26)
        sizeLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        sizeLabel.frame = NSRect(x: 54, y: barH / 2, width: 240, height: 18)
        hintLabel.font = .systemFont(ofSize: 11)
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.lineBreakMode = .byTruncatingTail
        hintLabel.frame = NSRect(x: 54, y: barH / 2 - 17, width: 240, height: 15)
        for v in [icon, sizeLabel, hintLabel] as [NSView] { v.autoresizingMask = [.maxXMargin]; bar.addSubview(v) }

        func button(_ title: String, symbol: String?, tip: String, _ sel: Selector) -> NSButton {
            let b = NSButton(title: title, target: self, action: sel)
            b.bezelStyle = .push
            b.controlSize = .large
            if let symbol, let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
                b.image = img
                b.imagePosition = .imageLeading
                b.imageHugsTitle = true
            }
            b.toolTip = tip
            b.sizeToFit()
            b.frame.size.width = max(b.frame.width + 8, 92)
            b.autoresizingMask = [.minXMargin]
            return b
        }
        let close = button("Discard", symbol: "trash", tip: "Discard this grab", #selector(closeAction))
        let saveAs = button("Save As…", symbol: nil, tip: "Choose where to save (⇧⌘S)", #selector(saveAsAction))
        let save = button("Save", symbol: "square.and.arrow.down",
                          tip: "Save to \(Settings.saveFolder.lastPathComponent) (⌘S)", #selector(saveAction))
        let copy = button("Copy", symbol: "doc.on.doc", tip: "Copy to clipboard (⌘C)", #selector(copyAction))
        (preferred == .clipboard ? copy : save).keyEquivalent = "\r"
        var x = contentW - 18
        for b in [copy, save, saveAs, close] {
            x -= b.frame.width
            b.frame.origin = NSPoint(x: x, y: ((barH - b.frame.height) / 2).rounded())
            bar.addSubview(b)
            x -= 8
        }
        root.addSubview(bar)
        panel.contentView = root
        updateUI()
    }

    // Toolbar

    private static func dot(_ color: NSColor?, diameter: CGFloat, box: CGFloat = 16) -> NSImage {
        let img = NSImage(size: NSSize(width: box, height: box), flipped: false) { _ in
            let r = NSRect(x: (box - diameter) / 2, y: (box - diameter) / 2, width: diameter, height: diameter)
            (color ?? .black).setFill()
            NSBezierPath(ovalIn: r).fill()
            if color != nil {
                let ring = NSBezierPath(ovalIn: r.insetBy(dx: 0.5, dy: 0.5))
                ring.lineWidth = 1
                NSColor.black.withAlphaComponent(0.25).setStroke()
                ring.stroke()
            }
            return true
        }
        img.isTemplate = color == nil
        return img
    }

    private func setUpControls() {
        func sym(_ n: String) -> NSImage { NSImage(systemSymbolName: n, accessibilityDescription: nil) ?? NSImage() }

        let tools: [(String, String)] = [("cursorarrow", "Select — drag the image to share it (V)"),
                                         ("crop", "Crop (C)"),
                                         ("pencil.tip", "Marker (M)"),
                                         ("highlighter", "Highlighter (H)")]
        toolControl.segmentCount = tools.count
        toolControl.trackingMode = .selectOne
        for (i, t) in tools.enumerated() {
            toolControl.setImage(sym(t.0), forSegment: i)
            toolControl.setToolTip(t.1, forSegment: i)
            toolControl.setWidth(36, forSegment: i)
        }
        toolControl.target = self
        toolControl.action = #selector(toolChanged)

        colorControl.segmentCount = EditorCanvas.palette.count
        colorControl.trackingMode = .selectOne
        for (i, c) in EditorCanvas.palette.enumerated() {
            colorControl.setImage(Self.dot(c.color, diameter: 13), forSegment: i)
            colorControl.setToolTip(c.name, forSegment: i)
            colorControl.setWidth(26, forSegment: i)
        }
        colorControl.target = self
        colorControl.action = #selector(colorChanged)

        sizeControl.segmentCount = 3
        sizeControl.trackingMode = .selectOne
        for (i, d) in [CGFloat(4), 7, 11].enumerated() {
            sizeControl.setImage(Self.dot(nil, diameter: d), forSegment: i)
            sizeControl.setToolTip(["Thin", "Medium", "Thick"][i], forSegment: i)
            sizeControl.setWidth(28, forSegment: i)
        }
        sizeControl.target = self
        sizeControl.action = #selector(sizeChanged)

        let hist: [(String, String)] = [("arrow.uturn.backward", "Undo (⌘Z)"), ("arrow.uturn.forward", "Redo (⇧⌘Z)"),
                                        ("arrow.counterclockwise", "Revert to Original")]
        historyControl.segmentCount = hist.count
        historyControl.trackingMode = .momentary
        for (i, h) in hist.enumerated() {
            historyControl.setImage(sym(h.0), forSegment: i)
            historyControl.setToolTip(h.1, forSegment: i)
            historyControl.setWidth(34, forSegment: i)
        }
        historyControl.target = self
        historyControl.action = #selector(historyClicked)
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Self.toolsID, .space, Self.colorsID, .space, Self.sizesID, .flexibleSpace, Self.historyID]
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        switch itemIdentifier {
        case Self.toolsID: item.view = toolControl; item.label = "Tools"
        case Self.colorsID: item.view = colorControl; item.label = "Colour"
        case Self.sizesID: item.view = sizeControl; item.label = "Size"
        case Self.historyID: item.view = historyControl; item.label = "History"
        default: return nil
        }
        return item
    }

    @objc private func toolChanged() { canvas.setTool(EditTool(rawValue: toolControl.selectedSegment) ?? .pointer) }
    @objc private func colorChanged() {
        if canvas.tool == .marker || canvas.tool == .highlighter { canvas.colorIndex[canvas.tool] = colorControl.selectedSegment }
    }
    @objc private func sizeChanged() {
        if canvas.tool == .marker || canvas.tool == .highlighter { canvas.sizeIndex[canvas.tool] = sizeControl.selectedSegment }
    }
    @objc private func historyClicked() {
        switch historyControl.selectedSegment {
        case 0: canvas.undo()
        case 1: canvas.redo()
        default: canvas.revert()
        }
    }

    private func updateUI() {
        let s = canvas.outputSize
        sizeLabel.stringValue = "\(Int(s.width)) × \(Int(s.height)) px" + (canvas.isEdited ? "  ·  Edited" : "")
        switch canvas.tool {
        case .pointer: hintLabel.stringValue = "Drag the image to share it"
        case .crop: hintLabel.stringValue = "⏎ to apply the crop  ·  Esc to cancel"
        case .marker, .highlighter: hintLabel.stringValue = "Hold ⇧ to draw a straight line"
        }
        toolControl.selectedSegment = canvas.tool.rawValue
        let drawing = canvas.tool == .marker || canvas.tool == .highlighter
        colorControl.isEnabled = drawing
        sizeControl.isEnabled = drawing
        if drawing {
            colorControl.selectedSegment = canvas.colorIndex[canvas.tool] ?? 0
            sizeControl.selectedSegment = canvas.sizeIndex[canvas.tool] ?? 1
        } else {
            colorControl.selectedSegment = -1
            sizeControl.selectedSegment = -1
        }
        historyControl.setEnabled(canvas.canUndo || canvas.isCropping, forSegment: 0)
        historyControl.setEnabled(canvas.canRedo && !canvas.isCropping, forSegment: 1)
        historyControl.setEnabled(canvas.isEdited || canvas.isCropping, forSegment: 2)
        dragURL = nil
    }

    func show() {
        let p = panel
        p.alphaValue = 0
        p.orderFrontRegardless()
        p.makeKey()
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.16
            p.animator().alphaValue = 1
        }, completionHandler: nil)
    }

    // Keyboard

    private func handleKey(_ e: NSEvent) -> Bool {
        let mods = e.modifierFlags.intersection([.command, .shift, .option, .control])
        let ch = e.charactersIgnoringModifiers?.lowercased() ?? ""
        let code = Int(e.keyCode)
        let isReturn = code == kVK_Return || code == kVK_ANSI_KeypadEnter

        if canvas.isCropping && mods.isEmpty {
            if isReturn { canvas.applyCrop(); return true }
            if code == kVK_Escape { canvas.cancelCrop(); return true }
        }
        if mods.isEmpty && isReturn {
            if preferred == .clipboard { copyAction() } else { saveAction() }
            return true
        }
        if mods.isEmpty && code == kVK_Escape {
            if canvas.tool != .pointer { canvas.setTool(.pointer) } else { closeAction() }
            return true
        }
        if mods == [.command] && ch == "z" { canvas.undo(); return true }
        if mods == [.command, .shift] && ch == "z" { canvas.redo(); return true }
        if mods == [.command] && ch == "c" { copyAction(); return true }
        if mods == [.command] && ch == "s" { saveAction(); return true }
        if mods == [.command, .shift] && ch == "s" { saveAsAction(); return true }
        if mods == [.command] && ch == "w" { closeAction(); return true }
        if mods.isEmpty {
            switch ch {
            case "v": canvas.setTool(.pointer); return true
            case "c": canvas.setTool(.crop); return true
            case "m": canvas.setTool(.marker); return true
            case "h": canvas.setTool(.highlighter); return true
            default: break
            }
        }
        return false
    }

    // Actions

    private func finalGrab() -> Grab {
        if canvas.isCropping { canvas.applyCrop() }
        return canvas.renderedGrab()
    }

    @objc private func copyAction() { onCopy?(finalGrab()); panel.close() }
    @objc private func saveAction() { onSave?(finalGrab()); panel.close() }
    @objc private func saveAsAction() { if onSaveAs?(finalGrab()) == true { panel.close() } }
    @objc private func closeAction() { panel.close() }

    func windowWillClose(_ notification: Notification) { onClosed?() }

    private func dragFileURL() -> URL? {
        if let dragURL { return dragURL }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ScreenGrab", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = Settings.format
        let url = Output.uniqueURL(in: dir, base: Output.baseName(), ext: f.ext)
        do {
            try Output.write(canvas.renderedGrab(), to: url, format: f)
            dragURL = url
            return url
        } catch {
            return nil
        }
    }
}

// MARK: - Menu items with closures and SF Symbols

final class ActionItem: NSMenuItem {
    private let handler: () -> Void
    init(_ title: String, symbol: String? = nil, key: String = "", mods: NSEvent.ModifierFlags = [],
         on: Bool? = nil, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: key)
        target = self
        keyEquivalentModifierMask = mods
        if let symbol { image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        if let on { state = on ? .on : .off }
    }
    required init(coder: NSCoder) { fatalError("not used") }
    @objc private func fire() { handler() }
}

@MainActor
func submenuItem(_ title: String, symbol: String, _ items: [NSMenuItem]) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    let m = NSMenu()
    m.autoenablesItems = false
    for i in items { m.addItem(i) }
    item.submenu = m
    return item
}

// MARK: - App

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var session: SelectionSession?
    private var busy = false
    private var countdown: Task<Void, Never>?
    private var lastSaved: URL?
    private var previews: [PreviewController] = []
    private var mainMenu: NSMenu!
    private var recorderBox: AnyObject?          // ScreenRecorder (macOS 15+)
    private var recordingStarting = false
    private var recordStart: Date?
    private var recordBorder: NSPanel?
    private var recordTicker: Task<Void, Never>?

    private var previewWindowIDs: Set<CGWindowID> {
        Set(previews.map { CGWindowID(UInt32(clamping: $0.panel.windowNumber)) })
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            let img = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "ScreenGrab")
            img?.isTemplate = true
            button.image = img
            button.imagePosition = .imageLeading
        }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        statusItem.menu = menu
        mainMenu = menu

        let hk = HotKeyCenter.shared
        hk.register(keyCode: Keys.areaToClipboard.code, modifiers: Keys.modifiers) { [weak self] in self?.grabArea(.clipboard) }
        hk.register(keyCode: Keys.areaToFile.code, modifiers: Keys.modifiers) { [weak self] in self?.grabArea(.file) }
        hk.register(keyCode: Keys.fullToFile.code, modifiers: Keys.modifiers) { [weak self] in self?.grabFullScreen(.file) }
        hk.register(keyCode: Keys.recordArea.code, modifiers: Keys.modifiers) { [weak self] in self?.recordArea() }
        hk.register(keyCode: Keys.recordFull.code, modifiers: Keys.modifiers) { [weak self] in self?.recordFullScreen() }

        if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
        HUD.show("ScreenGrab is ready", detail: "⌃⇧4 area to clipboard  ·  ⌃⇧5 area to file  ·  ⌃⇧3 full screen",
                 symbol: "camera.viewfinder", tint: .controlAccentColor, duration: 4)
    }

    /// Opening the app again (double-click in Finder) pops its menu open so it's obvious it's there.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        HUD.show("ScreenGrab is running", detail: "Click the viewfinder icon in the menu bar",
                 symbol: "camera.viewfinder", tint: .controlAccentColor)
        statusItem.button?.performClick(nil)
        return false
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let mods = Keys.menuModifiers

        menu.addItem(.sectionHeader(title: "Capture"))
        menu.addItem(ActionItem("Grab Area to Clipboard", symbol: "rectangle.dashed",
                                key: Keys.areaToClipboard.char, mods: mods) { [weak self] in
            self?.afterMenuCloses { $0.grabArea(.clipboard) } })
        menu.addItem(ActionItem("Grab Area to File", symbol: "rectangle.dashed.badge.record",
                                key: Keys.areaToFile.char, mods: mods) { [weak self] in
            self?.afterMenuCloses { $0.grabArea(.file) } })
        menu.addItem(ActionItem("Grab Full Screen to File", symbol: "display",
                                key: Keys.fullToFile.char, mods: mods) { [weak self] in
            self?.afterMenuCloses { $0.grabFullScreen(.file) } })
        menu.addItem(ActionItem("Grab Full Screen to Clipboard", symbol: "display") { [weak self] in
            self?.afterMenuCloses { $0.grabFullScreen(.clipboard) } })

        var delayedItems: [NSMenuItem] = [
            ActionItem("Area to Clipboard", symbol: "rectangle.dashed") { [weak self] in self?.delayed { $0.grabArea(.clipboard) } },
            ActionItem("Area to File", symbol: "rectangle.dashed.badge.record") { [weak self] in self?.delayed { $0.grabArea(.file) } },
            ActionItem("Full Screen to File", symbol: "display") { [weak self] in self?.delayed { $0.grabFullScreen(.file) } },
            ActionItem("Full Screen to Clipboard", symbol: "display") { [weak self] in self?.delayed { $0.grabFullScreen(.clipboard) } },
            .separator(),
        ]
        for s in [3, 5, 10] {
            delayedItems.append(ActionItem("\(s)-Second Delay", on: Settings.delay == s) { Settings.delay = s })
        }
        menu.addItem(submenuItem("Delayed Grab (\(Settings.delay)s)", symbol: "timer", delayedItems))
        if countdown != nil {
            menu.addItem(ActionItem("Cancel Countdown", symbol: "xmark.circle") { [weak self] in self?.cancelCountdown() })
        }

        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "Record"))
        menu.addItem(ActionItem("Record Area…", symbol: "record.circle", key: Keys.recordArea.char, mods: mods) { [weak self] in
            self?.afterMenuCloses { $0.recordArea() } })
        menu.addItem(ActionItem("Record Full Screen", symbol: "display",
                                key: Keys.recordFull.char, mods: mods) { [weak self] in
            self?.afterMenuCloses { $0.recordFullScreen() } })
        var recOpts: [NSMenuItem] = VideoFormat.allCases.map { f in
            ActionItem(f.title, on: Settings.videoFormat == f) { Settings.videoFormat = f }
        }
        recOpts.append(.separator())
        for fps in [30, 60] {
            recOpts.append(ActionItem("\(fps) frames per second", on: Settings.recordFPS == fps) { Settings.recordFPS = fps })
        }
        recOpts.append(.separator())
        recOpts.append(ActionItem("Record System Audio", symbol: "speaker.wave.2", on: Settings.recordSystemAudio) {
            Settings.recordSystemAudio.toggle() })
        recOpts.append(ActionItem("Record Microphone", symbol: "mic", on: Settings.recordMicrophone) {
            Settings.recordMicrophone.toggle() })
        recOpts.append(ActionItem("Show Mouse Clicks", symbol: "cursorarrow.click", on: Settings.showClicks) {
            Settings.showClicks.toggle() })
        recOpts.append(ActionItem("3-Second Countdown", symbol: "timer", on: Settings.recordCountdown) {
            Settings.recordCountdown.toggle() })
        recOpts.append(ActionItem("Open Recording When Finished", symbol: "play.rectangle", on: Settings.openRecording) {
            Settings.openRecording.toggle() })
        menu.addItem(submenuItem("Recording Options", symbol: "slider.horizontal.3", recOpts))

        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "Saving"))
        menu.addItem(submenuItem("Format: \(Settings.format.ext.uppercased())", symbol: "photo",
                                 ImageFormat.allCases.map { f in
                                     ActionItem(f.title, on: Settings.format == f) { Settings.format = f }
                                 }))
        menu.addItem(submenuItem("Folder: \(Settings.saveFolder.lastPathComponent)", symbol: "folder", [
            ActionItem("Choose Folder…", symbol: "folder.badge.plus") { [weak self] in self?.chooseFolder() },
            ActionItem("Open in Finder", symbol: "arrow.up.forward.app") {
                let url = Settings.saveFolder
                try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                NSWorkspace.shared.open(url)
            },
        ]))
        let reveal = ActionItem("Show Last Grab in Finder", symbol: "magnifyingglass") { [weak self] in
            if let u = self?.lastSaved { NSWorkspace.shared.activateFileViewerSelecting([u]) }
        }
        reveal.isEnabled = lastSaved != nil
        menu.addItem(reveal)

        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "Options"))
        menu.addItem(ActionItem("Preview After Selecting", symbol: "eye", on: Settings.showPreview) { Settings.showPreview.toggle() })
        menu.addItem(ActionItem("Ask Where to Save", symbol: "questionmark.folder", on: Settings.askWhereToSave) { Settings.askWhereToSave.toggle() })
        menu.addItem(ActionItem("Also Copy When Saving", symbol: "doc.on.clipboard", on: Settings.copyWhenSaving) { Settings.copyWhenSaving.toggle() })
        menu.addItem(ActionItem("Include Mouse Pointer", symbol: "cursorarrow", on: Settings.showCursor) { Settings.showCursor.toggle() })
        menu.addItem(ActionItem("Magnifier While Selecting", symbol: "plus.magnifyingglass", on: Settings.showLoupe) { Settings.showLoupe.toggle() })
        menu.addItem(ActionItem("Play Sound", symbol: "speaker.wave.2", on: Settings.playSound) { Settings.playSound.toggle() })
        let loginOn = SMAppService.mainApp.status == .enabled
        menu.addItem(ActionItem("Open at Login", symbol: "power", on: loginOn) {
            do {
                if loginOn { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
            } catch { NSSound.beep() }
        })

        menu.addItem(.separator())
        menu.addItem(ActionItem("About ScreenGrab", symbol: "info.circle") {
            NSApp.activate()
            NSApp.orderFrontStandardAboutPanel(options: [
                .credits: NSAttributedString(string: "High-resolution screen grabs that never disturb what's on screen.",
                                             attributes: [.font: NSFont.systemFont(ofSize: 11),
                                                          .foregroundColor: NSColor.secondaryLabelColor]),
            ])
        })
        menu.addItem(ActionItem("Quit ScreenGrab", symbol: "xmark.rectangle", key: "q", mods: [.command]) { NSApp.terminate(nil) })
    }

    /// When triggered from our own menu, wait for it to fade so it isn't in the shot.
    private func afterMenuCloses(_ action: @escaping (AppDelegate) -> Void) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self else { return }
            action(self)
        }
    }

    private func delayed(_ action: @escaping (AppDelegate) -> Void) {
        guard countdown == nil else { return }
        countdown = Task { @MainActor [weak self] in
            guard let self else { return }
            for i in stride(from: Settings.delay, through: 1, by: -1) {
                self.statusItem.button?.title = " \(i)"
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
            }
            self.statusItem.button?.title = ""
            try? await Task.sleep(for: .milliseconds(150))
            self.countdown = nil
            if Task.isCancelled { return }
            action(self)
        }
    }

    private func cancelCountdown() {
        countdown?.cancel()
        countdown = nil
        statusItem.button?.title = ""
    }

    // MARK: Recording

    private var isRecording: Bool { recorderBox != nil || recordingStarting }

    @objc private func statusClickedWhileRecording() { stopRecording() }

    private func needsSequoia() -> Bool {
        if #available(macOS 15.0, *) { return false }
        NSApp.activate()
        let a = NSAlert()
        a.messageText = "Screen recording needs macOS 15 (Sequoia) or later"
        a.informativeText = "Screenshots still work on this version of macOS."
        a.runModal()
        return true
    }

    func recordArea() {
        if isRecording { stopRecording(); return }
        guard !needsSequoia(), !busy else { return }
        busy = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if HUD.hideNow() { try? await Task.sleep(for: .milliseconds(60)) }
                let frozen = try await Capturer.capture(NSScreen.screens, excluding: self.previewWindowIDs)
                let s = SelectionSession(frozen: frozen, onFinish: { [weak self] _ in
                    self?.session = nil
                    self?.busy = false
                }, onRecord: { [weak self] screen, rect in
                    guard let self else { return }
                    self.session = nil
                    self.busy = false
                    if #available(macOS 15.0, *) { self.beginRecording(screen: screen, rect: rect) }
                })
                self.session = s
                s.show()
            } catch {
                self.busy = false
                self.showCaptureError(error)
            }
        }
    }

    func recordFullScreen() {
        if isRecording { stopRecording(); return }
        guard !needsSequoia(), let screen = Capturer.screenUnderMouse() else { return }
        if #available(macOS 15.0, *) { beginRecording(screen: screen, rect: nil) }
    }

    @available(macOS 15.0, *)
    private func beginRecording(screen: NSScreen, rect: NSRect?) {
        guard !isRecording else { return }
        recordingStarting = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = HUD.hideNow()
            if Settings.recordCountdown { await Countdown.run(on: screen) }
            var border: NSPanel?
            if let rect {
                let b = makeRecordingBorder(screen: screen, rect: rect)
                b.orderFrontRegardless()
                border = b
                try? await Task.sleep(for: .milliseconds(60))
            }
            let folder = Settings.saveFolder
            let fmt = Settings.videoFormat
            let rec = ScreenRecorder()
            rec.onUnexpectedStop = { [weak self] _ in self?.stopRecording() }
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let url = Output.uniqueURL(in: folder, base: Output.baseName(prefix: "Screen Recording"), ext: fmt.ext)
                // Selection rect (bottom-left origin) → display points with a top-left origin.
                let src = rect.map { CGRect(x: $0.minX, y: screen.frame.height - $0.maxY, width: $0.width, height: $0.height) }
                var exclude = self.previewWindowIDs
                if let border { exclude.insert(CGWindowID(UInt32(clamping: border.windowNumber))) }
                try await rec.start(screen: screen, sourceRect: src, excluding: exclude, to: url)
                self.recorderBox = rec
                self.recordBorder = border
                self.recordStart = Date()
                self.recordingStarting = false
                self.enterRecordingUI()
                if Settings.playSound { NSSound(named: "Tink")?.play() }
            } catch {
                self.recordingStarting = false
                border?.orderOut(nil)
                self.showError("Couldn't start recording", error)
            }
        }
    }

    func stopRecording() {
        guard #available(macOS 15.0, *), let rec = recorderBox as? ScreenRecorder else { return }
        recorderBox = nil
        let started = recordStart ?? Date()
        exitRecordingUI()
        Task { @MainActor [weak self] in
            let url = await rec.stop()
            guard let self else { return }
            if let err = rec.failure, url.map({ !FileManager.default.fileExists(atPath: $0.path) }) ?? true {
                self.showError("The recording couldn't be saved", err)
                return
            }
            guard let url, FileManager.default.fileExists(atPath: url.path) else { return }
            self.lastSaved = url
            let secs = max(0, Int(Date().timeIntervalSince(started)))
            let thumb = await Self.thumbnail(for: url)
            Output.playShutter()
            HUD.show("Recording Saved", detail: "\(url.lastPathComponent)  ·  \(String(format: "%d:%02d", secs / 60, secs % 60))",
                     symbol: "video.fill", tint: .systemRed, thumbnail: thumb, duration: 3)
            if Settings.openRecording { NSWorkspace.shared.open(url) }
        }
    }

    private static func thumbnail(for url: URL) async -> CGImage? {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 400, height: 400)
        return try? await gen.image(at: CMTime(seconds: 0.3, preferredTimescale: 600)).image
    }

    private func enterRecordingUI() {
        guard let button = statusItem.button else { return }
        statusItem.menu = nil                         // a click now stops the recording
        button.target = self
        button.action = #selector(statusClickedWhileRecording)
        button.image = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "Stop recording")
        button.contentTintColor = .systemRed
        button.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        button.toolTip = "Click to stop recording (⌃⇧6 or ⌃⇧7)"
        recordTicker?.cancel()
        recordTicker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, let start = self.recordStart else { return }
                let s = Int(Date().timeIntervalSince(start))
                self.statusItem.button?.title = String(format: " %d:%02d", s / 60, s % 60)
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func exitRecordingUI() {
        recordTicker?.cancel()
        recordTicker = nil
        recordBorder?.orderOut(nil)
        recordBorder = nil
        recordStart = nil
        guard let button = statusItem.button else { return }
        button.title = ""
        button.contentTintColor = nil
        button.action = nil
        button.target = nil
        button.toolTip = nil
        let img = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "ScreenGrab")
        img?.isTemplate = true
        button.image = img
        statusItem.menu = mainMenu
    }

    // MARK: Grabbing

    func grabArea(_ dest: Destination) {
        guard !busy else { return }
        busy = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if HUD.hideNow() { try? await Task.sleep(for: .milliseconds(60)) }
                let frozen = try await Capturer.capture(NSScreen.screens, excluding: self.previewWindowIDs)    // ← freeze first
                let s = SelectionSession(frozen: frozen) { [weak self] grab in
                    guard let self = self else { return }
                    self.session = nil
                    self.busy = false
                    guard let grab else { return }
                    if Settings.showPreview { self.showPreview(grab, preferred: dest) } else { self.deliver(grab, to: dest) }
                }
                self.session = s
                s.show()                                                     // ← then show overlay
            } catch {
                self.busy = false
                self.showCaptureError(error)
            }
        }
    }

    func grabFullScreen(_ dest: Destination) {
        guard !busy, let screen = Capturer.screenUnderMouse() else { return }
        busy = true
        Task { @MainActor in
            defer { self.busy = false }
            do {
                if HUD.hideNow() { try? await Task.sleep(for: .milliseconds(60)) }
                guard let f = try await Capturer.capture([screen], excluding: self.previewWindowIDs).first else { return }
                self.deliver(Grab(image: f.image, scale: f.scale), to: dest)
            } catch {
                self.showCaptureError(error)
            }
        }
    }

    private func showPreview(_ g: Grab, preferred: Destination) {
        let pc = PreviewController(grab: g, preferred: preferred)
        pc.onCopy = { [weak self] edited in self?.deliver(edited, to: .clipboard) }
        pc.onSave = { [weak self] edited in self?.deliver(edited, to: .file) }
        pc.onSaveAs = { [weak self] edited in self?.saveWithPanel(edited) ?? false }
        let id = ObjectIdentifier(pc)
        pc.onClosed = { [weak self] in
            Task { @MainActor [weak self] in self?.previews.removeAll { ObjectIdentifier($0) == id } }
        }
        previews.append(pc)
        pc.show()
    }

    private func deliver(_ g: Grab, to dest: Destination) {
        switch dest {
        case .clipboard:
            Output.copy(g)
            Output.playShutter()
            HUD.show("Copied to Clipboard", detail: g.sizeText, thumbnail: g.image)
        case .file:
            if Settings.copyWhenSaving { Output.copy(g) }
            if Settings.askWhereToSave {
                saveWithPanel(g)
            } else {
                let folder = Settings.saveFolder
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let f = Settings.format
                    let url = Output.uniqueURL(in: folder, base: Output.baseName(), ext: f.ext)
                    try Output.write(g, to: url, format: f)
                    savedOK(url, g)
                } catch {
                    showError("Couldn't save the screen grab", error)
                }
            }
        }
    }

    @discardableResult
    private func saveWithPanel(_ g: Grab) -> Bool {
        NSApp.activate()
        let panel = NSSavePanel()
        let f = Settings.format
        panel.allowedContentTypes = [f.utType]
        panel.nameFieldStringValue = "\(Output.baseName()).\(f.ext)"
        panel.directoryURL = Settings.saveFolder
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        do {
            try Output.write(g, to: url, format: f)
            savedOK(url, g)
            return true
        } catch {
            showError("Couldn't save the screen grab", error)
            return false
        }
    }

    private func savedOK(_ url: URL, _ g: Grab) {
        lastSaved = url
        Output.playShutter()
        HUD.show("Saved to \(url.deletingLastPathComponent().lastPathComponent)", detail: "\(url.lastPathComponent)  ·  \(g.sizeText)",
                 thumbnail: g.image)
    }

    private func chooseFolder() {
        NSApp.activate()
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.allowsMultipleSelection = false
        p.prompt = "Use This Folder"
        p.directoryURL = Settings.saveFolder
        if p.runModal() == .OK, let url = p.url { Settings.saveFolder = url }
    }

    // MARK: Errors

    private func showCaptureError(_ error: Error) {
        NSApp.activate()
        let a = NSAlert()
        a.messageText = "ScreenGrab couldn't capture the screen"
        a.informativeText = """
        Turn ScreenGrab on in System Settings → Privacy & Security → Screen & System Audio Recording, \
        then quit ScreenGrab and open it again.

        (\(error.localizedDescription))
        """
        a.addButton(withTitle: "Open System Settings")
        a.addButton(withTitle: "Cancel")
        if a.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    private func showError(_ title: String, _ error: Error) {
        NSApp.activate()
        let a = NSAlert()
        a.messageText = title
        a.informativeText = error.localizedDescription
        a.runModal()
    }
}

@main
struct ScreenGrabApp {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}
