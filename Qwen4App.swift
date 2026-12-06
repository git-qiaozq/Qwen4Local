import AppKit

// ================= 路径与基础配置 =================
let home = NSHomeDirectory()
let appSupport = home + "/Library/Application Support/Qwen4Local"
let defaultModelDir = appSupport + "/models"
let prefsFile = appSupport + "/preferences.json"
let repo = "unsloth/Qwen4-35B-A3B-GGUF"
let projectGitHubURL = "https://github.com/git-qiaozq/Qwen4Local"
let modelPrefix = "Qwen4-35B-A3B"

let resDir = Bundle.main.resourceURL?.path ?? (appSupport + "/resources")
let appIconPath = resDir + "/AppIcon.icns"
let logoOnPath = resDir + "/q4-status-on.png"
let logoOffPath = resDir + "/q4-status-off.png"

var modelDir: String = defaultModelDir
var cfgMaxWorkers: Int = 8
var cfgAutoStartMain: Bool = true
var cfgAutoStartSub: Bool = true
var cfgPreferredQuant: String? = nil

struct SvcCfg {
    var name: String
    var port: Int
    var context: Int
}
var cfgMain = SvcCfg(name: "主服务", port: 8080, context: 262144)
var cfgSub  = SvcCfg(name: "子服务", port: 8081, context: 131072)
var cfgFA = true
var cfgKVQ = true
var cfgNGL = 99

func keyFilePath() -> String { modelDir + "/apikey.txt" }
func markerFilePath() -> String { modelDir + "/deployed.json" }
func legacyConfigPath() -> String { modelDir + "/server-config.json" }

struct Quant {
    let folder: String
    let minMemGB: Double
    let shard1Bytes: Int64
    let shard2Bytes: Int64
    let desc: String
    var totalBytes: Int64 { shard1Bytes + shard2Bytes }
    var sizeGB: Double { Double(totalBytes) / 1_000_000_000.0 }
    var modelID: String { "\(modelPrefix)-\(folder)" }
}

let quants: [Quant] = [
    Quant(folder: "UD-Q6_K_XL", minMemGB: 90, shard1Bytes: 30_450_999_392, shard2Bytes: 21_760_487_616, desc: "高精度 · 推荐 ≥90GB"),
    Quant(folder: "UD-Q4_K_XL", minMemGB: 48, shard1Bytes: 24_719_106_144, shard2Bytes: 11_520_258_240, desc: "均衡主力 · 推荐 48–64GB"),
    Quant(folder: "UD-Q3_K_XL", minMemGB: 40, shard1Bytes: 19_360_743_520, shard2Bytes: 11_520_258_240, desc: "省内存版 · 推荐 36–48GB"),
    Quant(folder: "UD-IQ2_XXS", minMemGB: 24, shard1Bytes: 11_876_524_128, shard2Bytes: 11_520_258_240, desc: "轻量入门 · 推荐 24–32GB"),
]

// ================= 配置读写 =================
func loadCfg() {
    let fm = FileManager.default
    try? fm.createDirectory(atPath: appSupport, withIntermediateDirectories: true)
    // 先读全局偏好（含自定义模型目录）
    if let d = try? Data(contentsOf: URL(fileURLWithPath: prefsFile)),
       let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
        if let md = j["model_dir"] as? String, !md.isEmpty { modelDir = md }
        cfgMaxWorkers = j["max_workers"] as? Int ?? 8
        cfgAutoStartMain = j["auto_start_main"] as? Bool ?? true
        cfgAutoStartSub = j["auto_start_sub"] as? Bool ?? true
        cfgPreferredQuant = j["preferred_quant"] as? String
        if let m = j["main"] as? [String: Any] {
            cfgMain.port = m["port"] as? Int ?? 8080
            cfgMain.context = m["context"] as? Int ?? 262144
        }
        if let s = j["sub"] as? [String: Any] {
            cfgSub.port = s["port"] as? Int ?? 8081
            cfgSub.context = s["context"] as? Int ?? 131072
        }
        cfgFA = j["flash_attn"] as? Bool ?? true
        cfgKVQ = j["kv_quant"] as? Bool ?? true
        cfgNGL = j["gpu_layers"] as? Int ?? 99
        return
    }
    // 兼容旧版 server-config.json
    if let d = try? Data(contentsOf: URL(fileURLWithPath: legacyConfigPath())),
       let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
        if let m = j["main"] as? [String: Any] {
            cfgMain.port = m["port"] as? Int ?? 8080
            cfgMain.context = m["context"] as? Int ?? 262144
        }
        if let s = j["sub"] as? [String: Any] {
            cfgSub.port = s["port"] as? Int ?? 8081
            cfgSub.context = s["context"] as? Int ?? 131072
        }
        cfgFA = j["flash_attn"] as? Bool ?? true
        cfgKVQ = j["kv_quant"] as? Bool ?? true
        cfgNGL = j["gpu_layers"] as? Int ?? 99
    }
}

func saveCfg() {
    let fm = FileManager.default
    try? fm.createDirectory(atPath: appSupport, withIntermediateDirectories: true)
    try? fm.createDirectory(atPath: modelDir, withIntermediateDirectories: true)
    var j: [String: Any] = [
        "model_dir": modelDir,
        "max_workers": cfgMaxWorkers,
        "auto_start_main": cfgAutoStartMain,
        "auto_start_sub": cfgAutoStartSub,
        "main": ["port": cfgMain.port, "context": cfgMain.context],
        "sub":  ["port": cfgSub.port,  "context": cfgSub.context],
        "flash_attn": cfgFA,
        "kv_quant": cfgKVQ,
        "gpu_layers": cfgNGL
    ]
    if let pq = cfgPreferredQuant { j["preferred_quant"] = pq }
    if let d = try? JSONSerialization.data(withJSONObject: j, options: .prettyPrinted) {
        try? d.write(to: URL(fileURLWithPath: prefsFile))
        try? d.write(to: URL(fileURLWithPath: legacyConfigPath()))
    }
}

// ================= 环境与工具链探测 =================
func findServerBin() -> String {
    let candidates = [
        resDir + "/llama-server",
        appSupport + "/bin/llama-server",
        home + "/bdmx/llama.cpp-bin/llama-b12992/llama-server"
    ]
    return candidates.first { FileManager.default.fileExists(atPath: $0) } ?? candidates[1]
}

func findPythonBin() -> String {
    let candidates = [
        "/opt/homebrew/bin/python3",
        "/Library/Frameworks/Python.framework/Versions/Current/bin/python3",
        "/Library/Frameworks/Python.framework/Versions/3.14/bin/python3",
        "/Library/Frameworks/Python.framework/Versions/3.13/bin/python3",
        "/Library/Frameworks/Python.framework/Versions/3.12/bin/python3",
        "/usr/local/bin/python3",
        "/usr/bin/python3"
    ]
    return candidates.first { FileManager.default.fileExists(atPath: $0) } ?? "/usr/bin/python3"
}

func findMsBin() -> String {
    let candidates = [
        home + "/Library/Python/3.14/bin/modelscope",
        home + "/Library/Python/3.13/bin/modelscope",
        home + "/Library/Python/3.12/bin/modelscope",
        home + "/Library/Python/3.11/bin/modelscope",
        home + "/Library/Python/3.10/bin/modelscope",
        home + "/Library/Python/3.9/bin/modelscope",
        "/opt/homebrew/bin/modelscope",
        "/Library/Frameworks/Python.framework/Versions/Current/bin/modelscope",
        "/Library/Frameworks/Python.framework/Versions/3.14/bin/modelscope",
        "/Library/Frameworks/Python.framework/Versions/3.13/bin/modelscope",
        "/Library/Frameworks/Python.framework/Versions/3.12/bin/modelscope",
        "/usr/local/bin/modelscope",
        home + "/.local/bin/modelscope"
    ]
    return candidates.first { FileManager.default.fileExists(atPath: $0) } ?? candidates[0]
}

func bootstrapTools(log: ((String) -> Void)? = nil) -> String? {
    let fm = FileManager.default
    try? fm.createDirectory(atPath: appSupport, withIntermediateDirectories: true)
    let legacy = home + "/bdmx/models/qwen4-35b"
    if modelDir == defaultModelDir && fm.fileExists(atPath: legacy + "/deployed.json") && !fm.fileExists(atPath: modelDir) {
        try? fm.createSymbolicLink(atPath: modelDir, withDestinationPath: legacy)
    }
    try? fm.createDirectory(atPath: modelDir, withIntermediateDirectories: true)
    try? fm.createDirectory(atPath: appSupport + "/bin", withIntermediateDirectories: true)

    let sb = findServerBin()
    let needLlama = !fm.fileExists(atPath: sb) ||
        (sb == appSupport + "/bin/llama-server" && !fm.fileExists(atPath: appSupport + "/bin/libllama.dylib"))
    if needLlama {
        log?("未检测到完整 llama-server，正在从 GitHub 下载预编译推理引擎 (约 17 MB)…")
        let dst = appSupport + "/bin/llama.tar.gz"
        let dlURL = "https://github.com/ggml-org/llama.cpp/releases/download/b12992/llama-b12992-bin-macos-arm64.tar.gz"
        if !fm.fileExists(atPath: dst) {
            let c = Process(); c.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            c.arguments = ["-fSL", "--retry", "3", "-o", dst, dlURL]
            try? c.run(); c.waitUntilExit()
            if c.terminationStatus != 0, let url = URL(string: dlURL) {
                try? fm.removeItem(atPath: dst)
                try? Data(contentsOf: url).write(to: URL(fileURLWithPath: dst))
            }
        }
        if fm.fileExists(atPath: dst) {
            log?("正在解压 llama-server 及 Metal 动态库…")
            let t = Process(); t.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            t.arguments = ["-xzf", dst, "-C", appSupport + "/bin", "--strip-components", "1"]
            try? t.run(); t.waitUntilExit()
            if t.terminationStatus == 0 {
                try? fm.removeItem(atPath: dst)
                let x = Process(); x.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
                x.arguments = ["-cr", appSupport + "/bin"]
                try? x.run(); x.waitUntilExit()
            }
        }
    }
    if !fm.fileExists(atPath: findServerBin()) { return "llama-server 未找到，且自动下载失败（请检查网络）" }
    log?("推理引擎就绪：\(findServerBin())")

    if !fm.fileExists(atPath: findMsBin()) {
        let py = findPythonBin()
        log?("未检测到 modelscope CLI，正在通过 \(py) 安装…")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", "\"\(py)\" -m pip install --user -q modelscope || \"\(py)\" -m pip install --user --break-system-packages -q modelscope"]
        try? p.run(); p.waitUntilExit()
    }
    if !fm.fileExists(atPath: findMsBin()) { return "modelscope 工具安装失败（需要 python3 + pip）" }
    log?("ModelScope 工具就绪：\(findMsBin())")
    return nil
}

// ================= 系统信息与文件度量 =================
func baseURL(_ port: Int) -> String { "http://127.0.0.1:\(port)" }
func apiURL(_ port: Int) -> String { baseURL(port) + "/v1" }

func chipName() -> String {
    let out = Pipe(); let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/sysctl")
    p.arguments = ["-n", "machdep.cpu.brand_string"]
    p.standardOutput = out; try? p.run(); p.waitUntilExit()
    return String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? "?"
}

func unifiedMemoryGB() -> Double {
    let out = Pipe(); let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/sysctl")
    p.arguments = ["-n", "hw.memsize"]
    p.standardOutput = out; try? p.run(); p.waitUntilExit()
    let b = Double(String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? "0") ?? 0
    return b / 1_073_741_824.0
}

func availableDiskBytes(at path: String) -> Int64 {
    let fm = FileManager.default
    var checkPath = path
    while !fm.fileExists(atPath: checkPath) && checkPath != "/" && !checkPath.isEmpty {
        checkPath = (checkPath as NSString).deletingLastPathComponent
    }
    let url = URL(fileURLWithPath: checkPath.isEmpty ? "/" : checkPath)
    if let vals = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
       let cap = vals.volumeAvailableCapacityForImportantUsage, cap > 0 {
        return cap
    }
    if let attrs = try? fm.attributesOfFileSystem(forPath: url.path),
       let free = attrs[.systemFreeSize] as? NSNumber {
        return free.int64Value
    }
    return 0
}

func fmtBytes(_ b: Int64) -> String {
    if b >= 1_000_000_000 {
        return String(format: "%.2f GB", Double(b) / 1_000_000_000.0)
    } else if b >= 1_000_000 {
        return String(format: "%.1f MB", Double(b) / 1_000_000.0)
    } else if b > 0 {
        return String(format: "%.0f KB", Double(b) / 1_000.0)
    }
    return "0 B"
}

func fmtETA(_ sec: Double) -> String {
    guard sec.isFinite && sec > 0 else { return "计算中…" }
    let s = Int(sec.rounded())
    if s >= 3600 {
        return String(format: "约 %d 小时 %02d 分", s / 3600, (s % 3600) / 60)
    } else if s >= 60 {
        return String(format: "约 %d 分 %02d 秒", s / 60, s % 60)
    }
    return "约 \(max(1, s)) 秒"
}

func isAppleSilicon() -> Bool { chipName().contains("Apple") }
func recommendedQuant() -> Quant? { quants.first(where: { unifiedMemoryGB() >= $0.minMemGB }) }

func shardPaths(_ q: Quant) -> [String] {
    [modelDir + "/\(q.folder)-00001-of-00002.gguf", modelDir + "/\(q.folder)-00002-of-00002.gguf"]
}

func fileSize(_ path: String) -> Int64 {
    ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? 0
}

func shardBytesOnDisk(_ q: Quant, index: Int) -> (bytes: Int64, complete: Bool) {
    let n = String(format: "%05d", index + 1)
    let expected = index == 0 ? q.shard1Bytes : q.shard2Bytes
    let finalPath = shardPaths(q)[index]
    let finalSz = fileSize(finalPath)
    if finalSz >= Int64(Double(expected) * 0.98) {
        return (finalSz, true)
    }
    let subDir = modelDir + "/\(q.folder)"
    let directCandidates = [
        "\(subDir)/\(modelPrefix)-\(q.folder)-\(n)-of-00002.gguf",
        "\(subDir)/\(q.folder)-\(n)-of-00002.gguf"
    ]
    for c in directCandidates {
        let sz = fileSize(c)
        if sz >= Int64(Double(expected) * 0.98) { return (sz, true) }
        if sz > 0 { return (sz, false) }
    }
    // 检查 .incomplete 或临时分片
    var best: Int64 = finalSz
    if let items = try? FileManager.default.contentsOfDirectory(atPath: subDir) {
        for item in items where item.contains("\(n)-of-00002") {
            let sz = fileSize(subDir + "/" + item)
            if sz > best { best = sz }
        }
    }
    return (best, false)
}

func quantDownloaded(_ q: Quant) -> Bool {
    shardBytesOnDisk(q, index: 0).complete && shardBytesOnDisk(q, index: 1).complete
}

func quantPartialBytes(_ q: Quant) -> Int64 {
    shardBytesOnDisk(q, index: 0).bytes + shardBytesOnDisk(q, index: 1).bytes
}

func loadOrCreateKey() -> String {
    let kf = keyFilePath()
    if let s = try? String(contentsOfFile: kf, encoding: .utf8), !s.isEmpty {
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    try? FileManager.default.createDirectory(atPath: modelDir, withIntermediateDirectories: true)
    var raw = [UInt8](repeating: 0, count: 24)
    _ = SecRandomCopyBytes(kSecRandomDefault, raw.count, &raw)
    let key = "sk-local-" + raw.map { String(format: "%02x", $0) }.joined()
    try? key.write(toFile: kf, atomically: true, encoding: .utf8)
    return key
}

func serverRunning(_ port: Int) -> Bool {
    guard let url = URL(string: baseURL(port) + "/health") else { return false }
    var ok = false
    let sem = DispatchSemaphore(value: 0)
    var req = URLRequest(url: url); req.timeoutInterval = 1.8
    URLSession.shared.dataTask(with: req) { _, resp, _ in
        ok = (resp as? HTTPURLResponse)?.statusCode == 200
        sem.signal()
    }.resume()
    sem.wait()
    return ok
}

let serverLaunchLock = NSLock()
var applicationIsQuitting = false

func launchServer(_ q: Quant, cfg: SvcCfg) {
    guard !serverRunning(cfg.port) else { return }
    let key = loadOrCreateKey()
    let fa = cfgFA ? "-fa on " : ""
    let kvq = cfgKVQ ? "-ctk q8_0 -ctv q8_0 " : ""
    let sb = findServerBin()
    let script = """
    nohup "\(sb)" -m "\(modelDir)/\(q.folder)-00001-of-00002.gguf" -c \(cfg.context) \(fa)\(kvq)-ngl \(cfgNGL) \
      --host 127.0.0.1 --port \(cfg.port) --alias \(q.modelID) --api-key "\(key)" >/tmp/qwen4-\(cfg.port).log 2>&1 &
    """
    serverLaunchLock.lock()
    defer { serverLaunchLock.unlock() }
    // 退出清理与启动必须互斥，避免服务在退出检查之后才落盘启动。
    guard !applicationIsQuitting else { return }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/bash")
    p.arguments = ["-c", script]
    do {
        try p.run()
        // 等启动 shell 返回，保证随后的退出清理一定能看到已拉起的进程。
        p.waitUntilExit()
    } catch {}
}

func serverProcessIDs(_ port: Int) -> [pid_t] {
    let out = Pipe()
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    // 只清理本应用的 Qwen4 服务，避免误杀同端口上的其他 llama-server。
    p.arguments = ["-f", "(^|/)llama-server( |$).*--port \(port)( |$).*--alias \(modelPrefix)-"]
    p.standardOutput = out
    do {
        try p.run()
        p.waitUntilExit()
    } catch {
        return []
    }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    return String(data: data, encoding: .utf8)?
        .split(whereSeparator: \.isNewline)
        .compactMap { pid_t($0) } ?? []
}

func killServer(_ port: Int) {
    for pid in serverProcessIDs(port) {
        kill(pid, SIGTERM)
    }
}

func stopAllServersAndWait() {
    let ports = Set([cfgMain.port, cfgSub.port])
    let pids = Set(ports.flatMap { serverProcessIDs($0) })
    for pid in pids {
        kill(pid, SIGTERM)
    }

    // 给 llama-server 释放模型与 KV Cache 的机会，超时后再强制结束。
    let deadline = Date().addingTimeInterval(5)
    while Date() < deadline {
        let remaining = pids.filter { kill($0, 0) == 0 }
        if remaining.isEmpty { return }
        Thread.sleep(forTimeInterval: 0.1)
    }
    for pid in pids where kill(pid, 0) == 0 {
        kill(pid, SIGKILL)
    }
}

func copyPB(_ s: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(s, forType: .string)
}

// ================= 图标绘制（Dock 同款图标 + 状态角标） =================
enum MenuRunState { case allOff, partial, allOn }

func dockMenuIcon(_ state: MenuRunState, size: CGFloat = 19) -> NSImage? {
    let base = NSImage(contentsOfFile: appIconPath) ?? NSApp.applicationIconImage
    guard let srcImg = base else { return nil }
    let out = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
        NSGraphicsContext.current?.imageInterpolation = .high
        let sw = srcImg.size.width, sh = srcImg.size.height
        // 裁去 AppIcon 外圈透明留白，使菜单栏图标饱满清晰、与相邻应用图标视觉等高
        let crop = NSRect(x: sw * 0.048, y: sh * 0.048, width: sw * 0.904, height: sh * 0.904)
        srcImg.draw(in: rect, from: crop, operation: .sourceOver, fraction: 1.0)
        if state != .allOff {
            let dot: CGFloat = 6.2
            let badgeRect = NSRect(x: rect.maxX - dot - 0.3, y: 0.3, width: dot, height: dot)
            let ringRect = badgeRect.insetBy(dx: -1.0, dy: -1.0)
            NSColor.black.withAlphaComponent(0.7).setFill()
            NSBezierPath(ovalIn: ringRect).fill()
            (state == .allOn ? NSColor.systemGreen : NSColor.systemOrange).setFill()
            NSBezierPath(ovalIn: badgeRect).fill()
        }
        return true
    }
    out.isTemplate = false
    return out
}

func githubMenuIcon(size: CGFloat = 15) -> NSImage? {
    guard let img = NSImage(contentsOfFile: resDir + "/github-icon.png") else { return nil }
    img.size = NSSize(width: size, height: size)
    img.isTemplate = true
    return img
}

func menuSymbol(_ name: String, color: NSColor? = nil) -> NSImage? {
    var config = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)
    if let color = color {
        config = config.applying(.init(paletteColors: [color]))
    }
    let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
    image?.isTemplate = color == nil
    return image
}

func statusDotImage(_ on: Bool, size: CGFloat = 18) -> NSImage {
    return NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
        let outer = rect.insetBy(dx: 2, dy: 2)
        let inner = rect.insetBy(dx: 4.5, dy: 4.5)
        if on {
            NSColor.systemGreen.withAlphaComponent(0.22).setFill()
            NSBezierPath(ovalIn: outer).fill()
            NSColor.systemGreen.setFill()
            NSBezierPath(ovalIn: inner).fill()
        } else {
            NSColor.secondaryLabelColor.withAlphaComponent(0.18).setFill()
            NSBezierPath(ovalIn: outer).fill()
            NSColor.tertiaryLabelColor.setFill()
            NSBezierPath(ovalIn: inner).fill()
        }
        return true
    }
}

// ================= 界面与控制器 =================
func adaptiveColor(light: NSColor, dark: NSColor) -> NSColor {
    NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
    }
}

final class RoundedView: NSView {
    private let fill: NSColor
    private let stroke: NSColor?

    init(frame: NSRect, fill: NSColor, radius: CGFloat, stroke: NSColor? = nil) {
        self.fill = fill
        self.stroke = stroke
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = radius
        layer?.masksToBounds = true
        refreshColors()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    private func refreshColors() {
        layer?.backgroundColor = fill.cgColor
        layer?.borderColor = stroke?.cgColor
        layer?.borderWidth = stroke == nil ? 0 : 1
    }
}

final class ServiceMenuItemView: NSView {
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let dotView = NSImageView()
    private var dotLeadingConstraint: NSLayoutConstraint!
    private var currentTitle = ""
    private var running = false

    init(title: String, icon: NSImage?, running: Bool) {
        super.init(frame: NSRect(x: 0, y: 0, width: 204, height: 26))
        autoresizingMask = [.width]

        iconView.imageScaling = .scaleProportionallyDown
        titleLabel.font = .menuFont(ofSize: 12.5)
        titleLabel.lineBreakMode = .byTruncatingTail
        for view in [iconView, titleLabel, dotView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        dotLeadingConstraint = dotView.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor, constant: 140)
        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 13),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),
            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 9),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: dotView.leadingAnchor, constant: -8),
            dotLeadingConstraint,
            dotView.centerYAnchor.constraint(equalTo: centerYAnchor),
            dotView.widthAnchor.constraint(equalToConstant: 18),
            dotView.heightAnchor.constraint(equalToConstant: 18)
        ])
        update(title: title, icon: icon, running: running)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func matches(title: String, running: Bool) -> Bool {
        currentTitle == title && self.running == running
    }

    func update(title: String, icon: NSImage?, running: Bool) {
        guard currentTitle != title || self.running != running else { return }
        currentTitle = title
        self.running = running
        iconView.image = icon
        titleLabel.stringValue = title
        let reservedTitle = title.replacingOccurrences(of: #"\(\d+\)$"#, with: "(00000)", options: .regularExpression)
        let font = titleLabel.font ?? NSFont.menuFont(ofSize: 0)
        let reservedWidth = (reservedTitle as NSString).size(withAttributes: [.font: font]).width
        dotLeadingConstraint.constant = ceil(reservedWidth) + 10
        dotView.image = statusDotImage(running, size: 18)
        dotView.toolTip = running ? "运行中" : "已停止"
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let highlighted = enclosingMenuItem?.isHighlighted == true
        if highlighted {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 1), xRadius: 5, yRadius: 5).fill()
        }
        titleLabel.textColor = highlighted ? .selectedMenuItemTextColor : .labelColor
        iconView.contentTintColor = highlighted ? .selectedMenuItemTextColor : .labelColor
    }

    private func performAction() {
        guard let item = enclosingMenuItem, item.isEnabled, let action = item.action else { return }
        item.menu?.cancelTracking()
        _ = NSApp.sendAction(action, to: item.target, from: item)
    }

    override func mouseUp(with event: NSEvent) { performAction() }

    override func keyDown(with event: NSEvent) {
        if [36, 49, 76].contains(event.keyCode) {
            performAction()
        } else {
            super.keyDown(with: event)
        }
    }
}


enum StepState { case pending, running, done, skipped }
func sym(_ s: StepState) -> String {
    switch s {
    case .pending: return "○"
    case .running: return "◐"
    case .done:    return "✓"
    case .skipped: return "»"
    }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    var statusItem: NSStatusItem!

    // 视图容器
    var deployView: NSView!
    var serviceView: NSView!

    // 部署视图控件
    var hwLabel: NSTextField!
    var quantPopup: NSPopUpButton!
    var quantBadge: NSTextField!
    var dirField: NSTextField!
    var chooseDirBtn: NSButton!
    var workersPopup: NSPopUpButton!
    var autoMainCheck: NSButton!
    var autoSubCheck: NSButton!

    var stepLabels: [NSTextField] = []
    var stepSymbols: [NSTextField] = []
    var dlTitleLabel: NSTextField!
    var progressBar: NSProgressIndicator!
    var progressStatsLabel: NSTextField!
    var etaLabel: NSTextField!
    var shard1Label: NSTextField!
    var shard2Label: NSTextField!
    var logTextView: NSTextView!

    var deployBtn: NSButton!
    var cancelBtn: NSButton!
    var switchToSvcBtn: NSButton!

    // 服务视图控件
    var svcHwLabel: NSTextField!
    var boxMain: NSView!
    var boxSub: NSView!
    var mainDot: NSImageView!
    var subDot: NSImageView!
    var mainStatus: NSTextField!
    var subStatus: NSTextField!
    var mainStopBtn: NSButton!
    var subStopBtn: NSButton!
    var mainChatBtn: NSButton!
    var infoRows: [NSTextField] = []
    var copyBtns: [String: NSButton] = [:]
    var endpointBadges: [String: NSTextField] = [:]

    // 高级设置窗口
    var settingsWindow: NSWindow?
    var ctxMainField: NSTextField!
    var ctxSubField: NSTextField!
    var portMainField: NSTextField!
    var portSubField: NSTextField!
    var layersField: NSTextField!
    var faCheck: NSButton!
    var kvqCheck: NSButton!
    var settingsStatus: NSTextField!

    // 状态跟踪
    var timer: Timer?
    var refreshing = false
    var selectedQuant: Quant?
    var deployDone = false
    var isDownloading = false
    var cancelRequested = false
    var activeProcess: Process?

    let stepNames = ["检测环境与工具", "确认量化档位", "下载模型权重", "校验分片完整性", "启动推理服务"]

    func applicationDidFinishLaunching(_ n: Notification) {
        loadCfg()
        buildWindow()
        buildMenuBar()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in self.refresh() }
        DispatchQueue.global(qos: .userInitiated).async { self.preCheck() }
        refresh()
    }

    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        showWindow()
        return true
    }

    // ---------- 菜单栏 ----------
    func buildMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let b = statusItem.button {
            b.image = dockMenuIcon(.allOff, size: 19)
            b.imagePosition = .imageOnly
            b.toolTip = "Qwen4 本地推理服务"
        }
        let menu = NSMenu()
        menu.font = .menuFont(ofSize: 12.5)
        @discardableResult
        func addItem(_ title: String, _ action: Selector, image: NSImage?, key: String = "") -> NSMenuItem {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.target = self
            item.image = image
            if #available(macOS 27.0, *) {
                item.preferredImageVisibility = .visible
            }
            return item
        }

        addItem("打开主窗口", #selector(showWindow), image: menuSymbol("macwindow"))
        addItem("打开聊天界面", #selector(openChat), image: menuSymbol("bubble.left.and.bubble.right"))
        let serviceIcon = menuSymbol("server.rack")
        let mainItem = addItem("启动/停止 主服务", #selector(menuToggleMain), image: serviceIcon)
        mainItem.identifier = NSUserInterfaceItemIdentifier("tmain")
        let subItem = addItem("启动/停止 子服务", #selector(menuToggleSub), image: serviceIcon)
        subItem.identifier = NSUserInterfaceItemIdentifier("tsub")
        menu.addItem(.separator())
        addItem("打开模型目录", #selector(openModelDir), image: menuSymbol("folder"))
        addItem("高级设置…", #selector(openSettings), image: menuSymbol("gearshape"), key: ",")
        menu.addItem(.separator())
        addItem("GitHub", #selector(openSite), image: githubMenuIcon() ?? menuSymbol("link"))
        addItem("退出 Q4", #selector(quitApp), image: menuSymbol("power"), key: "q")
        statusItem.menu = menu
    }

    private func updateServiceMenuItem(_ id: String, service: SvcCfg, running: Bool) {
        let verb = running ? "停止" : "启动"
        let title = "\(verb) \(service.name) (\(service.port))"
        guard let item = statusItem?.menu?.items.first(where: { $0.identifier?.rawValue == id }) else { return }
        if let view = item.view as? ServiceMenuItemView, view.matches(title: title, running: running) {
            return
        }

        item.title = title
        item.image = nil
        let icon = running ? menuSymbol("stop.circle") : menuSymbol("play.circle")
        if let view = item.view as? ServiceMenuItemView {
            view.update(title: title, icon: icon, running: running)
        } else {
            item.view = ServiceMenuItemView(title: title, icon: icon, running: running)
        }
    }

    @objc func showWindow() { window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
    @objc func openChat() { if let u = URL(string: baseURL(cfgMain.port)) { NSWorkspace.shared.open(u) } }
    @objc func menuToggleMain() { toggle(main: true) }
    @objc func menuToggleSub() { toggle(main: false) }
    @objc func openSite() { if let u = URL(string: projectGitHubURL) { NSWorkspace.shared.open(u) } }
    @objc func quitApp() {
        NSApp.terminate(nil)
    }

    func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
        // 与 launchServer 互斥，确保退出过程中不会再拉起新的推理服务。
        serverLaunchLock.lock()
        applicationIsQuitting = true
        serverLaunchLock.unlock()
        return .terminateNow
    }

    func applicationWillTerminate(_: Notification) {
        timer?.invalidate()
        activeProcess?.terminate()
        stopAllServersAndWait()
    }

    func toggle(main: Bool) {
        let cfg = main ? cfgMain : cfgSub
        if serverRunning(cfg.port) {
            killServer(cfg.port)
        } else if let q = selectedQuant, quantDownloaded(q) {
            DispatchQueue.global().async { launchServer(q, cfg: cfg) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.refresh() }
    }

    // ---------- 主窗口与双视图布局 ----------
    func buildWindow() {
        let winSize = NSSize(width: 620, height: 650)
        let root = NSView(frame: NSRect(origin: .zero, size: winSize))

        // ==================== 1. 部署与下载视图 ====================
        deployView = NSView(frame: NSRect(origin: .zero, size: winSize))
        root.addSubview(deployView)

        // 顶部品牌栏（y: 588..634，紧贴窗口顶部 16pt 留白，彻底消除空白）
        let headerIcon = NSImageView(frame: NSRect(x: 22, y: 590, width: 42, height: 42))
        headerIcon.image = NSImage(contentsOfFile: appIconPath) ?? NSApp.applicationIconImage
        headerIcon.imageScaling = .scaleProportionallyUpOrDown
        deployView.addSubview(headerIcon)

        let titleLbl = label(NSRect(x: 74, y: 611, width: 360, height: 22), "Qwen4 本地推理服务")
        titleLbl.font = .systemFont(ofSize: 16, weight: .bold)
        deployView.addSubview(titleLbl)

        hwLabel = label(NSRect(x: 74, y: 590, width: 400, height: 18), "正在检测本机硬件与磁盘空间…")
        hwLabel.font = .systemFont(ofSize: 12)
        hwLabel.textColor = .secondaryLabelColor
        deployView.addSubview(hwLabel)

        let preCfgBtn = button(NSRect(x: 484, y: 597, width: 116, height: 28), "推理参数设置…", #selector(openSettings))
        deployView.addSubview(preCfgBtn)

        // 卡片一：部署与下载配置（y: 424..576）
        let boxCfg = NSBox(frame: NSRect(x: 20, y: 424, width: 580, height: 152))
        boxCfg.title = "部署与下载选项"
        boxCfg.titleFont = .systemFont(ofSize: 12, weight: .semibold)
        deployView.addSubview(boxCfg)
        if let cv = boxCfg.contentView {
            let l1 = label(NSRect(x: 12, y: 94, width: 66, height: 18), "量化版本")
            l1.font = .systemFont(ofSize: 12); l1.textColor = .secondaryLabelColor
            cv.addSubview(l1)

            quantPopup = NSPopUpButton(frame: NSRect(x: 82, y: 89, width: 356, height: 26), pullsDown: false)
            quantPopup.target = self; quantPopup.action = #selector(onQuantChanged)
            cv.addSubview(quantPopup)

            quantBadge = label(NSRect(x: 444, y: 94, width: 120, height: 18), "")
            quantBadge.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
            quantBadge.alignment = .right
            cv.addSubview(quantBadge)

            let l2 = label(NSRect(x: 12, y: 52, width: 66, height: 18), "存储目录")
            l2.font = .systemFont(ofSize: 12); l2.textColor = .secondaryLabelColor
            cv.addSubview(l2)

            dirField = NSTextField(frame: NSRect(x: 82, y: 50, width: 332, height: 22))
            dirField.isEditable = false; dirField.isSelectable = true; dirField.isBezeled = true
            dirField.bezelStyle = .roundedBezel
            dirField.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            dirField.lineBreakMode = .byTruncatingMiddle
            dirField.stringValue = modelDir
            dirField.toolTip = modelDir
            cv.addSubview(dirField)

            chooseDirBtn = button(NSRect(x: 420, y: 47, width: 68, height: 26), "更改…", #selector(chooseModelDir))
            cv.addSubview(chooseDirBtn)
            let openDirBtn = button(NSRect(x: 492, y: 47, width: 68, height: 26), "打开", #selector(openModelDir))
            cv.addSubview(openDirBtn)

            let l3 = label(NSRect(x: 12, y: 12, width: 66, height: 18), "下载设置")
            l3.font = .systemFont(ofSize: 12); l3.textColor = .secondaryLabelColor
            cv.addSubview(l3)

            workersPopup = NSPopUpButton(frame: NSRect(x: 82, y: 8, width: 168, height: 26), pullsDown: false)
            let wOpts = [(4, "ModelScope · 4 并发"), (8, "ModelScope · 8 并发(推荐)"), (16, "ModelScope · 16 并发")]
            for (tag, title) in wOpts {
                workersPopup.addItem(withTitle: title)
                workersPopup.lastItem?.tag = tag
            }
            workersPopup.selectItem(withTag: cfgMaxWorkers)
            workersPopup.target = self; workersPopup.action = #selector(onDeployPrefsChanged)
            cv.addSubview(workersPopup)

            autoMainCheck = NSButton(checkboxWithTitle: "完成后启动主服务", target: self, action: #selector(onDeployPrefsChanged))
            autoMainCheck.frame = NSRect(x: 260, y: 11, width: 146, height: 20)
            autoMainCheck.font = .systemFont(ofSize: 11.5)
            autoMainCheck.state = cfgAutoStartMain ? .on : .off
            cv.addSubview(autoMainCheck)

            autoSubCheck = NSButton(checkboxWithTitle: "同时启动子服务", target: self, action: #selector(onDeployPrefsChanged))
            autoSubCheck.frame = NSRect(x: 412, y: 11, width: 148, height: 20)
            autoSubCheck.font = .systemFont(ofSize: 11.5)
            autoSubCheck.state = cfgAutoStartSub ? .on : .off
            cv.addSubview(autoSubCheck)
        }

        // 卡片二：部署步骤（左） + 分片级下载详情（右）（y: 214..412）
        let boxProg = NSBox(frame: NSRect(x: 20, y: 214, width: 580, height: 198))
        boxProg.title = "部署步骤与下载进度详情"
        boxProg.titleFont = .systemFont(ofSize: 12, weight: .semibold)
        deployView.addSubview(boxProg)
        if let cv = boxProg.contentView {
            for i in 0..<stepNames.count {
                let y = 140 - CGFloat(i) * 31
                let s = label(NSRect(x: 12, y: y, width: 20, height: 20), sym(.pending))
                s.font = .monospacedSystemFont(ofSize: 13, weight: .bold)
                s.textColor = .tertiaryLabelColor
                cv.addSubview(s); stepSymbols.append(s)

                let l = label(NSRect(x: 34, y: y, width: 192, height: 20), stepNames[i])
                l.font = .systemFont(ofSize: 12.5)
                l.textColor = .tertiaryLabelColor
                l.lineBreakMode = .byTruncatingTail
                cv.addSubview(l); stepLabels.append(l)
            }

            let vSep = NSBox(frame: NSRect(x: 232, y: 10, width: 1, height: 154))
            vSep.boxType = .separator
            cv.addSubview(vSep)

            dlTitleLabel = label(NSRect(x: 246, y: 142, width: 314, height: 18), "等待开始 · 支持断点续传")
            dlTitleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
            cv.addSubview(dlTitleLabel)

            progressBar = NSProgressIndicator(frame: NSRect(x: 246, y: 116, width: 314, height: 18))
            progressBar.isIndeterminate = false
            progressBar.minValue = 0; progressBar.maxValue = 1; progressBar.doubleValue = 0
            cv.addSubview(progressBar)

            progressStatsLabel = label(NSRect(x: 246, y: 91, width: 314, height: 18), "已下载 0 B / -- GB (0.0%)")
            progressStatsLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .medium)
            cv.addSubview(progressStatsLabel)

            etaLabel = label(NSRect(x: 246, y: 69, width: 314, height: 16), "实时速率：--  ｜  预计剩余：--")
            etaLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            etaLabel.textColor = .secondaryLabelColor
            cv.addSubview(etaLabel)

            let hSep = NSBox(frame: NSRect(x: 246, y: 58, width: 314, height: 1))
            hSep.boxType = .separator
            cv.addSubview(hSep)

            shard1Label = label(NSRect(x: 246, y: 34, width: 314, height: 18), "○ 分片 1/2：等待检测")
            shard1Label.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            shard1Label.textColor = .secondaryLabelColor
            cv.addSubview(shard1Label)

            shard2Label = label(NSRect(x: 246, y: 12, width: 314, height: 18), "○ 分片 2/2：等待检测")
            shard2Label.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            shard2Label.textColor = .secondaryLabelColor
            cv.addSubview(shard2Label)
        }

        // 卡片三：实时执行日志控制台（y: 68..202）
        let boxLog = NSBox(frame: NSRect(x: 20, y: 68, width: 580, height: 134))
        boxLog.title = "实时日志（工具检测 / 下载输出 / 服务状态）"
        boxLog.titleFont = .systemFont(ofSize: 12, weight: .semibold)
        deployView.addSubview(boxLog)
        if let cv = boxLog.contentView {
            let scroll = NSScrollView(frame: NSRect(x: 8, y: 8, width: 558, height: 96))
            scroll.hasVerticalScroller = true
            scroll.borderType = .bezelBorder
            scroll.drawsBackground = true
            scroll.backgroundColor = NSColor.textBackgroundColor

            let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 540, height: 96))
            tv.isEditable = false
            tv.isSelectable = true
            tv.isRichText = false
            tv.isContinuousSpellCheckingEnabled = false
            tv.isGrammarCheckingEnabled = false
            tv.isAutomaticSpellingCorrectionEnabled = false
            tv.isAutomaticTextReplacementEnabled = false
            tv.isAutomaticQuoteSubstitutionEnabled = false
            tv.isAutomaticDashSubstitutionEnabled = false
            tv.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            tv.textColor = .secondaryLabelColor
            tv.backgroundColor = .textBackgroundColor
            tv.textContainerInset = NSSize(width: 6, height: 6)
            tv.autoresizingMask = [.width]
            scroll.documentView = tv
            cv.addSubview(scroll)
            logTextView = tv
        }

        // 底部操作区（y: 6..58）
        deployBtn = button(NSRect(x: 170, y: 24, width: 180, height: 34), "下载并部署", #selector(runDeploy))
        deployBtn.keyEquivalent = "\r"
        deployBtn.bezelStyle = .rounded
        deployView.addSubview(deployBtn)

        cancelBtn = button(NSRect(x: 360, y: 24, width: 110, height: 34), "暂停下载", #selector(cancelDeploy))
        cancelBtn.isEnabled = false
        deployView.addSubview(cancelBtn)

        switchToSvcBtn = button(NSRect(x: 480, y: 26, width: 120, height: 30), "服务面板 →", #selector(showServiceView))
        switchToSvcBtn.isHidden = true
        deployView.addSubview(switchToSvcBtn)

        let creditDeploy = label(NSRect(x: 20, y: 5, width: 580, height: 14), "GitHub: github.com/git-qiaozq/Qwen4Local · 基于 llama.cpp · MIT 开源")
        creditDeploy.font = .systemFont(ofSize: 10)
        creditDeploy.textColor = .tertiaryLabelColor
        creditDeploy.alignment = .center
        creditDeploy.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(openSite)))
        deployView.addSubview(creditDeploy)

        // ==================== 2. 双服务运行面板 ====================
        serviceView = NSView(frame: NSRect(origin: .zero, size: winSize))
        serviceView.isHidden = true
        root.addSubview(serviceView)

        let svcIcon = NSImageView(frame: NSRect(x: 22, y: 592, width: 42, height: 42))
        svcIcon.image = NSImage(contentsOfFile: appIconPath) ?? NSApp.applicationIconImage
        svcIcon.imageScaling = .scaleProportionallyUpOrDown
        serviceView.addSubview(svcIcon)

        let svcTitle = label(NSRect(x: 74, y: 613, width: 280, height: 22), "Qwen4 本地推理服务")
        svcTitle.font = .systemFont(ofSize: 16, weight: .bold)
        serviceView.addSubview(svcTitle)

        svcHwLabel = label(NSRect(x: 74, y: 592, width: 300, height: 18), "")
        svcHwLabel.font = .systemFont(ofSize: 12)
        svcHwLabel.textColor = .secondaryLabelColor
        serviceView.addSubview(svcHwLabel)

        let svcDirBtn = button(NSRect(x: 382, y: 599, width: 104, height: 28), "打开模型目录", #selector(openModelDir))
        serviceView.addSubview(svcDirBtn)
        let svcBackBtn = button(NSRect(x: 492, y: 599, width: 108, height: 28), "模型与下载…", #selector(switchToDeployView))
        serviceView.addSubview(svcBackBtn)

        // 主服务区
        mainDot = NSImageView(frame: NSRect(x: 20, y: 551, width: 20, height: 20))
        serviceView.addSubview(mainDot)
        mainStatus = label(NSRect(x: 46, y: 551, width: 348, height: 19), "主服务未运行")
        mainStatus.font = .systemFont(ofSize: 14, weight: .semibold)
        serviceView.addSubview(mainStatus)
        mainChatBtn = button(NSRect(x: 404, y: 547, width: 92, height: 28), "聊天界面", #selector(openChat))
        serviceView.addSubview(mainChatBtn)
        mainStopBtn = button(NSRect(x: 508, y: 547, width: 92, height: 28), "启动", #selector(toggleMainUI))
        serviceView.addSubview(mainStopBtn)

        let initCtxM = cfgMain.context >= 1024 ? "\(cfgMain.context / 1024)K" : "\(cfgMain.context)"
        boxMain = makeEndpointCard(
            frame: NSRect(x: 20, y: 375, width: 580, height: 166),
            title: "主服务 · 主 Agent 接口",
            subtitle: "OpenAI & Anthropic 兼容 · 长上下文推理",
            context: initCtxM, port: cfgMain.port, key: "main"
        )
        serviceView.addSubview(boxMain)
        addRow(boxMain, "Base URL", apiURL(cfgMain.port), y: 78, tag: "main_url")
        addRow(boxMain, "API Key", loadOrCreateKey(), y: 44, tag: "main_key")
        addRow(boxMain, "模型 ID", modelPrefix + "-UD-Q4_K_XL", y: 10, tag: "main_model")

        // 子服务区
        subDot = NSImageView(frame: NSRect(x: 20, y: 333, width: 20, height: 20))
        serviceView.addSubview(subDot)
        subStatus = label(NSRect(x: 46, y: 333, width: 448, height: 19), "子服务未运行")
        subStatus.font = .systemFont(ofSize: 14, weight: .semibold)
        serviceView.addSubview(subStatus)
        subStopBtn = button(NSRect(x: 508, y: 329, width: 92, height: 28), "启动", #selector(toggleSubUI))
        serviceView.addSubview(subStopBtn)

        let initCtxS = cfgSub.context >= 1024 ? "\(cfgSub.context / 1024)K" : "\(cfgSub.context)"
        boxSub = makeEndpointCard(
            frame: NSRect(x: 20, y: 157, width: 580, height: 166),
            title: "子服务 · 子 Agent 接口",
            subtitle: "OpenAI & Anthropic 兼容 · 并行任务路由",
            context: initCtxS, port: cfgSub.port, key: "sub"
        )
        serviceView.addSubview(boxSub)
        addRow(boxSub, "Base URL", apiURL(cfgSub.port), y: 78, tag: "sub_url")
        addRow(boxSub, "API Key", loadOrCreateKey(), y: 44, tag: "sub_key")
        addRow(boxSub, "模型 ID", modelPrefix + "-UD-Q4_K_XL", y: 10, tag: "sub_model")

        let agentHint = label(NSRect(x: 22, y: 111, width: 576, height: 34),
            "支持 OpenAI Chat Completions / OpenAI Responses / Anthropic Messages。主 Agent 建议连主服务（256K），子 Agent 并行任务路由到子服务（128K），共用同一把 API Key。")
        agentHint.font = .systemFont(ofSize: 11)
        agentHint.textColor = .secondaryLabelColor
        (agentHint.cell as? NSTextFieldCell)?.wraps = true
        serviceView.addSubview(agentHint)

        let gearBtn = button(NSRect(x: 20, y: 69, width: 132, height: 32), "高级推理设置…", #selector(openSettings))
        serviceView.addSubview(gearBtn)
        let mainLogBtn = button(NSRect(x: 160, y: 69, width: 114, height: 32), "查看主服务日志", #selector(openMainLog))
        serviceView.addSubview(mainLogBtn)
        let subLogBtn = button(NSRect(x: 282, y: 69, width: 114, height: 32), "查看子服务日志", #selector(openSubLog))
        serviceView.addSubview(subLogBtn)

        let hint2 = label(NSRect(x: 22, y: 25, width: 576, height: 34),
            "两个服务可独立启停；关闭主窗口不会中断后台推理。菜单栏图标角标：绿点=全部运行，橙点=单服务运行，无角标=已停止。")
        hint2.font = .systemFont(ofSize: 11)
        hint2.textColor = .tertiaryLabelColor
        (hint2.cell as? NSTextFieldCell)?.wraps = true
        serviceView.addSubview(hint2)

        let credit = label(NSRect(x: 20, y: 5, width: 580, height: 14), "GitHub: github.com/git-qiaozq/Qwen4Local · 基于 llama.cpp · MIT 开源")
        credit.font = .systemFont(ofSize: 10)
        credit.textColor = .tertiaryLabelColor
        credit.alignment = .center
        credit.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(openSite)))
        serviceView.addSubview(credit)

        window = NSWindow(contentRect: NSRect(origin: .zero, size: winSize),
                          styleMask: [.titled, .closable, .miniaturizable],
                          backing: .buffered, defer: false)
        window.title = "Qwen4 本地服务"
        window.contentView = root
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.isReleasedWhenClosed = false
        NSApp.activate(ignoringOtherApps: true)
    }

    func makeEndpointCard(frame: NSRect, title: String, subtitle: String, context: String, port: Int, key: String) -> NSView {
        let card = RoundedView(
            frame: frame,
            fill: adaptiveColor(
                light: NSColor(calibratedWhite: 1, alpha: 1),
                dark: NSColor(calibratedWhite: 0.155, alpha: 1)
            ),
            radius: 12,
            stroke: adaptiveColor(
                light: NSColor(calibratedWhite: 0, alpha: 0.09),
                dark: NSColor(calibratedWhite: 1, alpha: 0.10)
            )
        )

        let iconBg = RoundedView(
            frame: NSRect(x: 12, y: 120, width: 32, height: 32),
            fill: adaptiveColor(
                light: NSColor(calibratedWhite: 0, alpha: 0.04),
                dark: NSColor(calibratedWhite: 1, alpha: 0.06)
            ),
            radius: 8
        )
        let icon = NSImageView(frame: NSRect(x: 4, y: 4, width: 24, height: 24))
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)
        icon.image = NSImage(systemSymbolName: "server.rack", accessibilityDescription: "接口服务")?
            .withSymbolConfiguration(symbolConfig)
        icon.contentTintColor = .secondaryLabelColor
        iconBg.addSubview(icon)
        card.addSubview(iconBg)

        let titleLabel = label(NSRect(x: 54, y: 136, width: 316, height: 17), title)
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        card.addSubview(titleLabel)

        let subtitleLabel = label(NSRect(x: 54, y: 118, width: 316, height: 16), subtitle)
        subtitleLabel.font = .systemFont(ofSize: 11.5)
        subtitleLabel.textColor = .secondaryLabelColor
        card.addSubview(subtitleLabel)

        addBadge(card, text: "\(context) 上下文", frame: NSRect(x: 382, y: 124, width: 96, height: 24),
                 tint: .secondaryLabelColor, key: "\(key)_context")
        addBadge(card, text: "端口 \(port)", frame: NSRect(x: 486, y: 124, width: 82, height: 24),
                 tint: .secondaryLabelColor, key: "\(key)_port")
        return card
    }

    func addBadge(_ parent: NSView, text: String, frame: NSRect, tint: NSColor, key: String) {
        let background = RoundedView(frame: frame, fill: tint.withAlphaComponent(0.11), radius: 7)
        let title = label(NSRect(x: 0, y: 4, width: frame.width, height: 15), text)
        title.font = .systemFont(ofSize: 11, weight: .medium)
        title.textColor = tint
        title.alignment = .center
        background.addSubview(title)
        parent.addSubview(background)
        endpointBadges[key] = title
    }

    func addRow(_ parent: NSView, _ name: String, _ value: String, y: CGFloat, tag: String) {
        let row = RoundedView(
            frame: NSRect(x: 12, y: y, width: 556, height: 28),
            fill: adaptiveColor(
                light: NSColor(calibratedWhite: 0, alpha: 0.025),
                dark: NSColor(calibratedWhite: 1, alpha: 0.04)
            ),
            radius: 7
        )
        parent.addSubview(row)

        let l = label(NSRect(x: 14, y: 6, width: 76, height: 15), name)
        l.font = .systemFont(ofSize: 11.5, weight: .medium)
        l.textColor = .secondaryLabelColor
        row.addSubview(l)

        let v = label(NSRect(x: 98, y: 6, width: 364, height: 15), value)
        v.font = .monospacedSystemFont(ofSize: 11.5, weight: .medium)
        v.isSelectable = true
        v.lineBreakMode = .byTruncatingMiddle
        v.toolTip = value
        v.identifier = NSUserInterfaceItemIdentifier(tag)
        infoRows.append(v)
        row.addSubview(v)

        let b = button(NSRect(x: 470, y: 2, width: 76, height: 24), "复制", #selector(dup(_:)))
        b.bezelStyle = .rounded
        b.controlSize = .small
        b.font = .systemFont(ofSize: 11, weight: .medium)
        b.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "复制")
        b.imagePosition = .imageLeading
        b.toolTip = "复制 \(name)"
        b.identifier = NSUserInterfaceItemIdentifier(value)
        copyBtns[tag] = b
        row.addSubview(b)
    }

    func updateRow(_ tag: String, _ value: String) {
        if let v = infoRows.first(where: { $0.identifier?.rawValue == tag }) {
            v.stringValue = value
            v.toolTip = value
        }
        copyBtns[tag]?.identifier = NSUserInterfaceItemIdentifier(value)
    }

    func syncServiceRows() {
        let key = loadOrCreateKey()
        let mid = selectedQuant?.modelID ?? (modelPrefix + "-UD-Q4_K_XL")
        updateRow("main_url", apiURL(cfgMain.port))
        updateRow("main_key", key)
        updateRow("main_model", mid)
        updateRow("sub_url", apiURL(cfgSub.port))
        updateRow("sub_key", key)
        updateRow("sub_model", mid)
        let ctxM = cfgMain.context >= 1024 ? "\(cfgMain.context / 1024)K" : "\(cfgMain.context)"
        let ctxS = cfgSub.context >= 1024 ? "\(cfgSub.context / 1024)K" : "\(cfgSub.context)"
        endpointBadges["main_context"]?.stringValue = "\(ctxM) 上下文"
        endpointBadges["main_port"]?.stringValue = "端口 \(cfgMain.port)"
        endpointBadges["sub_context"]?.stringValue = "\(ctxS) 上下文"
        endpointBadges["sub_port"]?.stringValue = "端口 \(cfgSub.port)"
    }

    func label(_ f: NSRect, _ s: String) -> NSTextField {
        let t = NSTextField(labelWithString: s); t.frame = f; return t
    }
    func button(_ f: NSRect, _ s: String, _ a: Selector) -> NSButton {
        let b = NSButton(title: s, target: self, action: a); b.frame = f; return b
    }
    @objc func dup(_ sender: NSButton) { copyPB(sender.identifier?.rawValue ?? "") }

    @objc func toggleMainUI() { toggle(main: true) }
    @objc func toggleSubUI()  { toggle(main: false) }

    @objc func openModelDir() {
        try? FileManager.default.createDirectory(atPath: modelDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(URL(fileURLWithPath: modelDir))
    }

    @objc func chooseModelDir() {
        guard !isDownloading else { return }
        let panel = NSOpenPanel()
        panel.title = "选择模型权重存储目录"
        panel.prompt = "选择此目录"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: modelDir)
        if panel.runModal() == .OK, let url = panel.url {
            modelDir = url.path
            dirField.stringValue = modelDir
            dirField.toolTip = modelDir
            saveCfg()
            appendLog("已更改模型存储目录为：\(modelDir)")
            refreshHeaderDiskInfo()
            populateQuantPopup()
            refreshQuantDiskPreview()
        }
    }

    @objc func openMainLog() { openLogFile(port: cfgMain.port) }
    @objc func openSubLog()  { openLogFile(port: cfgSub.port) }
    func openLogFile(port: Int) {
        let p = "/tmp/qwen4-\(port).log"
        if !FileManager.default.fileExists(atPath: p) {
            try? "暂无日志记录（服务尚未启动）\n".write(toFile: p, atomically: true, encoding: .utf8)
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: p))
    }

    @objc func onDeployPrefsChanged() {
        let w = workersPopup.selectedTag()
        if w > 0 { cfgMaxWorkers = w }
        cfgAutoStartMain = autoMainCheck.state == .on
        cfgAutoStartSub = autoSubCheck.state == .on
        saveCfg()
    }

    @objc func onQuantChanged() {
        let idx = quantPopup.indexOfSelectedItem
        guard idx >= 0 && idx < quants.count else { return }
        selectedQuant = quants[idx]
        cfgPreferredQuant = quants[idx].folder
        saveCfg()
        refreshQuantDiskPreview()
    }

    // ---------- 日志与进度展示 ----------
    func appendLog(_ msg: String) {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        let line = "[\(df.string(from: Date()))] \(msg)\n"
        DispatchQueue.main.async {
            guard let tv = self.logTextView else { return }
            tv.string += line
            tv.scrollToEndOfDocument(nil)
        }
    }

    func setStep(_ i: Int, _ st: StepState) {
        DispatchQueue.main.async {
            guard i < self.stepSymbols.count else { return }
            self.stepSymbols[i].stringValue = sym(st)
            switch st {
            case .pending:
                self.stepSymbols[i].textColor = .tertiaryLabelColor
                self.stepLabels[i].textColor = .tertiaryLabelColor
            case .running:
                self.stepSymbols[i].textColor = .controlAccentColor
                self.stepLabels[i].textColor = .labelColor
            case .done, .skipped:
                self.stepSymbols[i].textColor = .systemGreen
                self.stepLabels[i].textColor = .secondaryLabelColor
            }
        }
    }

    func note(_ i: Int, _ extra: String) {
        DispatchQueue.main.async {
            guard i < self.stepLabels.count else { return }
            self.stepLabels[i].stringValue = extra.isEmpty ? self.stepNames[i] : "\(self.stepNames[i]) · \(extra)"
            self.stepLabels[i].toolTip = self.stepLabels[i].stringValue
        }
    }

    func refreshHeaderDiskInfo() {
        let chip = chipName()
        let mem = Int(unifiedMemoryGB())
        let free = fmtBytes(availableDiskBytes(at: modelDir))
        DispatchQueue.main.async {
            let txt = "\(chip)  ｜  统一内存 \(mem) GB  ｜  目录可用空间 \(free)"
            self.hwLabel?.stringValue = txt
            self.svcHwLabel?.stringValue = "\(chip) · \(mem) GB 内存"
        }
    }

    func populateQuantPopup() {
        let rec = recommendedQuant()
        DispatchQueue.main.async {
            let currentFolder = self.selectedQuant?.folder ?? cfgPreferredQuant ?? rec?.folder
            self.quantPopup.removeAllItems()
            var targetIdx = 0
            for (idx, q) in quants.enumerated() {
                var tags: [String] = []
                if q.folder == rec?.folder { tags.append("推荐") }
                if quantDownloaded(q) { tags.append("已下载") }
                else if quantPartialBytes(q) > 0 { tags.append("含断点") }
                let tagStr = tags.isEmpty ? "" : " [\(tags.joined(separator: "/"))]"
                let title = String(format: "%@ · %.1f GB（%@）%@", q.folder, q.sizeGB, q.desc, tagStr)
                self.quantPopup.addItem(withTitle: title)
                if q.folder == currentFolder { targetIdx = idx }
            }
            self.quantPopup.selectItem(at: targetIdx)
            self.selectedQuant = quants[targetIdx]
        }
    }

    func refreshQuantDiskPreview() {
        guard let q = selectedQuant ?? recommendedQuant() else { return }
        let s1 = shardBytesOnDisk(q, index: 0)
        let s2 = shardBytesOnDisk(q, index: 1)
        let doneBytes = s1.bytes + s2.bytes
        let pct = min(100.0, Double(doneBytes) / Double(q.totalBytes) * 100.0)
        let anyReady = quants.contains(where: { quantDownloaded($0) })

        DispatchQueue.main.async {
            self.progressBar.doubleValue = pct / 100.0
            self.progressStatsLabel.stringValue = String(format: "已就绪 %@ / %@ (%.1f%%)",
                                                         fmtBytes(doneBytes), fmtBytes(q.totalBytes), pct)
            self.shard1Label.stringValue = s1.complete
                ? "✓ 分片 1/2：\(fmtBytes(s1.bytes))（已完成）"
                : (s1.bytes > 0 ? "◐ 分片 1/2：已缓存 \(fmtBytes(s1.bytes)) / \(fmtBytes(q.shard1Bytes))"
                                : "○ 分片 1/2：0 B / \(fmtBytes(q.shard1Bytes))")
            self.shard1Label.textColor = s1.complete ? .systemGreen : (s1.bytes > 0 ? .controlAccentColor : .secondaryLabelColor)

            self.shard2Label.stringValue = s2.complete
                ? "✓ 分片 2/2：\(fmtBytes(s2.bytes))（已完成）"
                : (s2.bytes > 0 ? "◐ 分片 2/2：已缓存 \(fmtBytes(s2.bytes)) / \(fmtBytes(q.shard2Bytes))"
                                : "○ 分片 2/2：0 B / \(fmtBytes(q.shard2Bytes))")
            self.shard2Label.textColor = s2.complete ? .systemGreen : (s2.bytes > 0 ? .controlAccentColor : .secondaryLabelColor)

            if s1.complete && s2.complete {
                self.quantBadge.stringValue = "✓ 权重已就绪"
                self.quantBadge.textColor = .systemGreen
                self.dlTitleLabel.stringValue = "\(q.folder) 分片完整，可直接启动服务"
                self.etaLabel.stringValue = "无需重复下载"
                if !self.isDownloading { self.deployBtn.title = "直接启动服务" }
            } else if doneBytes > 0 {
                self.quantBadge.stringValue = "断点 \(fmtBytes(doneBytes))"
                self.quantBadge.textColor = .controlAccentColor
                self.dlTitleLabel.stringValue = "检测到未完成断点，点击将自动断点续传"
                self.etaLabel.stringValue = "待下载剩余 \(fmtBytes(max(0, q.totalBytes - doneBytes)))"
                if !self.isDownloading { self.deployBtn.title = "继续下载并部署" }
            } else {
                self.quantBadge.stringValue = String(format: "需 %.1f GB", q.sizeGB)
                self.quantBadge.textColor = .secondaryLabelColor
                self.dlTitleLabel.stringValue = "等待开始 · ModelScope 国内高速镜像"
                self.etaLabel.stringValue = "支持随时暂停与断点续传"
                if !self.isDownloading { self.deployBtn.title = "下载并部署" }
            }
            self.switchToSvcBtn.isHidden = !anyReady || self.isDownloading
        }
    }

    // ---------- 启动自检 ----------
    func preCheck() {
        let chip = chipName(), mem = unifiedMemoryGB()
        refreshHeaderDiskInfo()
        appendLog("本机环境：\(chip) · 统一内存 \(Int(mem)) GB · 存储路径 \(modelDir)")

        guard isAppleSilicon(), mem >= 24, let rec = recommendedQuant() else {
            let reason = isAppleSilicon() ? "统一内存不足 24GB，无法运行 35B 模型" : "需要 Apple Silicon (M 系列芯片)"
            appendLog("硬件不满足要求：\(reason)")
            DispatchQueue.main.async {
                self.dlTitleLabel.stringValue = reason
                self.deployBtn.isEnabled = false
            }
            return
        }

        let fm = FileManager.default
        let legacy = home + "/bdmx/models/qwen4-35b"
        if modelDir == defaultModelDir && fm.fileExists(atPath: legacy + "/deployed.json") && !fm.fileExists(atPath: modelDir) {
            try? fm.createSymbolicLink(atPath: modelDir, withDestinationPath: legacy)
        }

        // 检查是否已有完整下载的量化版本
        var dq: Quant? = nil
        if let d = try? String(contentsOfFile: markerFilePath(), encoding: .utf8),
           let m = quants.first(where: { d.contains($0.folder) }), quantDownloaded(m) { dq = m }
        if dq == nil, let pref = cfgPreferredQuant,
           let m = quants.first(where: { $0.folder == pref }), quantDownloaded(m) { dq = m }
        if dq == nil, let any = quants.first(where: { quantDownloaded($0) }) { dq = any }

        if let found = dq {
            selectedQuant = found
            deployDone = true
            try? "{\"quant\":\"\(found.folder)\"}".write(to: URL(fileURLWithPath: markerFilePath()), atomically: true, encoding: .utf8)
            populateQuantPopup()
            refreshQuantDiskPreview()
            setStep(0, .done); setStep(1, .done); setStep(2, .skipped); setStep(3, .done); setStep(4, .done)
            note(2, "已就绪")
            appendLog("检测到已部署模型 \(found.modelID)，正在进入服务面板…")
            showServiceView()
            if cfgAutoStartMain && !serverRunning(cfgMain.port) { launchServer(found, cfg: cfgMain) }
            if cfgAutoStartSub  && !serverRunning(cfgSub.port)  { launchServer(found, cfg: cfgSub) }
            return
        }

        // 未完成部署：选定用户偏好或推荐档位，展示断点详情
        if let pref = cfgPreferredQuant, let pq = quants.first(where: { $0.folder == pref }) {
            selectedQuant = pq
        } else {
            selectedQuant = rec
        }
        populateQuantPopup()
        refreshQuantDiskPreview()
        if let sq = selectedQuant {
            let partial = quantPartialBytes(sq)
            if partial > 0 {
                appendLog("发现 \(sq.folder) 已缓存断点数据 \(fmtBytes(partial))，点击「继续下载并部署」可无缝续传。")
            } else {
                appendLog("根据 \(Int(mem))GB 内存自动推荐档位：\(sq.modelID)（\(fmtBytes(sq.totalBytes))）。")
            }
        }
    }

    // ---------- 部署与断点续传任务 ----------
    @objc func runDeploy() {
        guard !isDownloading else { return }
        onDeployPrefsChanged()
        guard let q = selectedQuant ?? recommendedQuant() else { return }

        let needed = max(0, q.totalBytes - quantPartialBytes(q))
        let free = availableDiskBytes(at: modelDir)
        if needed > 0 && free > 0 && free < needed + 2_000_000_000 {
            appendLog("⚠️ 磁盘可用空间 (\(fmtBytes(free))) 不足，还需约 \(fmtBytes(needed))，请更换存储目录或清理空间。")
            dlTitleLabel.stringValue = "磁盘空间不足（剩余 \(fmtBytes(free))）"
            return
        }

        isDownloading = true
        cancelRequested = false
        deployBtn.isEnabled = false
        cancelBtn.isEnabled = true
        quantPopup.isEnabled = false
        chooseDirBtn.isEnabled = false
        switchToSvcBtn.isHidden = true

        for i in 0..<5 { setStep(i, .pending); note(i, "") }
        Thread { self.deployTask(q) }.start()
    }

    @objc func cancelDeploy() {
        guard isDownloading else { return }
        cancelRequested = true
        cancelBtn.isEnabled = false
        appendLog("正在暂停下载进程（保留本地断点文件）…")
        activeProcess?.terminate()
    }

    func finishDeployUIReset() {
        DispatchQueue.main.async {
            self.isDownloading = false
            self.activeProcess = nil
            self.deployBtn.isEnabled = true
            self.cancelBtn.isEnabled = false
            self.quantPopup.isEnabled = true
            self.chooseDirBtn.isEnabled = true
            self.refreshHeaderDiskInfo()
            self.populateQuantPopup()
            self.refreshQuantDiskPreview()
        }
    }

    func deployTask(_ q: Quant) {
        autoreleasepool {
            // Step 0: 工具准备
            setStep(0, .running); note(0, "检查中")
            if let err = bootstrapTools(log: { self.appendLog($0) }) {
                appendLog("❌ 环境准备失败：\(err)")
                DispatchQueue.main.async { self.dlTitleLabel.stringValue = err }
                setStep(0, .pending); note(0, "失败")
                finishDeployUIReset()
                return
            }
            note(0, "就绪"); setStep(0, .done)

            // Step 1: 确认档位
            setStep(1, .running)
            Thread.sleep(forTimeInterval: 0.2)
            note(1, q.folder); setStep(1, .done)
            appendLog("确认部署模型：\(q.modelID)，总大小 \(fmtBytes(q.totalBytes))，目标目录 \(modelDir)")

            // Step 2: 分片下载
            if quantDownloaded(q) {
                setStep(2, .skipped); note(2, "已存在")
                appendLog("两个模型分片均已完整存在于本地，跳过下载。")
            } else {
                setStep(2, .running); note(2, "下载中")
                let ok = downloadQuantDetailed(q)
                if cancelRequested {
                    setStep(2, .pending); note(2, "已暂停")
                    appendLog("⏸ 下载已暂停，已下载进度已保存，随时可点击「继续下载并部署」恢复。")
                    finishDeployUIReset()
                    return
                }
                guard ok else {
                    setStep(2, .pending); note(2, "中断")
                    appendLog("❌ 下载意外中断（本地断点已保留），请检查网络后点击重试。")
                    finishDeployUIReset()
                    return
                }
                note(2, "完成"); setStep(2, .done)
            }

            // Step 3: 完整性校验
            setStep(3, .running); note(3, "校验中")
            let s1 = shardBytesOnDisk(q, index: 0)
            let s2 = shardBytesOnDisk(q, index: 1)
            guard s1.complete && s2.complete else {
                appendLog("❌ 分片大小校验未通过（分片1: \(fmtBytes(s1.bytes))，分片2: \(fmtBytes(s2.bytes))）")
                setStep(3, .pending); note(3, "未通过")
                finishDeployUIReset()
                return
            }
            appendLog("✓ 分片完整性校验通过：分片1 (\(fmtBytes(s1.bytes))) + 分片2 (\(fmtBytes(s2.bytes)))")
            note(3, "完整"); setStep(3, .done)

            // Step 4: 写入标记并按选项启动服务
            setStep(4, .running); note(4, "启动中")
            deployDone = true
            try? "{\"quant\":\"\(q.folder)\"}".write(to: URL(fileURLWithPath: markerFilePath()), atomically: true, encoding: .utf8)
            if cfgAutoStartMain && !serverRunning(cfgMain.port) {
                appendLog("正在后台拉起主服务（端口 \(cfgMain.port)，上下文 \(cfgMain.context / 1024)K）…")
                launchServer(q, cfg: cfgMain)
            }
            if cfgAutoStartSub && !serverRunning(cfgSub.port) {
                appendLog("正在后台拉起子服务（端口 \(cfgSub.port)，上下文 \(cfgSub.context / 1024)K）…")
                launchServer(q, cfg: cfgSub)
            }
            Thread.sleep(forTimeInterval: 0.8)
            note(4, "完成"); setStep(4, .done)
            appendLog("🎉 部署全部完成！正在切换到服务管理面板（模型首次加载到统一内存约需 10–30 秒）。")
            finishDeployUIReset()
            showServiceView()
        }
    }

    func downloadQuantDetailed(_ q: Quant) -> Bool {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: modelDir, withIntermediateDirectories: true)

        for idx in 0..<2 {
            if cancelRequested { return false }
            let initial = shardBytesOnDisk(q, index: idx)
            if initial.complete {
                moveShardToRootIfNeeded(q, index: idx)
                appendLog("分片 \(idx + 1)/2 已完整就绪 (\(fmtBytes(initial.bytes)))，跳过下载。")
                continue
            }

            let n = String(format: "%05d", idx + 1)
            let remoteFile = "\(q.folder)/\(modelPrefix)-\(q.folder)-\(n)-of-00002.gguf"
            let expected = idx == 0 ? q.shard1Bytes : q.shard2Bytes
            appendLog("开始拉取分片 \(idx + 1)/2：\(remoteFile)（目标大小 \(fmtBytes(expected))，并发 \(cfgMaxWorkers)）")

            let p = Process()
            p.executableURL = URL(fileURLWithPath: findMsBin())
            p.arguments = [
                "download", "--model", repo, remoteFile,
                "--local-dir", modelDir,
                "--max-workers", String(cfgMaxWorkers)
            ]
            var env = ProcessInfo.processInfo.environment
            env["PYTHONUNBUFFERED"] = "1"
            let extraPaths = ["/opt/homebrew/bin", "/usr/local/bin", home + "/.local/bin"]
            env["PATH"] = (extraPaths + [env["PATH"] ?? "/usr/bin:/bin"]).joined(separator: ":")
            p.environment = env

            let outPipe = Pipe()
            p.standardOutput = outPipe
            p.standardError = outPipe
            activeProcess = p

            // 读取 CLI 输出，过滤 ASCII 横幅与多余控制符后写入实时日志
            var outBuf = ""
            let bufLock = NSLock()
            outPipe.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                guard !d.isEmpty, let chunk = String(data: d, encoding: .utf8) else { return }
                bufLock.lock()
                outBuf += chunk.replacingOccurrences(of: "\r", with: "\n")
                let parts = outBuf.components(separatedBy: "\n")
                outBuf = parts.last ?? ""
                let completeLines = parts.dropLast()
                bufLock.unlock()

                for raw in completeLines {
                    let clean = raw.replacingOccurrences(of: #"\x1B\[[0-9;]*[A-Za-z]"#, with: "", options: .regularExpression)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !clean.isEmpty else { continue }
                    // 跳过 ModelScope ASCII 艺术字与纯进度条重复刷屏（进度由磁盘字节采样精确驱动）
                    if clean.contains("( OO )") || clean.contains(".-')") || clean.contains("`--'") || clean.contains("(_'  '--'") { continue }
                    if clean.range(of: #"^\d+%\|"#, options: .regularExpression) != nil { continue }
                    if clean.hasPrefix("Downloading [") { continue }
                    self.appendLog("[modelscope] \(clean)")
                }
            }

            do { try p.run() } catch {
                outPipe.fileHandleForReading.readabilityHandler = nil
                appendLog("无法启动 modelscope 进程：\(error.localizedDescription)")
                return false
            }

            // 以 0.5 秒粒度采样本地磁盘真实落盘字节，实时计算分片进度、平滑速率与 ETA
            var samples: [(t: TimeInterval, b: Int64)] = [(Date().timeIntervalSince1970, quantPartialBytes(q))]
            var lastMilestoneLogTime = Date().timeIntervalSince1970

            while p.isRunning {
                Thread.sleep(forTimeInterval: 0.5)
                let now = Date().timeIntervalSince1970
                let s1 = shardBytesOnDisk(q, index: 0)
                let s2 = shardBytesOnDisk(q, index: 1)
                let totalDone = s1.bytes + s2.bytes

                samples.append((now, totalDone))
                samples.removeAll { now - $0.t > 5.0 }

                var speedBps: Double = 0
                if let first = samples.first, now - first.t >= 0.4 {
                    speedBps = max(0, Double(totalDone - first.b) / (now - first.t))
                }
                let remain = max(0, q.totalBytes - totalDone)
                let etaText = speedBps > 50_000 ? fmtETA(Double(remain) / speedBps) : "计算中…"
                let speedText = speedBps > 10_000 ? "\(fmtBytes(Int64(speedBps)))/s" : "连接镜像中…"
                let totalPct = min(100.0, Double(totalDone) / Double(q.totalBytes) * 100.0)
                let s1Pct = min(100.0, Double(s1.bytes) / Double(q.shard1Bytes) * 100.0)
                let s2Pct = min(100.0, Double(s2.bytes) / Double(q.shard2Bytes) * 100.0)

                DispatchQueue.main.async {
                    self.dlTitleLabel.stringValue = "正在下载分片 \(idx + 1)/2 · \(q.folder)"
                    self.progressBar.doubleValue = totalPct / 100.0
                    self.progressStatsLabel.stringValue = String(format: "已下载 %@ / %@ (%.1f%%)",
                                                                 fmtBytes(totalDone), fmtBytes(q.totalBytes), totalPct)
                    self.etaLabel.stringValue = "实时速率：\(speedText)  ｜  预计剩余：\(etaText)"

                    self.shard1Label.stringValue = s1.complete
                        ? "✓ 分片 1/2：\(fmtBytes(s1.bytes))（已完成）"
                        : String(format: "%@ 分片 1/2：%@ / %@ (%.1f%%)",
                                 idx == 0 ? "◐" : "○", fmtBytes(s1.bytes), fmtBytes(q.shard1Bytes), s1Pct)
                    self.shard1Label.textColor = s1.complete ? .systemGreen : (idx == 0 ? .controlAccentColor : .secondaryLabelColor)

                    self.shard2Label.stringValue = s2.complete
                        ? "✓ 分片 2/2：\(fmtBytes(s2.bytes))（已完成）"
                        : String(format: "%@ 分片 2/2：%@ / %@ (%.1f%%)",
                                 idx == 1 ? "◐" : "○", fmtBytes(s2.bytes), fmtBytes(q.shard2Bytes), s2Pct)
                    self.shard2Label.textColor = s2.complete ? .systemGreen : (idx == 1 ? .controlAccentColor : .secondaryLabelColor)
                }

                if now - lastMilestoneLogTime >= 8.0 && speedBps > 10_000 {
                    lastMilestoneLogTime = now
                    appendLog(String(format: "分片 %d/2 下载中：总进度 %.1f%% (%@ / %@) · %@ · 剩余%@",
                                     idx + 1, totalPct, fmtBytes(totalDone), fmtBytes(q.totalBytes), speedText, etaText))
                }
            }

            p.waitUntilExit()
            outPipe.fileHandleForReading.readabilityHandler = nil
            if cancelRequested { return false }
            guard p.terminationStatus == 0 else {
                appendLog("modelscope 退出状态码：\(p.terminationStatus)")
                return false
            }
            moveShardToRootIfNeeded(q, index: idx)
            let after = shardBytesOnDisk(q, index: idx)
            appendLog("✓ 分片 \(idx + 1)/2 下载完成 (\(fmtBytes(after.bytes)))")
        }

        try? fm.removeItem(atPath: modelDir + "/\(q.folder)")
        refreshQuantDiskPreview()
        return quantDownloaded(q)
    }

    func moveShardToRootIfNeeded(_ q: Quant, index: Int) {
        let fm = FileManager.default
        let dst = shardPaths(q)[index]
        let n = String(format: "%05d", index + 1)
        let srcDir = modelDir + "/\(q.folder)"
        let candidates = [
            "\(srcDir)/\(modelPrefix)-\(q.folder)-\(n)-of-00002.gguf",
            "\(srcDir)/\(q.folder)-\(n)-of-00002.gguf"
        ]
        if let src = candidates.first(where: { fm.fileExists(atPath: $0) }) {
            if fm.fileExists(atPath: dst) { try? fm.removeItem(atPath: dst) }
            try? fm.moveItem(atPath: src, toPath: dst)
        }
    }

    // ---------- 视图切换 ----------
    @objc func showServiceView() {
        DispatchQueue.main.async {
            self.deployView.isHidden = true
            self.serviceView.isHidden = false
            self.syncServiceRows()
            self.refresh()
        }
    }

    @objc func switchToDeployView() {
        DispatchQueue.main.async {
            self.refreshHeaderDiskInfo()
            self.populateQuantPopup()
            self.refreshQuantDiskPreview()
            self.serviceView.isHidden = true
            self.deployView.isHidden = false
        }
    }

    // ---------- 高级推理设置窗口 ----------
    @objc func openSettings() {
        if settingsWindow == nil {
            let c = NSView(frame: NSRect(x: 0, y: 0, width: 450, height: 406))
            func fl(_ f: NSRect, _ s: String) -> NSTextField { let t = NSTextField(labelWithString: s); t.frame = f; return t }
            func fi(_ f: NSRect) -> NSTextField { let t = NSTextField(frame: f); t.font = .monospacedSystemFont(ofSize: 12, weight: .regular); return t }

            c.addSubview(fl(NSRect(x: 24, y: 356, width: 140, height: 18), "主服务上下文 (tokens)"))
            ctxMainField = fi(NSRect(x: 176, y: 352, width: 236, height: 24))
            c.addSubview(ctxMainField)

            c.addSubview(fl(NSRect(x: 24, y: 318, width: 140, height: 18), "子服务上下文 (tokens)"))
            ctxSubField = fi(NSRect(x: 176, y: 314, width: 236, height: 24))
            c.addSubview(ctxSubField)

            c.addSubview(fl(NSRect(x: 24, y: 280, width: 140, height: 18), "主服务端口"))
            portMainField = fi(NSRect(x: 176, y: 276, width: 236, height: 24))
            c.addSubview(portMainField)

            c.addSubview(fl(NSRect(x: 24, y: 242, width: 140, height: 18), "子服务端口"))
            portSubField = fi(NSRect(x: 176, y: 238, width: 236, height: 24))
            c.addSubview(portSubField)

            c.addSubview(fl(NSRect(x: 24, y: 204, width: 140, height: 18), "GPU 层数 (-ngl)"))
            layersField = fi(NSRect(x: 176, y: 200, width: 236, height: 24))
            c.addSubview(layersField)

            faCheck = NSButton(checkboxWithTitle: "启用 Flash Attention 加速 (-fa)", target: nil, action: nil)
            faCheck.frame = NSRect(x: 24, y: 170, width: 340, height: 22)
            c.addSubview(faCheck)

            kvqCheck = NSButton(checkboxWithTitle: "启用 KV Cache 8bit 量化（长上下文推荐必开）", target: nil, action: nil)
            kvqCheck.frame = NSRect(x: 24, y: 144, width: 380, height: 22)
            c.addSubview(kvqCheck)

            let warn = fl(NSRect(x: 24, y: 98, width: 400, height: 42),
                "内存参考（64GB 机型）：主 256K + 子 128K 共约占 53GB（含系统）。若仅跑单服务可将子服务关闭。保存后若服务已在运行会自动按新参数重启。")
            warn.font = .systemFont(ofSize: 11); warn.textColor = .secondaryLabelColor
            (warn.cell as? NSTextFieldCell)?.wraps = true
            c.addSubview(warn)

            settingsStatus = fl(NSRect(x: 24, y: 74, width: 400, height: 18), "")
            settingsStatus.font = .systemFont(ofSize: 11.5)
            c.addSubview(settingsStatus)

            let save = NSButton(title: "保存设置", target: self, action: #selector(saveSettings))
            save.frame = NSRect(x: 272, y: 24, width: 144, height: 34); save.keyEquivalent = "\r"
            c.addSubview(save)

            settingsWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 450, height: 406),
                styleMask: [.titled, .closable], backing: .buffered, defer: false)
            settingsWindow?.title = "高级推理设置"
            settingsWindow?.contentView = c
            settingsWindow?.isReleasedWhenClosed = false
        }
        ctxMainField.stringValue = String(cfgMain.context)
        ctxSubField.stringValue = String(cfgSub.context)
        portMainField.stringValue = String(cfgMain.port)
        portSubField.stringValue = String(cfgSub.port)
        layersField.stringValue = String(cfgNGL)
        faCheck.state = cfgFA ? .on : .off
        kvqCheck.state = cfgKVQ ? .on : .off
        settingsStatus.stringValue = ""
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.center()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    @objc func saveSettings() {
        func field(_ f: NSTextField, _ lo: Int, _ hi: Int, _ name: String) -> Int? {
            guard let v = Int(f.stringValue.trimmingCharacters(in: .whitespaces)), v >= lo, v <= hi else {
                settingsStatus.textColor = .systemRed
                settingsStatus.stringValue = "\(name) 需在 \(lo) – \(hi) 之间"
                return nil
            }
            return v
        }
        guard let cm = field(ctxMainField, 2048, 1048576, "主服务上下文"),
              let cs = field(ctxSubField, 2048, 1048576, "子服务上下文"),
              let pm = field(portMainField, 1025, 65535, "主服务端口"),
              let ps = field(portSubField, 1025, 65535, "子服务端口"),
              let ngl = field(layersField, 0, 999, "GPU 层数") else { return }
        if pm == ps {
            settingsStatus.textColor = .systemRed
            settingsStatus.stringValue = "主服务与子服务端口不能相同"
            return
        }

        let oldMainPort = cfgMain.port, oldSubPort = cfgSub.port
        let wasMainRunning = serverRunning(oldMainPort)
        let wasSubRunning = serverRunning(oldSubPort)

        cfgMain.context = cm; cfgSub.context = cs
        cfgMain.port = pm; cfgSub.port = ps
        cfgNGL = ngl; cfgFA = faCheck.state == .on; cfgKVQ = kvqCheck.state == .on
        if max(cm, cs) > 262144 && !cfgKVQ { cfgKVQ = true; kvqCheck.state = .on }
        saveCfg()
        syncServiceRows()

        settingsStatus.textColor = .systemGreen
        if let q = selectedQuant, quantDownloaded(q), (wasMainRunning || wasSubRunning) {
            settingsStatus.stringValue = "配置已保存，正在重启运行中的服务…"
            if wasMainRunning { killServer(oldMainPort) }
            if wasSubRunning  { killServer(oldSubPort) }
            DispatchQueue.global().async {
                Thread.sleep(forTimeInterval: 1.8)
                if wasMainRunning { launchServer(q, cfg: cfgMain) }
                if wasSubRunning  { launchServer(q, cfg: cfgSub) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                    self.settingsStatus.stringValue = "配置已保存并生效 ✓"
                    self.refresh()
                }
            }
        } else {
            settingsStatus.stringValue = "配置已保存（将在启动服务时生效）✓"
        }
    }

    // ---------- 后台定时刷新 ----------
    func refresh() {
        guard !refreshing else { return }
        refreshing = true
        let main = cfgMain, sub = cfgSub
        DispatchQueue.global(qos: .utility).async {
            let m = serverRunning(main.port)
            let s = serverRunning(sub.port)
            DispatchQueue.main.async {
                self.refreshing = false
                let state: MenuRunState = (m && s) ? .allOn : ((m || s) ? .partial : .allOff)
                if let img = dockMenuIcon(state, size: 19) {
                    self.statusItem?.button?.image = img
                }
                self.updateServiceMenuItem("tmain", service: main, running: m)
                self.updateServiceMenuItem("tsub", service: sub, running: s)

                self.mainDot?.image = statusDotImage(m, size: 20)
                self.subDot?.image = statusDotImage(s, size: 20)
                self.mainStatus?.stringValue = m ? "主服务运行中" : "主服务未运行"
                self.subStatus?.stringValue = s ? "子服务运行中" : "子服务未运行"
                self.mainStopBtn?.title = m ? "停止" : "启动"
                self.subStopBtn?.title = s ? "停止" : "启动"
                self.mainChatBtn?.isEnabled = m
            }
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
