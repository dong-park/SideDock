import AppKit
import ApplicationServices
import ServiceManagement

struct Item: Equatable {
    enum Kind { case app, file, separator, trash }
    var kind: Kind
    var title = ""
    var url: URL?
    var running = false
    var badge: String?

    var key: String {
        switch kind {
        case .separator: "separator"
        case .trash: "trash"
        default: url?.standardizedFileURL.path ?? title
        }
    }
}

enum Motion {
    static let move = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)

    // 움직이던 중이면 지금 보이는 값에서 이어 간다.
    static func spring(_ layer: CALayer, _ keyPath: String, to value: CGFloat, duration: TimeInterval = 0.2, bounce: CGFloat = 0.25, delay: TimeInterval = 0) {
        let animation = CASpringAnimation(perceptualDuration: duration, bounce: bounce)
        animation.keyPath = keyPath
        animation.fromValue = (layer.presentation() ?? layer).value(forKeyPath: keyPath)
        animation.toValue = value
        animation.duration = animation.settlingDuration
        if delay > 0 {
            animation.beginTime = CACurrentMediaTime() + delay
            animation.fillMode = .backwards
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.setValue(value, forKeyPath: keyPath)
        CATransaction.commit()
        layer.add(animation, forKey: keyPath)
    }
}

// MARK: 진짜 Dock

enum RealDock {
    // 공개 API로는 Dock을 재시작하지 않고 자동 숨김을 바꿀 수 없다.
    private static func symbol<T>(_ name: String, as type: T.Type) -> T? {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), name).map { unsafeBitCast($0, to: type) }
    }
    static var autohide: Bool {
        get { symbol("CoreDockGetAutoHideEnabled", as: (@convention(c) () -> DarwinBoolean).self)?().boolValue ?? false }
        set { symbol("CoreDockSetAutoHideEnabled", as: (@convention(c) (DarwinBoolean) -> Void).self)?(DarwinBoolean(newValue)) }
    }

    static func items() -> [Item] {
        (AXIsProcessTrusted() ? mirrored() : nil) ?? fromPreferences()
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private static func mirrored() -> [Item]? {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return nil }
        let root = AXUIElementCreateApplication(dock.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.5)
        guard let list = (attribute(root, kAXChildrenAttribute) as? [AXUIElement])?.first,
              let children = attribute(list, kAXChildrenAttribute) as? [AXUIElement], !children.isEmpty else { return nil }
        return children.compactMap { child in
            let title = attribute(child, kAXTitleAttribute) as? String ?? ""
            let url = attribute(child, kAXURLAttribute) as? URL
            switch attribute(child, kAXSubroleAttribute) as? String {
            case "AXApplicationDockItem":
                return Item(kind: .app, title: title, url: url,
                            running: attribute(child, "AXIsApplicationRunning") as? Bool ?? false,
                            badge: attribute(child, "AXStatusLabel") as? String)
            case "AXSeparatorDockItem": return Item(kind: .separator)
            case "AXTrashDockItem": return Item(kind: .trash, title: title)
            default: return url.map { Item(kind: .file, title: title, url: $0) }
            }
        }
    }

    private static func fromPreferences() -> [Item] {
        func tiles(_ key: String) -> [(String, URL)] {
            let raw = CFPreferencesCopyAppValue(key as CFString, "com.apple.dock" as CFString) as? [[String: Any]] ?? []
            return raw.compactMap {
                guard let data = $0["tile-data"] as? [String: Any],
                      let file = data["file-data"] as? [String: Any],
                      let string = file["_CFURLString"] as? String, let url = URL(string: string) else { return nil }
                return (data["file-label"] as? String ?? "", url)
            }
        }
        let running = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .sorted { ($0.launchDate ?? .distantPast) < ($1.launchDate ?? .distantPast) }
        let runningPaths = Set(running.compactMap { $0.bundleURL?.standardizedFileURL.path })
        var seen = Set<String>()
        var result: [Item] = []
        func add(_ title: String, _ url: URL) {
            let path = url.standardizedFileURL.path
            guard seen.insert(path).inserted else { return }
            result.append(Item(kind: .app, title: title, url: url, running: runningPaths.contains(path)))
        }
        add("Finder", URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"))
        tiles("persistent-apps").forEach { add($0.0, $0.1) }
        for app in running { if let url = app.bundleURL { add(app.localizedName ?? "", url) } }
        result.append(Item(kind: .separator))
        result += tiles("persistent-others").map { Item(kind: .file, title: $0.0, url: $0.1) }
        result.append(Item(kind: .trash, title: "휴지통"))
        return result
    }
}

// MARK: 이름표

final class NameLabel {
    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    private let glass = NSGlassEffectView()
    private let text = NSTextField(labelWithString: "")
    private var visible = false
    private var pendingHide: DispatchWorkItem?

    init() {
        panel.alphaValue = 0
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.hasShadow = false
        text.font = .systemFont(ofSize: 13)
        let holder = NSView()
        holder.addSubview(text)
        glass.contentView = holder
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        glass.frame = root.bounds.insetBy(dx: App.shadowRoom, dy: App.shadowRoom)
        glass.autoresizingMask = [.width, .height]
        root.addSubview(glass)
        panel.contentView = root
    }

    func show(_ title: String, leftOf rect: NSRect) {
        text.stringValue = title
        text.sizeToFit()
        let size = NSSize(width: text.frame.width + 22, height: text.frame.height + 10)
        text.setFrameOrigin(NSPoint(x: 11, y: 5))
        glass.cornerRadius = size.height / 2
        let origin = NSPoint(x: rect.minX - size.width - 8, y: rect.midY - size.height / 2)
        let frame = NSRect(origin: origin, size: size).insetBy(dx: -App.shadowRoom, dy: -App.shadowRoom)
        pendingHide?.cancel()
        if !visible {
            panel.setFrame(frame.offsetBy(dx: 6, dy: 0), display: true)
            panel.orderFrontRegardless()
        }
        visible = true
        animate(0.12) {
            self.panel.animator().setFrame(frame, display: true)
            self.panel.animator().alphaValue = 1
        }
    }

    // 옆 아이콘으로 옮겨 갈 때 깜빡이지 않게 잠깐 기다린다.
    func hide(after delay: TimeInterval = 0.04) {
        pendingHide?.cancel()
        let work = DispatchWorkItem { [self] in
            visible = false
            animate(0.1) { self.panel.animator().alphaValue = 0 }
        }
        pendingHide = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func animate(_ duration: TimeInterval, _ changes: @escaping () -> Void) {
        NSAnimationContext.runAnimationGroup {
            $0.duration = duration
            $0.timingFunction = Motion.move
            changes()
        }
    }
}

// MARK: 아이콘 한 칸

final class TileView: NSView {
    private(set) var item: Item
    private let icon = CALayer()
    private let badge = CALayer()
    private var image: NSImage?
    private var hovered = false, pressed = false
    private var bouncing = false
    private let inset: CGFloat
    var onHover: (TileView, Bool) -> Void = { _, _ in }
    var onOpen: ((TileView) -> Void)?

    init(item: Item, frame: NSRect, inset: CGFloat = 0.5) {
        self.item = item
        self.inset = inset
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        if item.kind != .separator {
            layer?.addSublayer(icon)
            icon.addSublayer(badge)
            icon.contentsGravity = .resizeAspect
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        }
        setAccessibilityElement(item.kind != .separator)
        setAccessibilityRole(.button)
        loadImage()
        update(item)
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(_ next: Item) {
        let started = next.running && !item.running
        item = next
        setAccessibilityLabel(next.title)
        if started { stopBounce() }
        drawBadge()
        needsDisplay = true
    }

    func loadImage() {
        switch item.kind {
        case .separator: image = nil
        case .trash: image = NSImage(named: TileView.trashIsEmpty ? NSImage.trashEmptyName : NSImage.trashFullName)
        default: image = item.url.map { NSWorkspace.shared.icon(forFile: $0.path) }
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard item.kind != .separator else { return }
        let side = min(bounds.height, bounds.width) - inset * 2
        // 커졌을 때도 또렷하도록 넉넉한 크기로 뽑는다.
        image?.size = NSSize(width: side * 1.2, height: side * 1.2)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        icon.bounds = NSRect(x: 0, y: 0, width: side, height: side)
        icon.position = NSPoint(x: bounds.midX, y: bounds.midY)
        icon.contents = image?.layerContents(forContentsScale: window?.backingScaleFactor ?? 2)
        CATransaction.commit()
        drawBadge()
    }
    override func viewDidChangeBackingProperties() { needsLayout = true }

    // 팔레트 가운데에 뭉쳐 있다가 제자리로 펼쳐진다.
    func unfold(from center: NSPoint, delay: TimeInterval) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        icon.setValue(center.x - frame.midX, forKeyPath: "transform.translation.x")
        icon.setValue(center.y - frame.midY, forKeyPath: "transform.translation.y")
        icon.setValue(0.3, forKeyPath: "transform.scale")
        CATransaction.commit()
        for (keyPath, value) in [("transform.translation.x", 0), ("transform.translation.y", 0), ("transform.scale", 1)] as [(String, CGFloat)] {
            Motion.spring(icon, keyPath, to: value, duration: 0.24, bounce: 0.22, delay: delay)
        }
    }

    func appear() {
        icon.setValue(0.3, forKeyPath: "transform.scale")
        Motion.spring(icon, "transform.scale", to: 1, duration: 0.28)
    }

    // 폴더 목록은 권한이 없으면 못 읽지만, APFS의 링크 수(항목 수 + 2)는 읽힌다.
    static var trashIsEmpty: Bool {
        var info = stat()
        return stat(NSHomeDirectory() + "/.Trash", &info) != 0 || info.st_nlink <= 2
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        if item.kind == .separator {
            NSColor.labelColor.withAlphaComponent(0.3).setFill()
            NSRect(x: 7, y: bounds.midY, width: bounds.width - 14, height: 1).fill()
        } else if item.running && App.showsIndicators {
            NSColor.labelColor.withAlphaComponent(0.7).setFill()
            NSBezierPath(ovalIn: NSRect(x: bounds.maxX - 5, y: bounds.midY - 1.5, width: 3, height: 3)).fill()
        }
    }

    private func drawBadge() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let value = item.badge, !value.isEmpty else { badge.isHidden = true; return }
        // 개수 없이 알림만 있으면 "•"가 온다. 그때는 빨간 점만 그린다.
        let text = NSAttributedString(string: value == "•" ? "" : value, attributes: [
            .font: NSFont.systemFont(ofSize: 9, weight: .semibold), .foregroundColor: NSColor.white])
        let size = text.size()
        let height: CGFloat = 14, width = max(height, size.width + 7)
        let pill = NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
            NSColor.systemRed.setFill()
            NSBezierPath(roundedRect: rect, xRadius: height / 2, yRadius: height / 2).fill()
            text.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
            return true
        }
        badge.contents = pill.layerContents(forContentsScale: window?.backingScaleFactor ?? 2)
        badge.frame = NSRect(x: icon.bounds.maxX + 2 - width, y: icon.bounds.maxY - height + 1, width: width, height: height)
        badge.isHidden = false
    }

    private func settle() {
        Motion.spring(icon, "transform.scale", to: pressed ? 0.88 : hovered ? 1.1 : 1, duration: pressed ? 0.1 : 0.2)
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        settle()
        onHover(self, true)
    }
    override func mouseExited(with event: NSEvent) {
        hovered = false
        settle()
        onHover(self, false)
    }

    private var runningApp: NSRunningApplication? {
        let path = item.url?.standardizedFileURL.path
        return NSWorkspace.shared.runningApplications.first { $0.bundleURL?.standardizedFileURL.path == path }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard item.kind != .separator else { return super.menu(for: event) }
        App.label.hide(after: 0)
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector) { menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self }
        add("열기", #selector(open))
        if item.kind != .trash { add("Finder에서 보기", #selector(reveal)) }
        if item.kind == .app, let app = runningApp {
            menu.addItem(.separator())
            add("가리기", #selector(hideApp))
            if app.bundleIdentifier != "com.apple.finder" { add("종료", #selector(quitApp)) }
        }
        return menu
    }
    @objc private func reveal() { if let url = item.url { NSWorkspace.shared.activateFileViewerSelecting([url]) } }
    @objc private func hideApp() { runningApp?.hide() }
    @objc private func quitApp() { runningApp?.terminate() }

    private func bounce() {
        bouncing = true
        let animation = CAKeyframeAnimation(keyPath: "transform.translation.x")
        animation.values = [0, -App.bounceRoom + 6, 0]
        animation.timingFunctions = [CAMediaTimingFunction(controlPoints: 0.2, 0.7, 0.4, 1), CAMediaTimingFunction(controlPoints: 0.6, 0, 0.8, 0.3)]
        animation.duration = 0.5
        animation.repeatCount = 20
        icon.add(animation, forKey: "transform.translation.x")
    }
    private func stopBounce() {
        guard bouncing else { return }
        bouncing = false
        Motion.spring(icon, "transform.translation.x", to: 0, duration: 0.25, bounce: 0.2)
    }

    override func mouseDown(with event: NSEvent) {
        guard item.kind != .separator else { return }
        pressed = true
        settle()
    }
    override func mouseDragged(with event: NSEvent) {
        let inside = item.kind != .separator && bounds.contains(convert(event.locationInWindow, from: nil))
        if inside != pressed { pressed = inside; settle() }
    }
    override func mouseUp(with event: NSEvent) {
        guard pressed else { return }
        pressed = false
        settle()
        choose()
    }
    private func choose() { if let onOpen { onOpen(self) } else { open() } }
    override func accessibilityPerformPress() -> Bool { choose(); return true }

    @objc func open() {
        switch item.kind {
        case .separator: break
        case .trash: NSWorkspace.shared.open(URL(fileURLWithPath: NSHomeDirectory() + "/.Trash"))
        case .file: if let url = item.url { NSWorkspace.shared.open(url) }
        case .app:
            guard let url = item.url else { return }
            if runningApp == nil { bounce() }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        }
    }
}

// MARK: 커서 팔레트

final class PalettePanel: NSPanel {
    var onCancel: () -> Void = {}
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { onCancel() }
}

// 그림자 자리로 둔 투명한 테두리를 눌러도 바깥을 누른 것처럼 닫는다.
final class PaletteRoot: NSView {
    var onClick: () -> Void = {}
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        if !subviews[0].frame.contains(convert(event.locationInWindow, from: nil)) { onClick() }
    }
}

final class Palette {
    private let panel = PalettePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    private let glass = NSGlassEffectView()
    private let root = PaletteRoot()
    private let cell: CGFloat = 58, padding: CGFloat = 10
    private let shadowRoom = App.shadowRoom
    private(set) var isOpen = false
    var onChoose: (Item) -> Void = { _ in }

    var frame: NSRect { panel.frame.insetBy(dx: shadowRoom, dy: shadowRoom) }

    init() {
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hidesOnDeactivate = false
        panel.onCancel = { [weak self] in self?.close() }
        panel.hasShadow = false
        glass.cornerRadius = 22
        root.onClick = { [weak self] in self?.close() }
        panel.contentView = root
    }

    func open(_ items: [Item], at point: NSPoint) {
        guard !items.isEmpty, let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.screens.first else { return }
        let columns = min(items.count, max(3, Int(ceil(sqrt(Double(items.count) * 1.6)))))
        let rows = (items.count + columns - 1) / columns
        let grid = NSSize(width: CGFloat(columns) * cell, height: CGFloat(rows) * cell)
        let size = NSSize(width: grid.width + padding * 2, height: grid.height + padding * 2)
        let center = NSPoint(x: shadowRoom + size.width / 2, y: shadowRoom + size.height / 2)

        // 커서가 아이콘 묶음 가운데에 오게 하되 화면 밖으로는 나가지 않는다.
        let area = screen.visibleFrame.insetBy(dx: 6, dy: 6)
        let origin = NSPoint(x: min(max(point.x - size.width / 2, area.minX), area.maxX - size.width),
                             y: min(max(point.y - size.height / 2, area.minY), area.maxY - size.height))
        panel.setFrame(NSRect(origin: origin, size: size).insetBy(dx: -shadowRoom, dy: -shadowRoom), display: false)

        root.subviews.forEach { $0.removeFromSuperview() }
        root.addSubview(glass)
        for (index, item) in items.enumerated() {
            let row = index / columns
            let inRow = min(columns, items.count - row * columns)
            let left = center.x - CGFloat(inRow) * cell / 2
            let frame = NSRect(x: left + CGFloat(index % columns) * cell, y: shadowRoom + size.height - padding - CGFloat(row + 1) * cell, width: cell, height: cell)
            let tile = TileView(item: item, frame: frame, inset: 5)
            tile.onOpen = { [weak self] tile in
                self?.close()
                self?.onChoose(tile.item)
            }
            root.addSubview(tile)
            let distance = hypot(frame.midX - center.x, frame.midY - center.y)
            tile.unfold(from: center, delay: distance / 6000)
        }

        isOpen = true
        let bar = NSRect(x: shadowRoom, y: shadowRoom, width: size.width, height: size.height)
        glass.frame = bar.insetBy(dx: size.width * 0.3, dy: size.height * 0.3)
        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        NSAnimationContext.runAnimationGroup {
            $0.duration = 0.18
            $0.timingFunction = Motion.move
            glass.animator().frame = bar
            panel.animator().alphaValue = 1
        }
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        NSAnimationContext.runAnimationGroup({
            $0.duration = 0.1
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, !isOpen else { return }
            panel.orderOut(nil)
        })
    }
}

// MARK: Cmd+클릭

final class ClickTrigger {
    var isEnabled = true
    // true를 돌려주면 클릭을 아래 앱에 넘기지 않는다.
    var onClick: (_ point: NSPoint, _ command: Bool) -> Bool = { _, _ in false }
    private var tap: CFMachPort?
    private var monitor: Any?
    private var swallowUp = false

    // 클릭을 가로채려면 손쉬운 사용 권한이 필요하다. 없으면 지켜보기만 해서 클릭이 아래 앱에도 전달된다.
    func install() {
        if tap == nil, AXIsProcessTrusted() { installTap() }
        if tap != nil {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        } else if monitor == nil {
            monitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                guard let self else { return }
                let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
                _ = onClick(NSEvent.mouseLocation, isEnabled && flags == .command)
            }
        }
    }

    private func installTap() {
        let mask = CGEventMask(1 << CGEventType.leftMouseDown.rawValue | 1 << CGEventType.leftMouseUp.rawValue)
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: { _, type, event, info in
            let trigger = Unmanaged<ClickTrigger>.fromOpaque(info!).takeUnretainedValue()
            return trigger.handle(type, event) ? nil : Unmanaged.passUnretained(event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard let tap else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        case .leftMouseDown:
            let flags = event.flags.intersection([.maskCommand, .maskShift, .maskAlternate, .maskControl])
            swallowUp = onClick(event.unflippedLocation, isEnabled && flags == .maskCommand)
            return swallowUp
        case .leftMouseUp:
            defer { swallowUp = false }
            return swallowUp
        default: return false
        }
    }
}

// MARK: 앱

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    static let showsIndicators =
        CFPreferencesCopyAppValue("show-process-indicators" as CFString, "com.apple.dock" as CFString) as? Bool ?? true

    static let label = NameLabel()
    static let bounceRoom: CGFloat = 22
    // 유리 그림자가 창 테두리에서 각지게 잘리지 않을 만큼 띄운다. 창 그림자까지 켜면 테두리가 겹쳐 거칠어진다.
    static let shadowRoom: CGFloat = 40

    private let barWidth: CGFloat = 50, margin: CGFloat = 5, padding: CGFloat = 4, separatorHeight: CGFloat = 16
    private let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    private let glass = NSGlassEffectView()
    private let content = NSView()
    private let menu = NSMenu()
    private let palette = Palette()
    private let trigger = ClickTrigger()
    private let queue = DispatchQueue(label: "sidedock.refresh", qos: .userInteractive)
    private var items: [Item] = []
    private var tiles: [String: TileView] = [:]
    private var generation = 0
    private var trashWasEmpty = true
    private var originalAutohide = false
    private var signals: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        originalAutohide = RealDock.autohide
        RealDock.autohide = true

        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)))
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hidesOnDeactivate = false
        panel.hasShadow = false
        glass.cornerRadius = 14
        let root = NSView()
        root.addSubview(glass)
        root.addSubview(content)
        panel.contentView = root
        menu.delegate = self
        content.menu = menu

        apply(RealDock.items(), animated: false)
        panel.orderFrontRegardless()

        palette.onChoose = { [weak self] item in self?.tiles[item.key]?.open() }
        trigger.isEnabled = UserDefaults.standard.object(forKey: "paletteOnCommandClick") as? Bool ?? true
        trigger.onClick = { [weak self] point, command in
            guard let self else { return false }
            if palette.isOpen && palette.frame.contains(point) { return false }
            let onBar = panel.convertToScreen(glass.frame).contains(point)
            if command && !onBar {
                palette.open(items.filter { $0.kind == .app }, at: point)
                return true
            }
            palette.close()
            return false
        }
        trigger.install()

        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            self?.refresh()
            self?.trigger.install()
        }
        timer.tolerance = 0.3
        RunLoop.main.add(timer, forMode: .common)
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            apply(items, animated: false)
        }
        // 켜지고 꺼지는 순간 바로 반영한다. 진짜 Dock은 조금 늦게 바뀌므로 한 번 더 본다.
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.refresh()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { self?.refresh() }
            }
        }
        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signals.append(source)
        }
    }

    func applicationWillTerminate(_ notification: Notification) { RealDock.autohide = originalAutohide }

    private func refresh() {
        queue.async { [weak self] in
            let next = RealDock.items(), empty = TileView.trashIsEmpty
            DispatchQueue.main.async {
                guard let self else { return }
                if empty != self.trashWasEmpty {
                    self.trashWasEmpty = empty
                    self.tiles["trash"]?.loadImage()
                }
                if next != self.items { self.apply(next, animated: true) }
            }
        }
    }

    private func apply(_ next: [Item], animated: Bool) {
        guard let screen = NSScreen.screens.first else { return }
        generation += 1
        let current = generation
        items = next

        let separators = CGFloat(next.filter { $0.kind == .separator }.count)
        let count = max(1, CGFloat(next.count) - separators)
        let area = screen.visibleFrame
        let tile = min(37, (area.height - 40 - separators * separatorHeight - padding * 2) / count)
        let height = count * tile + separators * separatorHeight + padding * 2
        // 막대가 줄고 느는 동안 잘리지 않게 창은 둘 중 큰 쪽에 맞춘다.
        let stage = animated ? max(height, panel.frame.height - App.shadowRoom * 2) : height

        func resizePanel(to newHeight: CGFloat) {
            let room = App.shadowRoom
            let shift = (newHeight + room * 2 - panel.frame.height) / 2
            panel.setFrame(NSRect(x: screen.frame.maxX - barWidth - margin - room, y: area.midY - newHeight / 2 - room,
                                  width: barWidth + margin + room, height: newHeight + room * 2), display: false)
            content.frame = NSRect(x: room, y: room, width: barWidth, height: newHeight)
            glass.frame.origin.y += shift
            content.subviews.forEach { $0.frame.origin.y += shift }
        }
        resizePanel(to: stage)

        var seen: [String: Int] = [:]
        var targets: [(TileView, NSRect)] = []
        var kept: [String: TileView] = [:]
        var y = (stage + height) / 2 - padding
        for item in next {
            let h = item.kind == .separator ? separatorHeight : tile
            y -= h
            let frame = NSRect(x: 0, y: y, width: barWidth, height: h)
            let number = seen[item.key, default: 0]
            seen[item.key] = number + 1
            let key = number == 0 ? item.key : "\(item.key)#\(number)"
            if let view = tiles[key] {
                view.update(item)
                kept[key] = view
                targets.append((view, frame))
            } else {
                let view = TileView(item: item, frame: frame)
                view.onHover = { tile, inside in
                    guard inside, let window = tile.window else { return App.label.hide() }
                    App.label.show(tile.item.title, leftOf: window.convertToScreen(tile.convert(tile.bounds, to: nil)))
                }
                content.addSubview(view)
                kept[key] = view
                if animated { view.appear() }
            }
        }
        let removed = tiles.filter { kept[$0.key] == nil }.map(\.value)
        tiles = kept
        let bar = NSRect(x: App.shadowRoom, y: App.shadowRoom + (stage - height) / 2, width: barWidth, height: height)

        guard animated else {
            targets.forEach { $0.0.frame = $0.1 }
            removed.forEach { $0.removeFromSuperview() }
            glass.frame = bar
            return
        }
        if !removed.isEmpty { App.label.hide() }
        NSAnimationContext.runAnimationGroup({
            $0.duration = 0.22
            $0.timingFunction = Motion.move
            targets.filter { $0.0.frame != $0.1 }.forEach { $0.0.animator().frame = $0.1 }
            removed.forEach { $0.animator().alphaValue = 0 }
            if glass.frame != bar { glass.animator().frame = bar }
        }, completionHandler: { [weak self] in
            removed.forEach { $0.removeFromSuperview() }
            guard let self, generation == current, stage != height else { return }
            resizePanel(to: height)
        })
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if !AXIsProcessTrusted() {
            menu.addItem(withTitle: "손쉬운 사용 권한 켜기…", action: #selector(askPermission), keyEquivalent: "").target = self
            menu.addItem(.separator())
        }
        let click = menu.addItem(withTitle: "Cmd+클릭으로 앱 팔레트 열기", action: #selector(togglePalette), keyEquivalent: "")
        click.target = self
        click.state = trigger.isEnabled ? .on : .off
        let login = menu.addItem(withTitle: "로그인할 때 자동 실행", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(.separator())
        menu.addItem(withTitle: "종료하고 원래 Dock으로 돌아가기", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
    }

    @objc private func togglePalette() {
        trigger.isEnabled.toggle()
        UserDefaults.standard.set(trigger.isEnabled, forKey: "paletteOnCommandClick")
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
            if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        } catch {
            NSApp.activate()
            NSAlert(error: error).runModal()
        }
    }

    @objc private func askPermission() {
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
