import AppKit
import Foundation
import Darwin
import ImageIO
import UniformTypeIdentifiers

// 明暗壁纸 · 跟随 macOS 系统外观自动切换桌面壁纸
// 全部逻辑在主线程执行：命令行子命令由 main 直接调用，守护进程由 NSApplication 事件循环驱动。

// MARK: - 固定路径

private let fm = FileManager.default
private let home = fm.homeDirectoryForCurrentUser.path
private let supportDir = home + "/Library/Application Support/AutoWallpaper"
private let configPath = supportDir + "/config.json"
private let snapshotPath = supportDir + "/previous-wallpapers.json"
private let logPath = home + "/Library/Logs/AutoWallpaper.log"
private let label = "cn.ntvu.autowallpaper"
private let plistPath = home + "/Library/LaunchAgents/" + label + ".plist"
private let defaultLight = supportDir + "/wallpapers/宣纸·昼.png"
private let defaultDark = supportDir + "/wallpapers/墨蓝·夜.png"
private let configChangedNotification = NSNotification.Name("cn.ntvu.autowallpaper.configChanged")
private let imageExtensions: Set<String> = [
    "png", "jpg", "jpeg", "heic", "heif", "tif", "tiff",
    "webp", "gif", "bmp", "jp2", "j2k", "avif"
]

/// lightColor / darkColor 为 nil 表示使用对应图片；非 nil 表示使用纯色背景。
/// 可选字段让旧版只含 light/dark 的配置无需迁移即可读取。
private struct Config: Codable {
    var light: String
    var dark: String
    var lightColor: String? = nil
    var darkColor: String? = nil
}

private let defaultLightHex = "F5F2EA"
private let defaultDarkHex = "223247"
private let colorsDir = supportDir + "/colors"

/// 莫兰迪色：低饱和、带灰调，按浅色背景选配。
private let morandiColors: [(hex: String, name: String)] = [
    ("A7B4C2", "雾蓝"), ("D6C0BE", "灰粉"), ("C4AFA6", "豆沙"), ("AFB5A3", "橄榄"),
    ("DDD3C0", "米杏"), ("B5B4B0", "烟灰"), ("C6B9CE", "藕荷"), ("C7AA95", "淡赭")
]

private let commonColors: [(hex: String, name: String)] = [
    ("F5F2EA", "宣纸白"), ("E6E6E4", "浅灰"), ("4C4C4A", "深灰"), ("1E1E20", "墨黑"),
    ("223247", "墨蓝"), ("DCE8F0", "雾蓝白"), ("F2E7CE", "暖米黄"), ("D8E6DC", "薄荷绿")
]

private struct Snapshot: Codable {
    var savedAt: String
    var paths: [String]
}

// MARK: - 通用工具

private func stamp() -> String {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    f.locale = Locale(identifier: "zh_CN")
    return f.string(from: Date())
}

private func note(_ message: String, echo: Bool = true) {
    let line = "[\(stamp())] \(message)\n"
    if echo { print(line, terminator: "") }
    if !fm.fileExists(atPath: logPath) {
        try? fm.createDirectory(atPath: home + "/Library/Logs", withIntermediateDirectories: true)
        fm.createFile(atPath: logPath, contents: nil)
    }
    guard let handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: logPath)) else { return }
    defer { try? handle.close() }
    _ = try? handle.seekToEnd()
    try? handle.write(contentsOf: Data(line.utf8))
}

/// 查询启动项是否真正被 launchd 加载，而非只看配置文件是否存在。
private func launchdLoaded() -> Bool {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    task.arguments = ["print", "gui/\(getuid())/\(label)"]
    task.standardOutput = FileHandle.nullDevice
    task.standardError = FileHandle.nullDevice
    do { try task.run() } catch { return false }
    task.waitUntilExit()
    return task.terminationStatus == 0
}

/// 检测是否已有本程序的其它实例在运行（含双击 .app 常驻的情形），用于避免重复启动。
private func otherInstanceRunning() -> Bool {
    NSWorkspace.shared.runningApplications.contains { app in
        guard app.processIdentifier != getpid() else { return false }
        if app.bundleIdentifier == "cn.ntvu.autowallpaper" { return true }
        return app.executableURL?.lastPathComponent == "AutoWallpaper"
    }
}

private func ensureSupport() {
    try? fm.createDirectory(atPath: supportDir, withIntermediateDirectories: true)
}

private func normalized(_ path: String) -> String {
    URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
}

// MARK: - 颜色工具

private func rgbComponents(_ input: String) -> (CGFloat, CGFloat, CGFloat)? {
    let cleaned = input.trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: "#", with: "")
    guard cleaned.count == 6, let value = Int(cleaned, radix: 16) else { return nil }
    return (CGFloat((value >> 16) & 0xFF) / 255,
            CGFloat((value >> 8) & 0xFF) / 255,
            CGFloat(value & 0xFF) / 255)
}

private func normalizedHex(_ input: String) -> String? {
    guard let rgb = rgbComponents(input) else { return nil }
    return String(format: "%02X%02X%02X",
                  Int(rgb.0 * 255 + 0.5), Int(rgb.1 * 255 + 0.5), Int(rgb.2 * 255 + 0.5))
}

private func nsColor(_ input: String) -> NSColor? {
    guard let rgb = rgbComponents(input) else { return nil }
    return NSColor(calibratedRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
}

private func hexString(_ color: NSColor) -> String? {
    guard let rgb = color.usingColorSpace(.deviceRGB) else { return nil }
    return String(format: "%02X%02X%02X",
                  Int(rgb.redComponent * 255 + 0.5),
                  Int(rgb.greenComponent * 255 + 0.5),
                  Int(rgb.blueComponent * 255 + 0.5))
}

private func colorName(_ hex: String) -> String {
    let normalizedValue = normalizedHex(hex) ?? hex
    for entry in morandiColors + commonColors where entry.hex == normalizedValue {
        return entry.name
    }
    return "自定义色"
}

/// 把纯色写成 PNG 壁纸并缓存，按色值命名，重复选择不再生成。
private func colorWallpaperURL(for input: String) -> URL? {
    guard let hex = normalizedHex(input), let rgb = rgbComponents(hex) else { return nil }
    ensureSupport()
    try? fm.createDirectory(atPath: colorsDir, withIntermediateDirectories: true)
    let path = colorsDir + "/" + hex + ".png"
    if !fm.fileExists(atPath: path) {
        let scale = NSScreen.screens.map { $0.backingScaleFactor }.max() ?? 1
        let width = Int(min(4096, max(1920, (NSScreen.screens.first?.frame.width ?? 1920) * scale)))
        let height = Int(min(4096, max(1200, (NSScreen.screens.first?.frame.height ?? 1200) * scale)))
        guard let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(
                  URL(fileURLWithPath: path) as CFURL,
                  UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        note("生成纯色壁纸 #\(hex)（\(width)×\(height)）", echo: false)
    }
    return URL(fileURLWithPath: path)
}

/// 当前外观对应的壁纸地址：优先纯色，色值无效时回退到图片。
private func targetURL(for config: Config, dark: Bool) -> URL {
    let input = dark ? config.darkColor : config.lightColor
    if let input = input, let url = colorWallpaperURL(for: input) { return url }
    return URL(fileURLWithPath: normalized(dark ? config.dark : config.light))
}

private func describeBackground(_ hex: String?, path: String) -> String {
    guard let hex = hex, let value = normalizedHex(hex) else { return path }
    return "纯色 \(colorName(value)) #\(value)"
}

// MARK: - 退出控制

/// 卸载当前会话中的启动项。服务原本未加载时返回 false，亦属正常。
@discardableResult
private func unloadLaunchAgent() -> Bool {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    task.arguments = ["bootout", "gui/\(getuid())/\(label)"]
    task.standardOutput = FileHandle.nullDevice
    task.standardError = FileHandle.nullDevice
    do { try task.run() } catch { return false }
    task.waitUntilExit()
    return task.terminationStatus == 0
}

/// 停用开机自启：把启动项配置移入应用支持目录留档，不删除。
private func disableAutostart() {
    guard fm.fileExists(atPath: plistPath) else { return }
    ensureSupport()
    let suffix = stamp()
        .replacingOccurrences(of: "-", with: "")
        .replacingOccurrences(of: ":", with: "")
        .replacingOccurrences(of: " ", with: "")
    let backup = supportDir + "/LaunchAgent.disabled." + suffix + ".plist"
    do {
        try fm.moveItem(atPath: plistPath, toPath: backup)
        note("启动项配置已留档：\(backup)", echo: false)
    } catch {
        note("停用开机自启失败：\(error.localizedDescription)", echo: false)
    }
}

/// 退出入口。先处理启动项配置，再卸载服务（bootout 可能随即结束守护进程）；桌面壁纸保持现状。
/// 菜单调用方在返回后终止应用；命令行调用方由 main 自然结束。
private func requestQuit(disable: Bool) {
    if disable { disableAutostart() }
    note(disable
         ? "手动退出并停用开机自启；恢复请双击 install.command"
         : "手动退出（本次）；下次登录自动恢复")
    let unloaded = unloadLaunchAgent()
    note("启动项卸载：\(unloaded ? "成功" : "服务未加载或无需卸载")", echo: false)
}

private func readConfig() -> Config? {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: configPath)) else { return nil }
    return try? JSONDecoder().decode(Config.self, from: data)
}

private func writeConfig(_ config: Config) throws {
    ensureSupport()
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    try encoder.encode(config).write(to: URL(fileURLWithPath: configPath), options: .atomic)
}

private func writeSnapshot(_ snapshot: Snapshot) throws {
    ensureSupport()
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted]
    try encoder.encode(snapshot).write(to: URL(fileURLWithPath: snapshotPath), options: .atomic)
}

private func readSnapshot() -> Snapshot? {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: snapshotPath)) else { return nil }
    return try? JSONDecoder().decode(Snapshot.self, from: data)
}

// MARK: - 图形化选图界面

private func dynamicColor(_ light: NSColor, _ dark: NSColor) -> NSColor {
    NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
    }
}

private let paperColor = dynamicColor(
    NSColor(calibratedRed: 0.965, green: 0.953, blue: 0.929, alpha: 1),
    NSColor(calibratedRed: 0.117, green: 0.137, blue: 0.169, alpha: 1)
)
private let cardColor = dynamicColor(
    NSColor(calibratedRed: 1.0, green: 0.996, blue: 0.984, alpha: 1),
    NSColor(calibratedRed: 0.157, green: 0.180, blue: 0.220, alpha: 1)
)
private let borderColor = dynamicColor(
    NSColor(calibratedRed: 0.855, green: 0.831, blue: 0.784, alpha: 1),
    NSColor(calibratedRed: 0.278, green: 0.306, blue: 0.353, alpha: 1)
)
private let previewColor = dynamicColor(
    NSColor(calibratedRed: 0.933, green: 0.918, blue: 0.890, alpha: 1),
    NSColor(calibratedRed: 0.098, green: 0.114, blue: 0.145, alpha: 1)
)
private let accentColor = dynamicColor(
    NSColor(calibratedRed: 0.238, green: 0.310, blue: 0.404, alpha: 1),
    NSColor(calibratedRed: 0.792, green: 0.686, blue: 0.478, alpha: 1)
)

private func makeLabel(_ text: String,
                       size: CGFloat,
                       weight: NSFont.Weight = .regular,
                       songti: Bool = false,
                       color: NSColor? = nil) -> NSTextField {
    let field = NSTextField(labelWithString: text)
    field.font = songti
        ? (NSFont(name: "Songti SC", size: size) ?? NSFont.systemFont(ofSize: size, weight: weight))
        : NSFont.systemFont(ofSize: size, weight: weight)
    field.textColor = color ?? .labelColor
    field.lineBreakMode = .byTruncatingMiddle
    field.translatesAutoresizingMaskIntoConstraints = false
    return field
}

private func makeButton(_ title: String, action: Selector?, target: AnyObject?) -> NSButton {
    let button = NSButton(title: title, target: target, action: action)
    button.bezelStyle = .rounded
    button.font = NSFont.systemFont(ofSize: 12)
    button.translatesAutoresizingMaskIntoConstraints = false
    return button
}

/// 圆角底面，颜色随系统明暗自动解析。
private final class SurfaceView: NSView {
    var fill: NSColor = .clear { didSet { needsDisplay = true } }
    var stroke: NSColor? { didSet { needsDisplay = true } }
    var radius: CGFloat = 0 { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        fill.setFill()
        path.fill()
        if let stroke = stroke {
            stroke.setStroke()
            path.lineWidth = 1
            path.stroke()
        }
    }
}

/// 壁纸预览区：按比例铺满裁剪显示，并接受文件拖入。
private final class DropPreviewView: NSView {
    var image: NSImage? {
        didSet { needsDisplay = true; hint.isHidden = image != nil }
    }
    var onDrop: ((URL) -> Void)?
    private var highlighted = false { didSet { needsDisplay = true } }
    private let hint: NSTextField
    private let placeholder: NSColor
    private let border: NSColor
    private let accent: NSColor

    init(placeholder: NSColor, border: NSColor, accent: NSColor) {
        self.placeholder = placeholder
        self.border = border
        self.accent = accent
        self.hint = NSTextField(labelWithString: "拖入图片，或点下方按钮选择")
        super.init(frame: .zero)
        hint.font = NSFont.systemFont(ofSize: 12)
        hint.textColor = .tertiaryLabelColor
        hint.alignment = .center
        hint.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hint)
        NSLayoutConstraint.activate([
            hint.centerXAnchor.constraint(equalTo: centerXAnchor),
            hint.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError("不支持从 nib 初始化") }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10)
        NSGraphicsContext.saveGraphicsState()
        path.addClip()
        placeholder.setFill()
        path.fill()
        if let image = image, image.size.width > 0, image.size.height > 0 {
            let scale = max(bounds.width / image.size.width, bounds.height / image.size.height)
            let width = image.size.width * scale
            let height = image.size.height * scale
            let rect = NSRect(x: bounds.midX - width / 2,
                              y: bounds.midY - height / 2,
                              width: width, height: height)
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
        }
        NSGraphicsContext.restoreGraphicsState()
        border.setStroke()
        path.lineWidth = 1
        path.stroke()
        if highlighted {
            accent.withAlphaComponent(0.12).setFill()
            path.fill()
            accent.setStroke()
            path.lineWidth = 2.5
            path.stroke()
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        highlighted = true
        return .copy
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }
    override func draggingExited(_ sender: NSDraggingInfo?) { highlighted = false }
    override func draggingEnded(_ sender: NSDraggingInfo) { highlighted = false }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        highlighted = false
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL],
              let url = urls.first else { return false }
        onDrop?(url)
        return true
    }
}

private enum Mode: Int { case light = 0, dark = 1 }
private enum BackgroundMode: Int { case image = 0, color = 1 }

/// 单个预设色块：点击选中，选中态以强调色描边标出。
private final class ColorSwatch: NSView {
    let hex: String
    let name: String
    var selected = false { didSet { needsDisplay = true } }
    var onSelect: ((String) -> Void)?
    private let base: NSColor

    init(hex: String, name: String) {
        self.hex = hex
        self.name = name
        self.base = nsColor(hex) ?? .controlBackgroundColor
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        toolTip = "\(name) · #\(hex)"
        let click = NSClickGestureRecognizer(target: self, action: #selector(clicked(_:)))
        addGestureRecognizer(click)
    }

    required init?(coder: NSCoder) { fatalError("不支持从 nib 初始化") }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 5, yRadius: 5)
        base.setFill()
        path.fill()
        borderColor.setStroke()
        path.lineWidth = 1
        path.stroke()
        if selected {
            let outer = NSBezierPath(roundedRect: bounds.insetBy(dx: -2.5, dy: -2.5), xRadius: 7, yRadius: 7)
            accentColor.setStroke()
            outer.lineWidth = 2
            outer.stroke()
        }
    }

    @objc private func clicked(_ sender: NSGestureRecognizer) { onSelect?(hex) }
}

private struct Card {
    let container: SurfaceView
    let title: NSTextField
    let badge: NSTextField
    let segment: NSSegmentedControl
    let imageBox: NSView
    let colorBox: NSView
    let preview: DropPreviewView
    let name: NSTextField
    let meta: NSTextField
    let path: NSTextField
    let choose: NSButton
    let reset: NSButton
    let colorPreview: SurfaceView
    let colorReadout: NSTextField
    let swatches: [ColorSwatch]
    let colorWell: NSColorWell
}

private final class PickerPanel: NSObject, NSWindowDelegate {

    weak var owner: Engine?
    var exitOnClose = false
    private var lightURL: URL
    private var darkURL: URL
    private var lightMode: BackgroundMode
    private var darkMode: BackgroundMode
    private var lightColor: String
    private var darkColor: String
    private let initialDark: Bool
    private var lightCard: Card!
    private var darkCard: Card!
    private var status: NSTextField!
    private var window: NSWindow!

    init(owner: Engine?, config: Config, isDark: Bool, exitOnClose: Bool) {
        self.owner = owner
        self.lightURL = URL(fileURLWithPath: normalized(config.light))
        self.darkURL = URL(fileURLWithPath: normalized(config.dark))
        self.lightMode = config.lightColor == nil ? .image : .color
        self.darkMode = config.darkColor == nil ? .image : .color
        self.lightColor = config.lightColor.flatMap(normalizedHex) ?? defaultLightHex
        self.darkColor = config.darkColor.flatMap(normalizedHex) ?? defaultDarkHex
        self.initialDark = isDark
        self.exitOnClose = exitOnClose
        super.init()
        build()
        reload(.light)
        reload(.dark)
        reloadColor(.light)
        reloadColor(.dark)
        applyMode(.light)
        applyMode(.dark)
    }

    func bringToFront() {
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 离屏渲染窗口内容为 PNG，用于校验版式并生成界面预览图。
    func renderPreview(to path: String) -> Bool {
        guard let root = window.contentView else { return false }
        root.layoutSubtreeIfNeeded()
        guard let rep = root.bitmapImageRepForCachingDisplay(in: root.bounds) else { return false }
        root.cacheDisplay(in: root.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { return false }
        do {
            try data.write(to: URL(fileURLWithPath: path))
            return true
        } catch { return false }
    }

    // MARK: 构建界面

    private func makeSwatchGrid(_ entries: [(hex: String, name: String)], mode: Mode) -> (NSView, [ColorSwatch]) {
        let grid = NSView()
        grid.translatesAutoresizingMaskIntoConstraints = false
        let columns = 4
        let cellWidth: CGFloat = 70
        let cellHeight: CGFloat = 24
        let gapX: CGFloat = 8
        let gapY: CGFloat = 8
        var swatches: [ColorSwatch] = []
        for (index, entry) in entries.enumerated() {
            let swatch = ColorSwatch(hex: entry.hex, name: entry.name)
            swatch.onSelect = { [weak self] hex in self?.chooseColor(hex, for: mode) }
            swatches.append(swatch)
            grid.addSubview(swatch)
            let column = index % columns
            let row = index / columns
            NSLayoutConstraint.activate([
                swatch.leadingAnchor.constraint(equalTo: grid.leadingAnchor,
                                                constant: CGFloat(column) * (cellWidth + gapX)),
                swatch.topAnchor.constraint(equalTo: grid.topAnchor,
                                            constant: CGFloat(row) * (cellHeight + gapY)),
                swatch.widthAnchor.constraint(equalToConstant: cellWidth),
                swatch.heightAnchor.constraint(equalToConstant: cellHeight)
            ])
        }
        let rows = (entries.count + columns - 1) / columns
        grid.widthAnchor.constraint(equalToConstant:
            CGFloat(columns) * cellWidth + CGFloat(columns - 1) * gapX).isActive = true
        grid.heightAnchor.constraint(equalToConstant:
            CGFloat(rows) * cellHeight + CGFloat(rows - 1) * gapY).isActive = true
        return (grid, swatches)
    }

    private func makeCard(_ mode: Mode) -> Card {
        let container = SurfaceView(frame: .zero)
        container.fill = cardColor
        container.stroke = borderColor
        container.radius = 12
        container.translatesAutoresizingMaskIntoConstraints = false

        let title = makeLabel(mode == .light ? "浅色模式 · 昼" : "深色模式 · 夜",
                              size: 15, weight: .semibold, songti: true)
        let badge = makeLabel("● 当前使用中", size: 11, color: accentColor)
        badge.isHidden = (mode == .light) ? initialDark : !initialDark
        let segment = NSSegmentedControl(labels: ["图片", "纯色"], trackingMode: .selectOne,
                                         target: self, action: #selector(modeChanged(_:)))
        segment.selectedSegment = (mode == .light ? lightMode : darkMode).rawValue
        segment.tag = mode.rawValue
        segment.setContentHuggingPriority(.required, for: .horizontal)
        segment.translatesAutoresizingMaskIntoConstraints = false

        let imageBox = NSView()
        imageBox.translatesAutoresizingMaskIntoConstraints = false
        let preview = DropPreviewView(placeholder: previewColor, border: borderColor, accent: accentColor)
        preview.translatesAutoresizingMaskIntoConstraints = false
        preview.onDrop = { [weak self] url in self?.assign(url, to: mode) }
        let name = makeLabel("—", size: 12, weight: .medium)
        let meta = makeLabel("—", size: 11, color: .secondaryLabelColor)
        let path = makeLabel("—", size: 10, color: .tertiaryLabelColor)
        let choose = makeButton("选择图片…", action: #selector(chooseImage(_:)), target: self)
        choose.tag = mode.rawValue
        let reset = makeButton("恢复默认", action: #selector(resetImage(_:)), target: self)
        reset.tag = mode.rawValue
        reset.isEnabled = fm.fileExists(atPath: mode == .light ? defaultLight : defaultDark)
        for view in [preview, name, meta, path, choose, reset] { imageBox.addSubview(view) }
        NSLayoutConstraint.activate([
            preview.topAnchor.constraint(equalTo: imageBox.topAnchor),
            preview.leadingAnchor.constraint(equalTo: imageBox.leadingAnchor),
            preview.trailingAnchor.constraint(equalTo: imageBox.trailingAnchor),
            preview.heightAnchor.constraint(equalToConstant: 206),
            name.topAnchor.constraint(equalTo: preview.bottomAnchor, constant: 11),
            name.leadingAnchor.constraint(equalTo: imageBox.leadingAnchor),
            name.trailingAnchor.constraint(equalTo: imageBox.trailingAnchor),
            meta.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 3),
            meta.leadingAnchor.constraint(equalTo: imageBox.leadingAnchor),
            meta.trailingAnchor.constraint(equalTo: imageBox.trailingAnchor),
            path.topAnchor.constraint(equalTo: meta.bottomAnchor, constant: 3),
            path.leadingAnchor.constraint(equalTo: imageBox.leadingAnchor),
            path.trailingAnchor.constraint(equalTo: imageBox.trailingAnchor),
            choose.topAnchor.constraint(greaterThanOrEqualTo: path.bottomAnchor, constant: 10),
            choose.leadingAnchor.constraint(equalTo: imageBox.leadingAnchor),
            choose.bottomAnchor.constraint(equalTo: imageBox.bottomAnchor),
            reset.leadingAnchor.constraint(equalTo: choose.trailingAnchor, constant: 8),
            reset.centerYAnchor.constraint(equalTo: choose.centerYAnchor)
        ])

        let colorBox = NSView()
        colorBox.translatesAutoresizingMaskIntoConstraints = false
        let colorPreview = SurfaceView(frame: .zero)
        colorPreview.radius = 8
        colorPreview.translatesAutoresizingMaskIntoConstraints = false
        let colorReadout = makeLabel("—", size: 12, weight: .medium)
        let morandiLabel = makeLabel("莫兰迪", size: 11, weight: .semibold, color: .secondaryLabelColor)
        let commonLabel = makeLabel("常用", size: 11, weight: .semibold, color: .secondaryLabelColor)
        let (morandiGrid, morandiSwatches) = makeSwatchGrid(morandiColors, mode: mode)
        let (commonGrid, commonSwatches) = makeSwatchGrid(commonColors, mode: mode)
        let customLabel = makeLabel("自定义", size: 11, color: .secondaryLabelColor)
        let colorWell = NSColorWell(frame: .zero)
        colorWell.translatesAutoresizingMaskIntoConstraints = false
        colorWell.tag = mode.rawValue
        colorWell.target = self
        colorWell.action = #selector(colorWellChanged(_:))
        colorWell.widthAnchor.constraint(equalToConstant: 48).isActive = true
        colorWell.heightAnchor.constraint(equalToConstant: 24).isActive = true
        for view in [colorPreview, colorReadout, morandiLabel, morandiGrid,
                     commonLabel, commonGrid, customLabel, colorWell] {
            colorBox.addSubview(view)
        }
        NSLayoutConstraint.activate([
            colorPreview.topAnchor.constraint(equalTo: colorBox.topAnchor),
            colorPreview.leadingAnchor.constraint(equalTo: colorBox.leadingAnchor),
            colorPreview.trailingAnchor.constraint(equalTo: colorBox.trailingAnchor),
            colorPreview.heightAnchor.constraint(equalToConstant: 78),
            colorReadout.topAnchor.constraint(equalTo: colorPreview.bottomAnchor, constant: 9),
            colorReadout.leadingAnchor.constraint(equalTo: colorBox.leadingAnchor),
            colorReadout.trailingAnchor.constraint(equalTo: colorBox.trailingAnchor),
            morandiLabel.topAnchor.constraint(equalTo: colorReadout.bottomAnchor, constant: 11),
            morandiLabel.leadingAnchor.constraint(equalTo: colorBox.leadingAnchor),
            morandiGrid.topAnchor.constraint(equalTo: morandiLabel.bottomAnchor, constant: 6),
            morandiGrid.centerXAnchor.constraint(equalTo: colorBox.centerXAnchor),
            commonLabel.topAnchor.constraint(equalTo: morandiGrid.bottomAnchor, constant: 10),
            commonLabel.leadingAnchor.constraint(equalTo: colorBox.leadingAnchor),
            commonGrid.topAnchor.constraint(equalTo: commonLabel.bottomAnchor, constant: 6),
            commonGrid.centerXAnchor.constraint(equalTo: colorBox.centerXAnchor),
            customLabel.centerYAnchor.constraint(equalTo: colorWell.centerYAnchor),
            customLabel.leadingAnchor.constraint(equalTo: colorBox.leadingAnchor),
            colorWell.topAnchor.constraint(equalTo: commonGrid.bottomAnchor, constant: 10),
            colorWell.trailingAnchor.constraint(equalTo: colorBox.trailingAnchor)
        ])

        for view in [title, badge, segment, imageBox, colorBox] { container.addSubview(view) }
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: container.topAnchor, constant: 16),
            title.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 18),
            badge.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            badge.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -18),
            segment.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 10),
            segment.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 18),
            segment.widthAnchor.constraint(equalToConstant: 140),
            imageBox.topAnchor.constraint(equalTo: segment.bottomAnchor, constant: 12),
            imageBox.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 18),
            imageBox.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -18),
            imageBox.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -18),
            colorBox.topAnchor.constraint(equalTo: imageBox.topAnchor),
            colorBox.leadingAnchor.constraint(equalTo: imageBox.leadingAnchor),
            colorBox.trailingAnchor.constraint(equalTo: imageBox.trailingAnchor),
            colorBox.bottomAnchor.constraint(equalTo: imageBox.bottomAnchor)
        ])
        return Card(container: container, title: title, badge: badge, segment: segment,
                    imageBox: imageBox, colorBox: colorBox, preview: preview,
                    name: name, meta: meta, path: path, choose: choose, reset: reset,
                    colorPreview: colorPreview, colorReadout: colorReadout,
                    swatches: morandiSwatches + commonSwatches, colorWell: colorWell)
    }

    private func build() {
        let title = makeLabel("明暗壁纸 · 选择背景", size: 20, weight: .semibold, songti: true)
        let subtitle = makeLabel("分别指定浅色与深色模式的桌面背景；可选图片或纯色，系统外观切换时自动更替。",
                                 size: 12, color: .secondaryLabelColor)
        let appearance = makeLabel(initialDark ? "当前：深色模式 · 使用右栏" : "当前：浅色模式 · 使用左栏",
                                   size: 11, color: accentColor)
        let line = NSBox()
        line.boxType = .separator
        line.translatesAutoresizingMaskIntoConstraints = false

        lightCard = makeCard(.light)
        darkCard = makeCard(.dark)
        let cards = NSStackView(views: [lightCard.container, darkCard.container])
        cards.orientation = .horizontal
        cards.distribution = .fillEqually
        cards.spacing = 20
        cards.translatesAutoresizingMaskIntoConstraints = false

        let swap = makeButton("⇄ 对调两侧设置", action: #selector(swapImages(_:)), target: self)
        swap.setContentHuggingPriority(.required, for: .horizontal)
        status = makeLabel("更改需点击「保存并应用」才会生效", size: 11, color: .secondaryLabelColor)
        status.alignment = .right
        status.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let cancel = makeButton("取消", action: #selector(cancel(_:)), target: self)
        cancel.keyEquivalent = "\u{1b}"
        cancel.setContentHuggingPriority(.required, for: .horizontal)
        let save = makeButton("保存并应用", action: #selector(save(_:)), target: self)
        save.keyEquivalent = "\r"
        save.setContentHuggingPriority(.required, for: .horizontal)
        save.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let footer = NSView()
        footer.translatesAutoresizingMaskIntoConstraints = false
        for view in [swap, status!, cancel, save] as [NSView] { footer.addSubview(view) }
        NSLayoutConstraint.activate([
            swap.leadingAnchor.constraint(equalTo: footer.leadingAnchor),
            swap.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            status.leadingAnchor.constraint(equalTo: swap.trailingAnchor, constant: 18),
            status.trailingAnchor.constraint(equalTo: cancel.leadingAnchor, constant: -18),
            status.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            cancel.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            save.leadingAnchor.constraint(equalTo: cancel.trailingAnchor, constant: 12),
            save.trailingAnchor.constraint(equalTo: footer.trailingAnchor),
            save.centerYAnchor.constraint(equalTo: footer.centerYAnchor)
        ])

        let root = SurfaceView(frame: NSRect(x: 0, y: 0, width: 920, height: 612))
        root.fill = paperColor
        for view in [title, subtitle, appearance, line, cards, footer] { root.addSubview(view) }
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: root.topAnchor, constant: 24),
            title.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 28),
            appearance.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            appearance.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -28),
            subtitle.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 6),
            subtitle.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 28),
            subtitle.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -28),
            line.topAnchor.constraint(equalTo: subtitle.bottomAnchor, constant: 16),
            line.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 28),
            line.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -28),
            cards.topAnchor.constraint(equalTo: line.bottomAnchor, constant: 20),
            cards.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 28),
            cards.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -28),
            cards.heightAnchor.constraint(equalToConstant: 420),
            footer.topAnchor.constraint(equalTo: cards.bottomAnchor, constant: 20),
            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 28),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -28),
            footer.heightAnchor.constraint(equalToConstant: 28)
        ])

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 640),
                          styleMask: [.titled, .closable, .miniaturizable],
                          backing: .buffered, defer: false)
        window.title = "明暗壁纸"
        window.backgroundColor = paperColor
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 880, height: 600)
        window.contentView = root
        window.delegate = self
        window.center()
    }

    // MARK: 数据

    private func url(for mode: Mode) -> URL { mode == .light ? lightURL : darkURL }
    private func card(for mode: Mode) -> Card { mode == .light ? lightCard : darkCard }
    private func backgroundMode(for which: Mode) -> BackgroundMode { which == .light ? lightMode : darkMode }
    private func color(for which: Mode) -> String { which == .light ? lightColor : darkColor }

    private func applyMode(_ which: Mode) {
        let card = self.card(for: which)
        let selected = backgroundMode(for: which)
        card.segment.selectedSegment = selected.rawValue
        card.imageBox.isHidden = selected == .color
        card.colorBox.isHidden = selected == .image
    }

    private func reloadColor(_ which: Mode) {
        let card = self.card(for: which)
        let value = color(for: which)
        card.colorPreview.fill = nsColor(value) ?? .controlBackgroundColor
        card.colorReadout.stringValue = "\(colorName(value))  #\(value)"
        card.colorReadout.toolTip = "#\(value)"
        for swatch in card.swatches { swatch.selected = (swatch.hex == value) }
        card.colorWell.color = nsColor(value) ?? .white
    }

    private func chooseColor(_ hex: String, for which: Mode) {
        guard let value = normalizedHex(hex) else { return }
        if which == .light { lightColor = value } else { darkColor = value }
        reloadColor(which)
        status.stringValue = "已选择\(colorName(value)) #\(value)，尚未保存"
    }

    @objc private func modeChanged(_ sender: NSSegmentedControl) {
        guard let which = Mode(rawValue: sender.tag),
              let selected = BackgroundMode(rawValue: sender.selectedSegment) else { return }
        if which == .light { lightMode = selected } else { darkMode = selected }
        applyMode(which)
        status.stringValue = "已切换到\(selected == .image ? "图片" : "纯色")背景，尚未保存"
    }

    @objc private func colorWellChanged(_ sender: NSColorWell) {
        guard let which = Mode(rawValue: sender.tag), let hex = hexString(sender.color) else { return }
        chooseColor(hex, for: which)
    }

    private func readableImage(_ url: URL) -> Bool {
        guard imageExtensions.contains(url.pathExtension.lowercased()),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
        return CGImageSourceGetCount(source) > 0
    }

    private func reload(_ mode: Mode) {
        let url = self.url(for: mode)
        let card = self.card(for: mode)
        let image = NSImage(contentsOfFile: url.path)
        card.preview.image = image
        card.name.stringValue = fm.fileExists(atPath: url.path) ? url.lastPathComponent : "（文件不存在）"
        var pixels = ""
        if let rep = image?.representations.first(where: { $0.pixelsWide > 0 && $0.pixelsHigh > 0 }) {
            pixels = "\(rep.pixelsWide) × \(rep.pixelsHigh) 像素 · "
        }
        var bytes: Int64 = 0
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let number = attrs[.size] as? NSNumber { bytes = number.int64Value }
        card.meta.stringValue = bytes > 0
            ? pixels + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            : "无法读取图片信息"
        card.path.stringValue = url.path
        card.path.toolTip = url.path
        card.container.toolTip = url.path
        if image == nil, backgroundMode(for: mode) == .image {
            status.stringValue = "提示：\(url.lastPathComponent) 无法生成预览，请确认文件格式"
        }
    }

    private func assign(_ url: URL, to mode: Mode) {
        let standardized = url.standardizedFileURL
        guard readableImage(standardized) else {
            status.stringValue = "不支持的图片格式：\(standardized.lastPathComponent)"
            return
        }
        if mode == .light { lightURL = standardized } else { darkURL = standardized }
        if backgroundMode(for: mode) == .color {
            if mode == .light { lightMode = .image } else { darkMode = .image }
            applyMode(mode)
        }
        reload(mode)
        status.stringValue = "已选择「\(standardized.lastPathComponent)」，尚未保存"
    }

    // MARK: 动作

    @objc private func chooseImage(_ sender: NSButton) {
        let mode = Mode(rawValue: sender.tag) ?? .light
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = true
        panel.allowedContentTypes = [UTType.image]
        panel.message = "选择\(mode == .light ? "浅色模式「昼」" : "深色模式「夜」")使用的桌面图片"
        panel.prompt = "选用"
        let current = url(for: mode).deletingLastPathComponent()
        if fm.fileExists(atPath: current.path) { panel.directoryURL = current }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let picked = panel.url else { return }
            self?.assign(picked, to: mode)
        }
    }

    @objc private func resetImage(_ sender: NSButton) {
        let mode = Mode(rawValue: sender.tag) ?? .light
        assign(URL(fileURLWithPath: mode == .light ? defaultLight : defaultDark), to: mode)
    }

    @objc private func swapImages(_ sender: NSButton) {
        let previousLight = lightURL
        lightURL = darkURL
        darkURL = previousLight
        let previousLightColor = lightColor
        lightColor = darkColor
        darkColor = previousLightColor
        let previousLightMode = lightMode
        lightMode = darkMode
        darkMode = previousLightMode
        reload(.light)
        reload(.dark)
        reloadColor(.light)
        reloadColor(.dark)
        applyMode(.light)
        applyMode(.dark)
        status.stringValue = "两侧设置已对调，尚未保存"
    }

    @objc private func cancel(_ sender: NSButton) { window.close() }

    @objc private func save(_ sender: NSButton) {
        let light = normalized(lightURL.path)
        let dark = normalized(darkURL.path)
        if lightMode == .image {
            guard fm.fileExists(atPath: light), readableImage(URL(fileURLWithPath: light)) else {
                status.stringValue = "浅色图片不可读取，请重新选择后再保存"
                return
            }
        }
        if darkMode == .image {
            guard fm.fileExists(atPath: dark), readableImage(URL(fileURLWithPath: dark)) else {
                status.stringValue = "深色图片不可读取，请重新选择后再保存"
                return
            }
        }
        let lightHex = lightMode == .color ? normalizedHex(lightColor) : nil
        let darkHex = darkMode == .color ? normalizedHex(darkColor) : nil
        if lightMode == .color && lightHex == nil {
            status.stringValue = "浅色色值无效，请重新选择"
            return
        }
        if darkMode == .color && darkHex == nil {
            status.stringValue = "深色色值无效，请重新选择"
            return
        }
        do {
            try writeConfig(Config(light: light, dark: dark,
                                   lightColor: lightHex, darkColor: darkHex))
            note("图形界面更新背景：浅色 \(describeBackground(lightHex, path: light))、"
                 + "深色 \(describeBackground(darkHex, path: dark))", echo: false)
            owner?.apply(reason: "图形界面更新", force: true)
            DistributedNotificationCenter.default().post(name: configChangedNotification, object: nil)
            status.stringValue = "已保存并应用，桌面正在更新…"
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.window.close()
            }
        } catch {
            status.stringValue = "保存失败：\(error.localizedDescription)"
        }
    }

    func windowWillClose(_ notification: Notification) {
        owner?.picker = nil
        if exitOnClose {
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }
}

// MARK: - 核心引擎

private final class Engine: NSObject {

    private var lastKey: String?
    private var observation: NSKeyValueObservation?
    private var statusItem: NSStatusItem?
    private var statusCheckTimer: Timer?
    private var headerItem: NSMenuItem?
    var picker: PickerPanel?

    /// 系统当前有效外观。全局偏好与 AppKit 有效外观交叉取值，兼容「自动」模式。
    func isDark() -> Bool {
        CFPreferencesAppSynchronize(kCFPreferencesAnyApplication)
        var preferenceDark = false
        if let value = CFPreferencesCopyAppValue("AppleInterfaceStyle" as CFString,
                                                 kCFPreferencesAnyApplication) as? String {
            preferenceDark = (value == "Dark")
        }
        let effectiveDark = NSApplication.shared.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return preferenceDark || effectiveDark
    }

    /// 按当前外观设置全部显示器壁纸。相同目标不重复写入。
    func apply(reason: String, force: Bool = false) {
        guard let config = readConfig() else {
            note("未找到配置，跳过：\(configPath)", echo: false)
            return
        }
        let dark = isDark()
        let wallpaperURL = targetURL(for: config, dark: dark)
        let target = wallpaperURL.path
        let key = "\(dark ? "dark" : "light")|\(target)"
        if !force, key == lastKey { return }

        guard fm.fileExists(atPath: target) else {
            note("壁纸文件不存在，跳过：\(target)")
            return
        }

        let url = wallpaperURL
        var succeeded = 0
        for screen in NSScreen.screens {
            do {
                try NSWorkspace.shared.setDesktopImageURL(url, for: screen, options: [:])
                succeeded += 1
            } catch {
                note("设置壁纸失败：\(error.localizedDescription)")
            }
        }
        lastKey = key
        note("\(reason) → \(dark ? "深色「夜」" : "浅色「昼」")，\(succeeded)/\(NSScreen.screens.count) 块屏幕，\(target)",
             echo: reason != "启动")
        statusItem?.button?.title = dark ? "夜" : "昼"
        statusItem?.button?.toolTip = "明暗壁纸 · 当前\(dark ? "深色" : "浅色")"
        headerItem?.title = "明暗壁纸 · 当前\(dark ? "深色「夜」" : "浅色「昼」")"
    }

    /// 临时设为浅色壁纸再恢复，用于验证系统接口可用而不改变最终桌面。
    func verify() {
        guard let config = readConfig() else {
            print("尚未配置壁纸，请先执行 setup。\n")
            return
        }
        let screens = NSScreen.screens
        let dark = isDark()
        let light = targetURL(for: config, dark: false)
        var readable = false
        do {
            for screen in screens {
                try NSWorkspace.shared.setDesktopImageURL(light, for: screen, options: [:])
            }
            usleep(400_000)
            readable = screens.allSatisfy {
                NSWorkspace.shared.desktopImageURL(for: $0)?.path == light.path
            }
        } catch {
            note("验证时设置失败：\(error.localizedDescription)")
        }
        // 壁纸设置由系统异步落盘，等待后再覆盖，避免两次请求竞争。
        usleep(400_000)
        let expected = targetURL(for: config, dark: dark)
        for screen in screens {
            try? NSWorkspace.shared.setDesktopImageURL(expected, for: screen, options: [:])
        }
        usleep(400_000)
        print(readable
              ? "接口可用：壁纸已成功写入并读回，桌面已恢复为当前外观对应壁纸。\n"
              : "接口写入未完成读回（不影响使用，可能是系统壁纸缓存），桌面已恢复。\n")
        note("接口自检：\(readable ? "通过" : "读回不一致")，桌面已按当前外观复位", echo: false)
    }

    func snapshot() {
        let screens = NSScreen.screens
        let paths = screens.compactMap { NSWorkspace.shared.desktopImageURL(for: $0)?.path }
        do {
            try writeSnapshot(Snapshot(savedAt: stamp(), paths: paths))
            print("已记录 \(paths.count) 块屏幕的原壁纸，卸载时可恢复。\n")
        } catch {
            print("记录原壁纸失败：\(error.localizedDescription)\n")
        }
    }

    func restore() {
        guard let saved = readSnapshot() else {
            print("没有可恢复的原壁纸记录。\n")
            return
        }
        let screens = NSScreen.screens
        var count = 0
        for (index, path) in saved.paths.enumerated() where index < screens.count {
            if fm.fileExists(atPath: path) {
                do {
                    try NSWorkspace.shared.setDesktopImageURL(URL(fileURLWithPath: path),
                                                              for: screens[index], options: [:])
                    count += 1
                } catch {
                    note("恢复壁纸失败：\(error.localizedDescription)")
                }
            }
        }
        print("已恢复 \(count) 块屏幕的原壁纸。\n")
        note("恢复原壁纸 \(count) 块屏幕", echo: false)
    }

    func status() {
        guard let config = readConfig() else {
            print("尚未配置。请先运行 install.command，或执行 setup <浅色图> <深色图>。\n")
            return
        }
        let dark = isDark()
        print("系统外观：\(dark ? "深色" : "浅色")")
        print("浅色背景：\(describeBackground(config.lightColor, path: config.light))")
        print("深色背景：\(describeBackground(config.darkColor, path: config.dark))")
        for (index, screen) in NSScreen.screens.enumerated() {
            let current = NSWorkspace.shared.desktopImageURL(for: screen)?.path ?? "（读取不到）"
            print("屏幕 \(index + 1) 当前：\(current)")
        }
        let configured = fm.fileExists(atPath: plistPath)
        let byLaunchd = launchdLoaded()
        let byApp = otherInstanceRunning()
        let state = byLaunchd ? "启动项已加载，后台运行中"
            : (byApp ? "已由 App 常驻运行（启动项未加载）"
               : (configured ? "配置已写入，当前未运行（下次登录自动恢复）" : "未安装"))
        print("开机自启：\(state)")
        print("日志文件：\(logPath)\n")
    }

    func setup(light: String, dark: String) {
        let lightPath = normalized(light)
        let darkPath = normalized(dark)
        for path in [lightPath, darkPath] where !fm.fileExists(atPath: path) {
            print("文件不存在：\(path)\n")
            return
        }
        do {
            try writeConfig(Config(light: lightPath, dark: darkPath))
            print("配置已写入：\(configPath)")
            print("  浅色 → \(lightPath)")
            print("  深色 → \(darkPath)\n")
            lastKey = nil
            apply(reason: "配置后首次应用", force: true)
            print("")
        } catch {
            print("写入配置失败：\(error.localizedDescription)\n")
        }
    }

    /// 设置纯色背景；传入 "-" 表示清除该模式，回退为图片。
    func setColor(light: String, dark: String) {
        guard let config = readConfig() else {
            print("尚未配置，请先执行 setup。\n")
            return
        }
        let lightValue = light == "-" ? nil : normalizedHex(light)
        let darkValue = dark == "-" ? nil : normalizedHex(dark)
        if light != "-", lightValue == nil { print("浅色色值无效：\(light)\n"); return }
        if dark != "-", darkValue == nil { print("深色色值无效：\(dark)\n"); return }
        do {
            try writeConfig(Config(light: config.light, dark: config.dark,
                                   lightColor: lightValue, darkColor: darkValue))
            print("背景设置已写入：\(configPath)")
            print("  浅色 → \(lightValue.map { "纯色 \(colorName($0)) #\($0)" } ?? config.light)")
            print("  深色 → \(darkValue.map { "纯色 \(colorName($0)) #\($0)" } ?? config.dark)\n")
            lastKey = nil
            apply(reason: "色值配置后首次应用", force: true)
            print("")
        } catch {
            print("写入配置失败：\(error.localizedDescription)\n")
        }
    }

    // MARK: 守护进程

    func start() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(appearanceChanged(_:)),
            name: NSNotification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(configChanged(_:)),
            name: configChangedNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screensChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        observation = app.observe(\.effectiveAppearance, options: [.initial, .new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.apply(reason: "外观变化") }
        }

        setupStatusItem()
        // 兜底：菜单栏在登录/唤醒初期可能尚未就绪，状态项会创建失败或被系统回收。
        // 短延时补建一次，并周期性自检，确保图标始终可见。
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.ensureStatusItem()
        }
        statusCheckTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.ensureStatusItem()
        }
        note("守护进程启动", echo: false)
        apply(reason: "启动", force: true)
    }

    /// 状态项是否仍显示在菜单栏；不在则重建。NSStatusItem 被系统移除后 button.window 为 nil。
    private func ensureStatusItem() {
        if let item = statusItem, item.button?.window != nil { return }
        note("菜单栏图标缺失，正在重建", echo: false)
        if let old = statusItem {
            NSStatusBar.system.removeStatusItem(old)
            statusItem = nil
        }
        setupStatusItem()
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        statusItem?.button?.title = dark ? "夜" : "昼"
        statusItem?.button?.toolTip = "明暗壁纸 · 当前\(dark ? "深色" : "浅色")"
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "◐"
        item.button?.toolTip = "明暗壁纸"
        let menu = NSMenu()
        let header = NSMenuItem(title: "明暗壁纸 · 跟随系统外观", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        headerItem = header
        menu.addItem(NSMenuItem.separator())

        let choose = NSMenuItem(title: "选择背景…", action: #selector(showPickerMenu), keyEquivalent: ",")
        choose.keyEquivalentModifierMask = [.command]
        choose.target = self
        menu.addItem(choose)
        let now = NSMenuItem(title: "立即按当前外观应用", action: #selector(applyNow), keyEquivalent: "")
        now.target = self
        menu.addItem(now)
        let folder = NSMenuItem(title: "打开配置与壁纸目录", action: #selector(openFolder), keyEquivalent: "")
        folder.target = self
        menu.addItem(folder)
        let logs = NSMenuItem(title: "查看运行日志", action: #selector(openLog), keyEquivalent: "")
        logs.target = self
        menu.addItem(logs)

        menu.addItem(NSMenuItem.separator())
        let quitItem = NSMenuItem(title: "退出（本次）", action: #selector(quitNow), keyEquivalent: "")
        quitItem.target = self
        quitItem.toolTip = "停止后台运行，壁纸保持现状；下次登录自动恢复"
        menu.addItem(quitItem)
        let disableItem = NSMenuItem(title: "退出并停用开机自启", action: #selector(quitAndDisable), keyEquivalent: "")
        disableItem.target = self
        disableItem.toolTip = "停止运行并留档移走启动项；需双击 install.command 恢复"
        menu.addItem(disableItem)

        item.menu = menu
        statusItem = item
    }

    @objc private func appearanceChanged(_ notification: Notification) {
        note("收到系统外观变化通知", echo: false)
        apply(reason: "外观变化")
        // 系统偏好落盘可能略晚于通知，补一次校正；apply 自带去重。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.apply(reason: "外观复核")
        }
    }

    @objc private func screensChanged(_ notification: Notification) {
        apply(reason: "显示器变化", force: true)
    }

    /// 打开图形化选图窗口；同一进程内重复调用只把已有窗口前置。
    func showPicker(exitOnClose: Bool) {
        if let existing = picker {
            existing.bringToFront()
            return
        }
        let config = readConfig() ?? Config(light: defaultLight, dark: defaultDark)
        let panel = PickerPanel(owner: self, config: config, isDark: isDark(), exitOnClose: exitOnClose)
        picker = panel
        panel.bringToFront()
    }

    @objc private func showPickerMenu() {
        showPicker(exitOnClose: false)
    }

    @objc private func configChanged(_ notification: Notification) {
        note("收到壁纸配置更新通知", echo: false)
        apply(reason: "配置同步")
    }

    @objc private func applyNow() {
        apply(reason: "手动应用", force: true)
    }

    @objc private func openFolder() {
        NSWorkspace.shared.open(URL(fileURLWithPath: supportDir))
    }

    @objc private func openLog() {
        if !fm.fileExists(atPath: logPath) { fm.createFile(atPath: logPath, contents: nil) }
        NSWorkspace.shared.open(URL(fileURLWithPath: logPath))
    }

    @objc private func quitNow() {
        requestQuit(disable: false)
        NSApplication.shared.terminate(nil)
    }

    @objc private func quitAndDisable() {
        requestQuit(disable: true)
        NSApplication.shared.terminate(nil)
    }
}

// MARK: - 命令入口

@main
private struct AutoWallpaper {

    static func main() {
        // 命令行子命令同样需要 AppKit 应用实例，以取得屏幕列表与有效外观。
        _ = NSApplication.shared
        let args = Array(CommandLine.arguments.dropFirst())
        // 双击 .app 时无命令行参数，直接打开图形化选图窗口；终端调用默认查询状态。
        let command = args.first ?? (Bundle.main.bundleURL.pathExtension == "app" ? "picker" : "status")
        let engine = Engine()

        switch command {
        case "status":
            engine.status()

        case "preview":
            let config = readConfig() ?? Config(light: defaultLight, dark: defaultDark)
            let panel = PickerPanel(owner: engine, config: config, isDark: engine.isDark(), exitOnClose: false)
            let output = args.count >= 2 ? args[1] : supportDir + "/界面预览.png"
            print(panel.renderPreview(to: output)
                  ? "界面预览已生成：\(output)\n"
                  : "界面预览生成失败：当前环境不支持离屏渲染。\n")

        case "setup":
            guard args.count >= 3 else {
                print("用法：AutoWallpaper setup <浅色壁纸路径> <深色壁纸路径>\n")
                return
            }
            engine.setup(light: args[1], dark: args[2])

        case "color":
            guard args.count >= 3 else {
                print("用法：AutoWallpaper color <浅色色值|-> <深色色值|->\n"
                      + "  色值形如 A7B4C2 或 #A7B4C2；传 - 表示该模式回退为图片\n")
                return
            }
            engine.setColor(light: args[1], dark: args[2])

        case "preview-color":
            var config = readConfig() ?? Config(light: defaultLight, dark: defaultDark)
            if config.lightColor == nil { config.lightColor = defaultLightHex }
            if config.darkColor == nil { config.darkColor = defaultDarkHex }
            let panel = PickerPanel(owner: engine, config: config, isDark: engine.isDark(), exitOnClose: false)
            let output = args.count >= 2 ? args[1] : supportDir + "/界面预览-纯色.png"
            print(panel.renderPreview(to: output)
                  ? "纯色模式界面预览已生成：\(output)\n"
                  : "界面预览生成失败：当前环境不支持离屏渲染。\n")

        case "once":
            engine.apply(reason: "手动应用", force: true)

        case "verify":
            engine.verify()

        case "snapshot":
            engine.snapshot()

        case "restore":
            engine.restore()

        case "log":
            if let text = try? String(contentsOfFile: logPath, encoding: .utf8) {
                let lines = text.split(separator: "\n").suffix(30)
                print(lines.joined(separator: "\n") + "\n")
            } else {
                print("暂无日志：\(logPath)\n")
            }

        case "quit":
            requestQuit(disable: false)

        case "quit-disable":
            requestQuit(disable: true)

        case "picker":
            let alreadyRunning = launchdLoaded() || otherInstanceRunning()
            if alreadyRunning {
                NSApplication.shared.setActivationPolicy(.accessory)
            } else {
                // 当前没有后台服务时，本进程同时补位为菜单栏守护进程。
                engine.start()
            }
            engine.showPicker(exitOnClose: alreadyRunning)
            NSApplication.shared.run()

        case "daemon":
            if otherInstanceRunning() {
                print("检测到已有实例在运行，本守护进程正常退出，避免重复常驻。\n")
                return
            }
            engine.start()
            NSApplication.shared.run()

        default:
            print("""
            明暗壁纸 · 可用命令
              status                        查看当前外观、配置与桌面壁纸
              picker                        打开图形化选图窗口（双击 App 默认）
              preview [输出路径]             离屏生成图片模式界面预览图
              preview-color [输出路径]        离屏生成纯色模式界面预览图
              setup <浅色图> <深色图>       指定两张壁纸并立即应用
              color <浅色值|-> <深色值|->    指定两种外观的纯色背景，- 表示回退图片
              once                          按当前外观立即应用一次
              verify                        自检壁纸接口并恢复原桌面
              snapshot / restore            记录 / 恢复安装前的原壁纸
              log                           查看最近 30 条运行日志
              quit                          退出后台运行（下次登录自动恢复）
              quit-disable                  退出并停用开机自启
              daemon                        常驻监听外观变化（由启动项调用）

            """)
        }
    }
}
