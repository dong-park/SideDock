import AppKit
import ApplicationServices
import Combine
import ServiceManagement
import SwiftUI

struct Item: Equatable {
    enum Kind { case app, file, separator, trash, more }
    var kind: Kind
    var title = ""
    var url: URL?
    var running = false
    var badge: String?

    var key: String {
        switch kind {
        case .separator: "separator"
        case .trash: "trash"
        case .more: "more"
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

// MARK: 설치된 앱

enum InstalledApps {
    private static let icons = NSCache<NSString, NSImage>()

    static func icon(_ url: URL) -> NSImage {
        if let cached = icons.object(forKey: url.path as NSString) { return cached }
        let image = NSWorkspace.shared.icon(forFile: url.path)
        // 처음 그릴 때 드는 시간을 여기서 미리 쓴다.
        var rect = NSRect(x: 0, y: 0, width: 58, height: 58)
        if let drawn = image.cgImage(forProposedRect: &rect, context: nil, hints: [.ctm: AffineTransform(scale: 2) as NSAffineTransform]) {
            let ready = NSImage(cgImage: drawn, size: rect.size)
            icons.setObject(ready, forKey: url.path as NSString)
            return ready
        }
        return image
    }

    static func scan() -> [Item] {
        let files = FileManager.default
        func children(_ folder: URL) -> [URL] {
            (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? []
        }
        var seen = Set<String>()
        var result: [Item] = []
        for root in ["/Applications", "/System/Applications", NSHomeDirectory() + "/Applications"] {
            let top = children(URL(fileURLWithPath: root))
            // 유틸리티처럼 한 단계 아래 폴더에 든 앱까지 본다.
            let nested = top.filter { $0.pathExtension != "app" && $0.hasDirectoryPath }.flatMap(children)
            for url in top + nested where url.pathExtension == "app" && url.path != Bundle.main.bundlePath {
                let item = Item(kind: .app, title: files.displayName(atPath: url.path), url: url)
                if seen.insert(item.key).inserted { result.append(item) }
            }
        }
        // 최근에 연 순서로, 연 기록이 없으면 뒤에 이름순으로 둔다.
        let opened = result.map { ($0, $0.url.flatMap(lastOpened) ?? .distantPast) }
        return opened.sorted {
            $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.title.localizedStandardCompare($1.0.title) == .orderedAscending
        }.map(\.0)
    }

    private static func lastOpened(_ url: URL) -> Date? {
        MDItemCreateWithURL(nil, url as CFURL).flatMap { MDItemCopyAttribute($0, kMDItemLastUsedDate) as? Date }
    }

    static func launch(_ url: URL, at point: NSPoint? = nil) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        let placing = point.map { App.placer.begin(at: $0) }
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { app, _ in
            DispatchQueue.main.async {
                if let placing { App.placer.place(app, placing) } else { App.cursor.follow(app) }
            }
        }
    }
}

// MARK: 즐겨찾기

enum Favorites {
    static let changed = Notification.Name("SideDockFavoritesChanged")
    private static let key = "favorites"

    static var paths: [String] { UserDefaults.standard.stringArray(forKey: key) ?? [] }

    static func toggle(_ item: Item) {
        var next = paths
        if let index = next.firstIndex(of: item.key) { next.remove(at: index) } else { next.append(item.key) }
        UserDefaults.standard.set(next, forKey: key)
        NotificationCenter.default.post(name: changed, object: nil)
    }

    // 즐겨찾기를 추가한 순서대로 앞에 두고 나머지를 잇는다. 지워진 앱은 건너뛴다.
    static func first(_ items: [Item]) -> [Item] {
        let pinned = paths.compactMap { path -> Item? in
            if let item = items.first(where: { $0.key == path }) { return item }
            guard FileManager.default.fileExists(atPath: path) else { return nil }
            return Item(kind: .app, title: FileManager.default.displayName(atPath: path), url: URL(fileURLWithPath: path))
        }
        let keys = Set(pinned.map(\.key))
        return pinned + items.filter { !keys.contains($0.key) }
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
        case .more:
            image = NSImage(size: NSSize(width: 100, height: 100), flipped: false) { rect in
                NSColor.labelColor.withAlphaComponent(0.08).setFill()
                NSBezierPath(roundedRect: rect.insetBy(dx: 10, dy: 10), xRadius: 19, yRadius: 19).fill()
                NSColor.labelColor.withAlphaComponent(0.55).setFill()
                let plus = NSBezierPath(roundedRect: NSRect(x: 47, y: 32, width: 6, height: 36), xRadius: 3, yRadius: 3)
                plus.appendRoundedRect(NSRect(x: 32, y: 47, width: 36, height: 6), xRadius: 3, yRadius: 3)
                plus.fill()
                return true
            }
        case .trash: image = NSImage(named: TileView.trashIsEmpty ? NSImage.trashEmptyName : NSImage.trashFullName)
        default: image = item.url.map(InstalledApps.icon)
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard item.kind != .separator else { return }
        let side = min(bounds.height, bounds.width) - inset * 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        icon.bounds = NSRect(x: 0, y: 0, width: side, height: side)
        icon.position = NSPoint(x: bounds.midX, y: bounds.midY)
        // 넉넉한 크기로 준비해 둔 그림을 줄여 쓴다. 커졌을 때도 또렷하다.
        icon.contents = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        icon.minificationFilter = .trilinear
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
        guard item.kind != .separator, item.kind != .more else { return super.menu(for: event) }
        App.label.hide(after: 0)
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector) { menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self }
        add("열기", #selector(choose))
        if item.kind != .trash { add("Finder에서 보기", #selector(reveal)) }
        if item.kind == .app {
            add(Favorites.paths.contains(item.key) ? "즐겨찾기에서 빼기" : "즐겨찾기에 추가", #selector(toggleFavorite))
        }
        if item.kind == .app, let app = runningApp {
            menu.addItem(.separator())
            add("가리기", #selector(hideApp))
            if app.bundleIdentifier != "com.apple.finder" { add("종료", #selector(quitApp)) }
        }
        return menu
    }
    @objc private func toggleFavorite() { Favorites.toggle(item) }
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
    @objc private func choose() { if let onOpen { onOpen(self) } else { open() } }
    override func accessibilityPerformPress() -> Bool { choose(); return true }

    func open(at point: NSPoint? = nil) {
        switch item.kind {
        case .separator, .more: break
        case .trash: NSWorkspace.shared.open(URL(fileURLWithPath: NSHomeDirectory() + "/.Trash"))
        case .file: if let url = item.url { NSWorkspace.shared.open(url) }
        case .app:
            guard let url = item.url else { return }
            if runningApp == nil { bounce() }
            InstalledApps.launch(url, at: point)
        }
    }
}

// MARK: 커서 팔레트

final class PalettePanel: NSPanel {
    var onCancel: () -> Void = {}
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { onCancel() }

    var onExpandTap: () -> Void = {}
    private var expandDownAt: TimeInterval?

    // 정한 키만 짧게 눌렀다 뗀 때만 센다. Cmd+Tab이나 Cmd+클릭은 세지 않는다.
    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .flagsChanged:
            let flags = event.modifierFlags.intersection(Preferences.usable)
            if !flags.isEmpty, flags == Preferences.shared.expandKey {
                expandDownAt = event.timestamp
            } else {
                if flags.isEmpty, let start = expandDownAt, event.timestamp - start < 0.4 { onExpandTap() }
                expandDownAt = nil
            }
        case .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown: expandDownAt = nil
        default: break
        }
        super.sendEvent(event)
    }
    func forgetTap() { expandDownAt = nil }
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
    private var showsAll = false
    private var items: [Item] = []
    private var anchor = NSPoint.zero
    private var content: NSScrollView?
    var installed: [Item] = []
    var onChoose: (Item) -> Void = { _ in }

    var frame: NSRect { panel.frame.insetBy(dx: shadowRoom, dy: shadowRoom) }

    init() {
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hidesOnDeactivate = false
        panel.onCancel = { [weak self] in self?.close() }
        panel.onExpandTap = { [weak self] in self?.toggleAll() }
        panel.hasShadow = false
        glass.cornerRadius = 22
        root.onClick = { [weak self] in self?.close() }
        root.addSubview(glass)
        panel.contentView = root
    }

    func open(_ items: [Item], at point: NSPoint) {
        self.items = items
        anchor = point
        showsAll = false
        panel.forgetTap()
        presentCompact()
    }

    // 보던 자리에서 목록만 바꾼다.
    func update(_ items: [Item]) {
        guard isOpen else { return }
        self.items = items
        let next = showsAll ? rest : compact
        // 앱 구성이 그대로면 알림 점과 실행 표시만 바꿔 누르던 아이콘을 지킨다.
        let tiles = content?.documentView?.subviews as? [TileView] ?? []
        if tiles.map(\.item.key) == next.map(\.key) {
            zip(tiles, next).forEach { $0.update($1) }
        } else if showsAll {
            present(next, columns: 8, refreshing: true)
        } else {
            presentCompact(refreshing: true)
        }
    }

    private var compact: [Item] { items + [Item(kind: .more, title: "모든 앱")] }

    private func presentCompact(refreshing: Bool = false) {
        present(compact, columns: max(3, Int(ceil(sqrt(Double(items.count + 1) * 1.6)))), refreshing: refreshing)
    }

    // 첫 화면에 있는 앱은 빼되, 즐겨찾기는 늘 맨 위에 둔다.
    private var rest: [Item] {
        let shown = Set(items.map(\.key)).subtracting(Favorites.paths)
        return Favorites.first(installed.filter { !shown.contains($0.key) })
    }

    func toggleAll() {
        guard isOpen else { return }
        if showsAll { return open(items, at: anchor) }
        guard !rest.isEmpty else { return }
        showsAll = true
        present(rest, columns: 8)
    }

    private func present(_ items: [Item], columns limit: Int, refreshing: Bool = false) {
        guard !items.isEmpty, let screen = NSScreen.screens.first(where: { $0.frame.contains(anchor) }) ?? NSScreen.screens.first else { return }
        let area = screen.visibleFrame.insetBy(dx: 6, dy: 6)
        let columns = min(items.count, limit)
        let rows = (items.count + columns - 1) / columns
        let visibleRows = min(rows, 6, Int((area.height - padding * 2) / cell))
        // 더 있으면 마지막 줄을 반만 보여 스크롤된다는 것을 알린다.
        let height = rows > visibleRows ? padding + (CGFloat(visibleRows) - 0.5) * cell : CGFloat(rows) * cell + padding * 2
        let size = NSSize(width: CGFloat(columns) * cell + padding * 2, height: height)
        let list = NSView(frame: NSRect(x: 0, y: 0, width: size.width, height: CGFloat(rows) * cell + padding * 2))

        // 커서가 아이콘 묶음 가운데에 오게 하되 화면 밖으로는 나가지 않는다.
        let origin = NSPoint(x: min(max(anchor.x - size.width / 2, area.minX), area.maxX - size.width),
                             y: min(max(anchor.y - size.height / 2, area.minY), area.maxY - size.height))
        let bar = NSRect(x: shadowRoom, y: shadowRoom, width: size.width, height: size.height)
        // 열려 있었으면 지금 크기에서 이어서 커지고 줄어든다.
        let previous = isOpen ? panel.convertToScreen(glass.frame) : nil
        panel.setFrame(NSRect(origin: origin, size: size).insetBy(dx: -shadowRoom, dy: -shadowRoom), display: false)
        glass.frame = previous.map { panel.convertFromScreen($0).intersection(root.bounds) } ?? bar.insetBy(dx: size.width * 0.3, dy: size.height * 0.3)

        let scroll = NSScrollView(frame: bar)
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.verticalScrollElasticity = rows > visibleRows ? .allowed : .none
        scroll.horizontalScrollElasticity = .none
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = glass.cornerRadius
        scroll.layer?.masksToBounds = true
        scroll.documentView = list
        // 새로 고칠 때는 위에서부터 내려온 만큼을 지킨다.
        let scrolled = refreshing ? content.map { ($0.documentView?.frame.height ?? 0) - $0.contentView.bounds.maxY } ?? 0 : 0
        content?.removeFromSuperview()
        content = scroll
        root.addSubview(scroll)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, list.frame.height - size.height - scrolled)))
        scroll.reflectScrolledClipView(scroll.contentView)

        let center = NSPoint(x: size.width / 2, y: list.frame.height - size.height / 2)
        for (index, item) in items.enumerated() {
            let row = index / columns
            let inRow = min(columns, items.count - row * columns)
            // 모든 앱은 줄을 맞춰 왼쪽부터, 작은 팔레트는 가운데로 모은다.
            let left = showsAll ? padding : center.x - CGFloat(inRow) * cell / 2
            let frame = NSRect(x: left + CGFloat(index % columns) * cell, y: list.frame.height - padding - CGFloat(row + 1) * cell, width: cell, height: cell)
            let tile = TileView(item: item, frame: frame, inset: 5)
            tile.onOpen = { [weak self] tile in
                guard let self else { return }
                if tile.item.kind == .more { return toggleAll() }
                close()
                onChoose(tile.item)
            }
            list.addSubview(tile)
            if row < visibleRows, !refreshing { tile.unfold(from: center, delay: hypot(frame.midX - center.x, frame.midY - center.y) / 6000) }
        }

        if !isOpen { panel.alphaValue = 0 }
        isOpen = true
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

// MARK: 여는 클릭

final class ClickTrigger {
    // true를 돌려주면 클릭을 아래 앱에 넘기지 않는다.
    var onClick: (_ point: NSPoint, _ opens: Bool) -> Bool = { _, _ in false }
    private var tap: CFMachPort?
    private var monitor: Any?
    private var swallowed = Set<Int>()

    // 클릭을 가로채려면 손쉬운 사용 권한이 필요하다. 없으면 지켜보기만 해서 클릭이 아래 앱에도 전달된다.
    func install() {
        if tap == nil, AXIsProcessTrusted() { installTap() }
        if tap != nil {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        } else if monitor == nil {
            monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
                _ = self?.onClick(NSEvent.mouseLocation, Preferences.shared.opens(event.buttonNumber, event.modifierFlags))
            }
        }
    }

    private func installTap() {
        let types: [CGEventType] = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp]
        let mask = types.reduce(CGEventMask(0)) { $0 | 1 << $1.rawValue }
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: { _, type, event, info in
            let trigger = Unmanaged<ClickTrigger>.fromOpaque(info!).takeUnretainedValue()
            return trigger.handle(type, event) ? nil : Unmanaged.passUnretained(event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard let tap else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
    }

    func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        let button = Int(event.getIntegerValueField(.mouseEventButtonNumber))
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            let flags = NSEvent.ModifierFlags(rawValue: UInt(event.flags.rawValue))
            guard onClick(event.unflippedLocation, Preferences.shared.opens(button, flags)) else { return false }
            swallowed.insert(button)
            return true
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            return swallowed.remove(button) != nil
        default: return false
        }
    }
}

// MARK: 커서 따라가기

final class CursorFollower {
    private var generation = 0

    // 바뀐 앱의 창이 커서와 다른 모니터에 있으면 그 창 한가운데로 커서를 옮긴다. 창이 화면 밖으로 나가 있으면 보이는 부분의 한가운데로 옮긴다.
    func follow(_ app: NSRunningApplication?) {
        guard Preferences.shared.cursorFollows, NSScreen.screens.count > 1,
              let app, app.activationPolicy == .regular else { return }
        generation += 1
        attempt(app.processIdentifier, generation, remaining: 15)
    }

    // 앱이 막 앞으로 나온 순간에는 창이 아직 안 잡힐 수 있어 잠깐 되풀이해 본다. 끄는 중이면 놓을 때까지 기다린다.
    private func attempt(_ pid: pid_t, _ current: Int, remaining: Int) {
        guard current == generation, remaining > 0 else { return }
        guard NSEvent.pressedMouseButtons == 0, let window = Self.windowFrame(of: pid) else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in self?.attempt(pid, current, remaining: remaining - 1) }
            return
        }
        guard let target = Self.target(window: window, cursor: NSEvent.mouseLocation, screens: NSScreen.screens.map(\.frame)) else { return }
        CGWarpMouseCursorPosition(Self.flip(target))
        // 옮긴 직후 마우스가 잠깐 굳는 것을 막는다.
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    static func target(window: NSRect, cursor: NSPoint, screens: [NSRect]) -> NSPoint? {
        func overlap(_ screen: NSRect) -> CGFloat { let shared = screen.intersection(window); return shared.width * shared.height }
        guard let screen = screens.max(by: { overlap($0) < overlap($1) }), overlap(screen) > 0, !screen.contains(cursor) else { return nil }
        let visible = screen.intersection(window)
        return NSPoint(x: visible.midX, y: visible.midY)
    }

    static func windowFrame(of pid: pid_t) -> NSRect? {
        focusedWindowFrame(of: pid) ?? frontWindowFrame(of: pid)
    }

    private static func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success ? result : nil
    }

    static func focusedWindow(of pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        guard let found = value(app, kAXFocusedWindowAttribute) else { return nil }
        let window = found as! AXUIElement
        return value(window, kAXRoleAttribute) as? String == kAXWindowRole ? window : nil
    }

    static func isFullScreen(_ window: AXUIElement) -> Bool { value(window, "AXFullScreen") as? Bool ?? false }

    private static func focusedWindowFrame(of pid: pid_t) -> NSRect? { focusedWindow(of: pid).flatMap(frame) }

    static func frame(of window: AXUIElement) -> NSRect? {
        guard let position = value(window, kAXPositionAttribute), let size = value(window, kAXSizeAttribute) else { return nil }
        var rect = CGRect.zero
        AXValueGetValue(position as! AXValue, .cgPoint, &rect.origin)
        AXValueGetValue(size as! AXValue, .cgSize, &rect.size)
        return flip(rect)
    }

    // 손쉬운 사용 권한이 없을 때 쓴다.
    private static func frontWindowFrame(of pid: pid_t) -> NSRect? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let front = windows.first { $0[kCGWindowOwnerPID as String] as? pid_t == pid && $0[kCGWindowLayer as String] as? Int == 0 }
        return (front?[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }.map(flip)
    }

    // 창과 커서 API는 왼쪽 위가 원점이고 AppKit은 왼쪽 아래가 원점이다.
    private static var height: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }
    private static func flip(_ point: NSPoint) -> CGPoint { CGPoint(x: point.x, y: height - point.y) }
    static func flip(_ rect: CGRect) -> NSRect { NSRect(x: rect.minX, y: height - rect.maxY, width: rect.width, height: rect.height) }
}

// MARK: 커서 위로 앱 띄우기

final class WindowPlacer {
    private let queue = DispatchQueue(label: "sidedock.place", qos: .userInteractive)
    private var generation = 0
    private var pid: pid_t?
    // 고른 앱이 앞으로 나올 때까지는 어느 앱인지 모른다.
    private var isStarting = false

    struct Request { let point: NSPoint, generation: Int }

    func begin(at point: NSPoint) -> Request {
        generation += 1
        pid = nil
        isStarting = true
        return Request(point: point, generation: generation)
    }

    // 창을 옮기는 앱이면 커서는 그대로 둔다. 그사이 다른 앱으로 넘어가면 옮기기를 그만둔다.
    func owns(_ app: NSRunningApplication?) -> Bool {
        if isStarting { return true }
        if pid != nil, app?.processIdentifier == pid { return true }
        if pid != nil { finish() }
        return false
    }

    func place(_ app: NSRunningApplication?, _ request: Request) {
        guard request.generation == generation else { return }
        isStarting = false
        guard let app else { return finish() }
        pid = app.processIdentifier
        attempt(app.processIdentifier, request, until: Date().addingTimeInterval(10))
    }

    private func finish() {
        generation += 1
        pid = nil
        isStarting = false
    }

    // 막 켜지는 앱은 창이 늦게 뜬다. 응답이 느린 앱을 기다리느라 클릭이 멎지 않게 창은 다른 스레드에서 읽는다.
    private func attempt(_ pid: pid_t, _ request: Request, until deadline: Date) {
        guard request.generation == generation else { return }
        guard Date() < deadline else { return finish() }
        queue.async { [weak self] in
            let window = CursorFollower.focusedWindow(of: pid)
            let found = window.flatMap { window in CursorFollower.frame(of: window).map { (window, $0, CursorFollower.isFullScreen(window)) } }
            DispatchQueue.main.async {
                guard let self, request.generation == self.generation else { return }
                guard let (window, frame, isFullScreen) = found else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { self.attempt(pid, request, until: deadline) }
                    return
                }
                let screen = NSScreen.screens.first { NSMouseInRect(request.point, $0.frame, false) }
                if !isFullScreen, let screen, let target = Self.target(window: frame, cursor: request.point, area: screen.visibleFrame) {
                    self.move(window, to: CursorFollower.flip(target), resizing: target.size != frame.size)
                }
                // 앞으로 나왔다는 알림이 조금 늦게 와도 커서가 튀지 않게 잠깐 더 기다린다.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { if request.generation == self.generation { self.finish() } }
            }
        }
    }

    private func move(_ window: AXUIElement, to rect: CGRect, resizing: Bool) {
        queue.async {
            var rect = rect
            if let origin = AXValueCreate(.cgPoint, &rect.origin) { AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, origin) }
            if resizing, let size = AXValueCreate(.cgSize, &rect.size) { AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, size) }
        }
    }

    // 커서를 창 한가운데에 두되 화면 밖으로는 나가지 않는다. 화면보다 큰 창은 화면에 맞춰 줄인다. 이미 커서가 창 위에 있으면 그대로 둔다.
    static func target(window: NSRect, cursor: NSPoint, area: NSRect) -> NSRect? {
        guard !window.contains(cursor) else { return nil }
        let size = NSSize(width: min(window.width, area.width), height: min(window.height, area.height))
        return NSRect(x: min(max(cursor.x - size.width / 2, area.minX), area.maxX - size.width),
                      y: min(max(cursor.y - size.height / 2, area.minY), area.maxY - size.height),
                      width: size.width, height: size.height)
    }
}

// MARK: 환경설정

final class Preferences: ObservableObject {
    static let shared = Preferences()
    static let usable: NSEvent.ModifierFlags = [.control, .option, .shift, .command]
    static let keys: [(flag: NSEvent.ModifierFlags, symbol: String, name: String)] = [
        (.control, "⌃", "Control"), (.option, "⌥", "Option"), (.shift, "⇧", "Shift"), (.command, "⌘", "Command")]
    static let buttons = ["왼쪽 클릭", "오른쪽 클릭", "가운데 클릭"]

    private let store = UserDefaults.standard

    @Published var paletteIsOn: Bool { didSet { store.set(paletteIsOn, forKey: "paletteOnCommandClick") } }
    @Published private(set) var openKeys: NSEvent.ModifierFlags { didSet { store.set(openKeys.rawValue, forKey: "openKeys") } }
    @Published var openButton: Int {
        didSet {
            store.set(openButton, forKey: "openButton")
            if openButton != 2 && openKeys.isEmpty { openKeys = .command }
        }
    }
    // 비어 있으면 쓰지 않는다.
    @Published var expandKey: NSEvent.ModifierFlags { didSet { store.set(expandKey.rawValue, forKey: "expandKey") } }

    @Published var showsBar: Bool { didSet { store.set(showsBar, forKey: "showsBar") } }
    @Published var hidesDock: Bool { didSet { store.set(hidesDock, forKey: "hidesDock") } }
    @Published var cursorFollows: Bool { didSet { store.set(cursorFollows, forKey: "cursorFollows") } }
    @Published var appComesToCursor: Bool { didSet { store.set(appComesToCursor, forKey: "appComesToCursor") } }

    private init() {
        let store = UserDefaults.standard
        func keys(_ name: String) -> NSEvent.ModifierFlags {
            (store.object(forKey: name) as? UInt).map { NSEvent.ModifierFlags(rawValue: $0).intersection(Self.usable) } ?? .command
        }
        showsBar = store.bool(forKey: "showsBar")
        hidesDock = store.bool(forKey: "hidesDock")
        cursorFollows = store.bool(forKey: "cursorFollows")
        appComesToCursor = store.bool(forKey: "appComesToCursor")
        paletteIsOn = store.object(forKey: "paletteOnCommandClick") as? Bool ?? true
        let button = store.integer(forKey: "openButton")
        openButton = Self.buttons.indices.contains(button) ? button : 0
        openKeys = keys("openKeys")
        expandKey = keys("expandKey")
        if openButton != 2 && openKeys.isEmpty { openKeys = .command }
    }

    // 왼쪽·오른쪽 클릭은 키 없이 쓰면 모든 클릭을 가로채므로 하나는 남긴다.
    func canRemove(_ key: NSEvent.ModifierFlags) -> Bool { openButton == 2 || openKeys != key }

    func toggleOpenKey(_ key: NSEvent.ModifierFlags) {
        if !openKeys.contains(key) { openKeys.insert(key) } else if canRemove(key) { openKeys.remove(key) }
    }

    func opens(_ button: Int, _ flags: NSEvent.ModifierFlags) -> Bool {
        paletteIsOn && button == openButton && flags.intersection(Self.usable) == openKeys
    }

    var openDescription: String {
        (Self.keys.filter { openKeys.contains($0.flag) }.map(\.name) + [Self.buttons[openButton]]).joined(separator: "+")
    }
}

enum LoginItem {
    static var isOn: Bool { SMAppService.mainApp.status == .enabled }

    static func set(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        } catch {
            let alert = NSAlert()
            alert.messageText = on ? "자동 실행을 켜지 못했어요" : "자동 실행을 끄지 못했어요"
            alert.informativeText = "시스템 설정의 로그인 항목에서 바꿔 주세요."
            alert.runModal()
        }
    }
}

struct PreferencesView: View {
    @ObservedObject var preferences = Preferences.shared
    @State private var trusted = AXIsProcessTrusted()
    @State private var login = LoginItem.isOn
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        Form {
            Section {
                Toggle("클릭으로 팔레트 열기", isOn: $preferences.paletteIsOn)
                Group {
                    LabeledContent("함께 누를 키") {
                        HStack(spacing: 6) {
                            ForEach(Preferences.keys, id: \.name) { key in
                                Toggle(key.symbol, isOn: Binding(get: { preferences.openKeys.contains(key.flag) },
                                                                set: { _ in preferences.toggleOpenKey(key.flag) }))
                                    .toggleStyle(.button)
                                    .accessibilityLabel(key.name)
                                    .help(key.name)
                            }
                        }
                    }
                    Picker("마우스 버튼", selection: $preferences.openButton) {
                        ForEach(Preferences.buttons.indices, id: \.self) { Text(Preferences.buttons[$0]) }
                    }
                }
                .disabled(!preferences.paletteIsOn)
            } header: {
                Text("앱 팔레트")
            } footer: {
                note(openNote)
            }

            Section {
                Picker("모든 앱 펼치기", selection: Binding(get: { preferences.expandKey.rawValue },
                                                          set: { preferences.expandKey = .init(rawValue: $0) })) {
                    ForEach(Preferences.keys, id: \.name) { Text("\($0.name) 한 번 누르기").tag($0.flag.rawValue) }
                    Text("키 쓰지 않기").tag(UInt(0))
                }
            } footer: {
                note("팔레트가 열려 있을 때 눌러 주세요. 팔레트의 + 버튼으로도 펼칠 수 있어요.")
            }

            Section {
                Toggle(isOn: $preferences.cursorFollows) {
                    Text("커서도 앱을 따라가기")
                    Text("다른 모니터에 있는 앱으로 바꾸면 그 앱 창 한가운데로 커서를 옮겨요.")
                }
                Toggle(isOn: $preferences.appComesToCursor) {
                    Text("커서 위로 앱 띄우기")
                    Text("팔레트에서 앱을 고르면 그 앱 창을 커서 자리로 옮겨요.")
                }
            } header: {
                Text("커서와 앱")
            } footer: {
                if preferences.appComesToCursor && !trusted { note("앱 창을 옮기려면 아래에서 손쉬운 사용 권한을 켜 주세요.") }
            }

            Section {
                Toggle("화면 오른쪽에 막대 보이기", isOn: $preferences.showsBar)
                Toggle("원래 Dock 숨기기", isOn: $preferences.hidesDock)
            } header: {
                Text("막대와 Dock")
            } footer: {
                note("SideDock을 종료하면 원래 Dock은 처음 상태로 돌아가요.")
            }

            Section("일반") {
                Toggle("로그인할 때 자동 실행", isOn: Binding(get: { login }, set: { LoginItem.set($0); login = LoginItem.isOn }))
                LabeledContent("손쉬운 사용 권한") {
                    if trusted { Text("켜짐") } else { Button("권한 켜기…") { App.askPermission() } }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
        .onReceive(tick) { _ in
            trusted = AXIsProcessTrusted()
            login = LoginItem.isOn
        }
    }

    private var openNote: String {
        guard preferences.paletteIsOn else { return "팔레트를 열려면 켜 주세요." }
        if !trusted { return "\(preferences.openDescription)으로 열어요. 권한을 켜기 전에는 클릭이 아래 앱에도 전달돼요." }
        if preferences.openButton == 0 && preferences.openKeys == .command {
            return "\(preferences.openDescription)으로 열어요. 같은 클릭으로 링크를 새 탭에 여는 기능은 쓸 수 없어요."
        }
        return "\(preferences.openDescription)으로 열어요."
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: 메뉴 막대 아이콘

enum MenuBarIcon {
    // 앱 아이콘의 닥스훈트 얼굴. 24x24 좌표로 그린다.
    static let image: NSImage = {
        let image = NSImage(size: NSSize(width: 20, height: 20), flipped: false) { rect in
            let scale = NSAffineTransform()
            scale.scale(by: rect.width / 24)
            // 귀가 아래로 늘어져 있어 1포인트 내려야 옆 아이콘과 가운데가 맞는다.
            scale.translateX(by: 0, yBy: -1.2)
            scale.concat()
            func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: x, y: y) }

            let head = NSBezierPath()
            head.move(to: point(1.6, 13.2))
            head.curve(to: point(5.2, 16.4), controlPoint1: point(1.4, 15.4), controlPoint2: point(3.2, 16.3))
            head.curve(to: point(13.4, 21.6), controlPoint1: point(8, 16.8), controlPoint2: point(8.6, 21.6))
            head.curve(to: point(20.2, 14.6), controlPoint1: point(17.6, 21.6), controlPoint2: point(19, 18.4))
            head.curve(to: point(19.2, 4.4), controlPoint1: point(21.6, 10.6), controlPoint2: point(23.4, 5.4))
            head.curve(to: point(14, 8.2), controlPoint1: point(16.6, 3.8), controlPoint2: point(14.6, 5.6))
            head.curve(to: point(7, 7.4), controlPoint1: point(12, 7), controlPoint2: point(9.6, 6.8))
            head.curve(to: point(1.6, 13.2), controlPoint1: point(3.4, 8.2), controlPoint2: point(1.8, 10.6))
            head.close()
            let ear = NSBezierPath()
            ear.move(to: point(15.4, 17.2))
            ear.curve(to: point(14, 8.2), controlPoint1: point(14, 14.4), controlPoint2: point(13.4, 11.2))
            let eye = NSBezierPath()
            eye.move(to: point(7.9, 14.4))
            eye.curve(to: point(11.4, 14.8), controlPoint1: point(8.6, 13), controlPoint2: point(10.6, 13))

            NSColor.black.set()
            for path in [head, ear, eye] {
                path.lineWidth = 1.9
                path.lineCapStyle = .round
                path.lineJoinStyle = .round
                path.stroke()
            }
            NSBezierPath(ovalIn: NSRect(x: 1.7, y: 12, width: 3.6, height: 3.4)).fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "SideDock"
        return image
    }()
}

// MARK: 업데이트

final class Updater {
    private struct Release: Decodable { let tag_name: String }
    private struct Failure: Error {}

    private static let latest = URL(string: "https://api.github.com/repos/dong-park/SideDock/releases/latest")!
    private static let downloads = URL(string: "https://github.com/dong-park/SideDock/releases/download")!
    // install.mjs 와 같은 조건이다. 다른 인증서로 서명된 앱은 설치하지 않는다.
    private static let requirement = #"identifier "com.dongpark.sidedock" and certificate leaf = H"58c831139c9f2c7fb715945ea9600e79fc7f7e32""#

    private(set) var available: String?
    private(set) var isInstalling = false
    private var lastCheck = Date.distantPast

    // 확인에 실패하면 한 시간 뒤에 다시 해 본다. 성공하면 하루 동안 쉰다.
    func start() {
        let timer = Timer(timeInterval: 3600, repeats: true) { [weak self] _ in Task { @MainActor in await self?.check() } }
        timer.tolerance = 300
        RunLoop.main.add(timer, forMode: .common)
        Task { @MainActor in await check() }
    }

    @MainActor private func check() async {
        guard Date().timeIntervalSince(lastCheck) > 86_000,
              let data = try? await Self.fetch(Self.latest),
              let release = try? JSONDecoder().decode(Release.self, from: data) else { return }
        lastCheck = Date()
        let version = String(release.tag_name.drop { $0 == "v" })
        available = Self.isNewer(version, than: Self.version(of: Bundle.main.bundleURL) ?? "0") ? version : nil
    }

    func install() {
        guard let version = available, !isInstalling else { return }
        isInstalling = true
        Task { @MainActor in
            do {
                try await Self.replace(Bundle.main.bundleURL, with: version)
                try Self.reopenAfterExit()
                NSApp.terminate(nil)
            } catch {
                isInstalling = false
                let alert = NSAlert()
                alert.messageText = "업데이트하지 못했어요"
                alert.informativeText = "쓰던 버전은 그대로 있어요. 인터넷 연결을 확인하고 다시 시도해 주세요."
                alert.addButton(withTitle: "확인")
                NSApp.activate()
                alert.runModal()
            }
        }
    }

    static func isNewer(_ version: String, than current: String) -> Bool {
        version.compare(current, options: .numeric) == .orderedDescending
    }

    private static func version(of app: URL) -> String? {
        NSDictionary(contentsOf: app.appending(path: "Contents/Info.plist"))?["CFBundleShortVersionString"] as? String
    }

    private static func fetch(_ url: URL) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure() }
        return data
    }

    private static func replace(_ current: URL, with version: String) async throws {
        let files = FileManager.default
        // 이름만 맞바꿀 수 있게 같은 디스크에서 푼다.
        let work = current.deletingLastPathComponent().appending(path: ".sidedock-\(UUID().uuidString)")
        try files.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: work) }

        let zip = work.appending(path: "SideDock.zip"), next = work.appending(path: "SideDock.app")
        try await fetch(downloads.appending(path: "v\(version)/SideDock.zip")).write(to: zip)
        let unzip = Process()
        unzip.executableURL = URL(filePath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", zip.path, work.path]
        try unzip.run()
        unzip.waitUntilExit()
        guard unzip.terminationStatus == 0, isTrusted(next), Self.version(of: next) == version,
              renamex_np(next.path, current.path, UInt32(RENAME_SWAP)) == 0 else { throw Failure() }
    }

    private static func isTrusted(_ app: URL) -> Bool {
        var code: SecStaticCode?, rule: SecRequirement?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirement as CFString, [], &rule) == errSecSuccess, let rule else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures), rule) == errSecSuccess
    }

    // 정상 종료해야 숨겼던 Dock이 돌아온다. 다 꺼진 뒤에 새 앱을 연다.
    private static func reopenAfterExit() throws {
        let shell = Process()
        shell.executableURL = URL(filePath: "/bin/sh")
        shell.arguments = ["-c", #"while kill -0 "$1" 2>/dev/null; do sleep 0.1; done; exec open -g "$2""#, "sh",
                           String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundlePath]
        try shell.run()
    }
}

// MARK: 앱

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    static let showsIndicators =
        CFPreferencesCopyAppValue("show-process-indicators" as CFString, "com.apple.dock" as CFString) as? Bool ?? true

    static let label = NameLabel()
    static let cursor = CursorFollower()
    static let placer = WindowPlacer()
    static let bounceRoom: CGFloat = 22
    // 유리 그림자가 창 테두리에서 각지게 잘리지 않을 만큼 띄운다. 창 그림자까지 켜면 테두리가 겹쳐 거칠어진다.
    static let shadowRoom: CGFloat = 40

    private let barWidth: CGFloat = 50, margin: CGFloat = 5, padding: CGFloat = 4, separatorHeight: CGFloat = 16
    private let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    private let glass = NSGlassEffectView()
    private let content = NSView()
    private let menu = NSMenu()
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let palette = Palette()
    private let trigger = ClickTrigger()
    private let updater = Updater()
    private var menuIsOpen = false
    private var paletteItems: [Item] { items.filter { $0.kind == .app } }
    private let queue = DispatchQueue(label: "sidedock.refresh", qos: .userInteractive)
    private var items: [Item] = []
    private var tiles: [String: TileView] = [:]
    private var generation = 0
    private var trashWasEmpty = true
    private var originalAutohide = false
    private var subscriptions = Set<AnyCancellable>()
    private var signals: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMainMenu()
        originalAutohide = RealDock.autohide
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
        statusItem.button?.image = MenuBarIcon.image
        statusItem.menu = menu

        apply(RealDock.items(), animated: false)
        Preferences.shared.$showsBar.sink { [weak self] shows in
            App.label.hide(after: 0)
            if shows { self?.panel.orderFrontRegardless() } else { self?.panel.orderOut(nil) }
        }.store(in: &subscriptions)
        Preferences.shared.$hidesDock.sink { [weak self] hides in
            guard let self else { return }
            RealDock.autohide = hides || originalAutohide
        }.store(in: &subscriptions)

        palette.onChoose = { [weak self] item in
            let point = Preferences.shared.appComesToCursor && AXIsProcessTrusted() ? NSEvent.mouseLocation : nil
            if let tile = self?.tiles[item.key] { tile.open(at: point) } else if let url = item.url { InstalledApps.launch(url, at: point) }
        }
        rescanInstalled()
        trigger.onClick = { [weak self] point, opens in
            guard let self else { return false }
            // 메뉴가 팔레트 밖으로 나와 있을 때 메뉴를 고른 클릭으로 닫히지 않게 한다.
            if menuIsOpen || palette.isOpen && palette.frame.contains(point) { return false }
            let onBar = panel.isVisible && panel.convertToScreen(glass.frame).contains(point)
            if opens && !onBar {
                palette.open(paletteItems, at: point)
                rescanInstalled()
                return true
            }
            palette.close()
            return false
        }
        trigger.install()
        updater.start()
        let center = NotificationCenter.default
        center.addObserver(forName: Favorites.changed, object: nil, queue: .main) { [weak self] _ in
            self?.updatePalette()
        }
        center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { [weak self] _ in self?.menuIsOpen = true }
        center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: nil) { [weak self] _ in
            self?.menuIsOpen = false
            DispatchQueue.main.async { self?.updatePalette() }
        }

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
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if !App.placer.owns(app) { App.cursor.follow(app) }
        }
        // 켜지고 꺼지는 순간 바로 반영한다. 진짜 Dock은 종료를 0.6초쯤 늦게 반영하므로 몇 번 더 본다.
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.refresh()
                for delay in [0.15, 0.3, 0.45, 0.6, 0.75, 1] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { self?.refresh() }
                }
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

    private func rescanInstalled() {
        queue.async { [weak self] in
            let found = InstalledApps.scan()
            found.compactMap(\.url).forEach { _ = InstalledApps.icon($0) }
            DispatchQueue.main.async { self?.palette.installed = found }
        }
    }

    private func refresh() {
        queue.async { [weak self] in
            let next = RealDock.items(), empty = TileView.trashIsEmpty
            DispatchQueue.main.async {
                guard let self else { return }
                if empty != self.trashWasEmpty {
                    self.trashWasEmpty = empty
                    self.tiles["trash"]?.loadImage()
                }
                if next != self.items {
                    self.apply(next, animated: true)
                    self.updatePalette()
                }
            }
        }
    }

    // 아이콘의 메뉴가 떠 있을 때 아이콘을 갈아 끼우면 고른 메뉴가 듣지 않는다. 메뉴가 닫힌 뒤에 바꾼다.
    private func updatePalette() {
        if !menuIsOpen { palette.update(paletteItems) }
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
        if updater.isInstalling {
            menu.addItem(withTitle: "업데이트를 내려받는 중…", action: nil, keyEquivalent: "")
            menu.addItem(.separator())
        } else if let version = updater.available {
            menu.addItem(withTitle: "\(version) 버전으로 업데이트", action: #selector(installUpdate), keyEquivalent: "").target = self
            menu.addItem(.separator())
        }
        if !AXIsProcessTrusted() {
            menu.addItem(withTitle: "손쉬운 사용 권한 켜기…", action: #selector(askPermission), keyEquivalent: "").target = self
            menu.addItem(.separator())
        }
        menu.addItem(withTitle: "환경설정…", action: #selector(showPreferences), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "SideDock 종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
    }

    private lazy var preferencesWindow: NSWindow = {
        let window = NSWindow(contentViewController: NSHostingController(rootView: PreferencesView()))
        window.title = "SideDock 환경설정"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }()

    @objc private func showPreferences() {
        NSApp.activate()
        preferencesWindow.makeKeyAndOrderFront(nil)
    }

    // 켜져 있는 SideDock을 Finder에서 다시 열면 환경설정을 보여 준다.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPreferences()
        return false
    }

    @objc private func installUpdate() { updater.install() }

    @objc private func askPermission() { Self.askPermission() }
    static func askPermission() {
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    // 메뉴 막대는 안 보여도 Cmd+W로 환경설정을 닫을 수 있어야 한다.
    private func installMainMenu() {
        let file = NSMenu(title: "파일")
        file.addItem(withTitle: "닫기", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let holder = NSMenuItem()
        holder.submenu = file
        let main = NSMenu()
        main.addItem(holder)
        NSApp.mainMenu = main
    }
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
