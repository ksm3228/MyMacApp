import AppKit
import CoreWLAN
import CoreLocation
import SystemConfiguration

// MyApp v1.9 — 메뉴바: 네트워크(이름·다운/업로드 속도), 메뉴에 디스크·메모리 상태, 자동 업데이트

@main
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var netItem: NSStatusItem!
    var netButton: NSButton!
    var wifiSwitch: NSSwitch!
    var diskInfo: NSMenuItem!
    var memInfo: NSMenuItem!
    var netTimer: Timer?
    var updateTimer: Timer?
    var updating = false
    let releaseAPI = URL(string: "https://api.github.com/repos/ksm3228/MyMacApp/releases/latest")!
    let assetName = "MyApp-macOS-arm64.zip"

    let location = CLLocationManager()
    let store = SCDynamicStoreCreate(nil, "MyApp" as CFString, nil, nil)
    var lastIn: UInt64 = 0
    var lastOut: UInt64 = 0
    var lastTime = Date()
    var lastIface = ""

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        netItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        diskInfo = menuItem("디스크 확인 중…", #selector(openStorage), "")
        memInfo = menuItem("메모리 확인 중…", #selector(openActivityMonitor), "")
        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(makeNetRow())
        menu.addItem(.separator())
        menu.addItem(diskInfo)
        menu.addItem(.separator())
        menu.addItem(menuItem("업데이트 확인 (현재 v\(currentVersion))", #selector(checkUpdateManual), "u"))
        menu.addItem(.separator())
        menu.addItem(memInfo)
        menu.addItem(NSMenuItem(title: "종료  v\(currentVersion)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        netItem.menu = menu
        refreshStatus()

        location.requestWhenInUseAuthorization()

        tickNet()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tickNet() }
        t.tolerance = 0.2
        RunLoop.main.add(t, forMode: .common)   // 메뉴가 열려 있어도 갱신
        netTimer = t

        // 자동 업데이트: 실행 10초 뒤 한 번, 이후 10분마다
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.checkUpdate(manual: false) }
        updateTimer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in
            self?.checkUpdate(manual: false)
        }
    }

    // MARK: - 메뉴

    func menuItem(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    @objc func noop() {}

    // "클릭" 표시가 붙은 제목
    func clickTitle(_ text: String) -> NSAttributedString {
        let s = NSMutableAttributedString(string: "클릭  ", attributes: [
            .font: NSFont.boldSystemFont(ofSize: 13), .foregroundColor: NSColor.systemBlue])
        s.append(NSAttributedString(string: text, attributes: [
            .font: NSFont.menuFont(ofSize: 13), .foregroundColor: NSColor.labelColor]))
        return s
    }

    // 네트워크 줄: [클릭 + 상태 글자]  ……  와이파이 [스위치]
    func makeNetRow() -> NSMenuItem {
        let w: CGFloat = 400, h: CGFloat = 30
        let view = NSView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        view.autoresizingMask = [.width]

        let sw = NSSwitch()
        sw.controlSize = .small
        sw.target = self
        sw.action = #selector(toggleWifi(_:))
        let swSize = sw.fittingSize
        sw.frame = NSRect(x: w - swSize.width - 14, y: (h - swSize.height) / 2,
                          width: swSize.width, height: swSize.height)
        sw.autoresizingMask = [.minXMargin]

        let label = NSTextField(labelWithString: "와이파이")
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        label.sizeToFit()
        label.frame.origin = NSPoint(x: sw.frame.minX - label.frame.width - 6,
                                     y: (h - label.frame.height) / 2)
        label.autoresizingMask = [.minXMargin]

        let btn = NSButton(title: "", target: self, action: #selector(netRowClicked))
        btn.isBordered = false
        btn.alignment = .left
        (btn.cell as? NSButtonCell)?.lineBreakMode = .byTruncatingTail
        btn.frame = NSRect(x: 14, y: 3, width: label.frame.minX - 22, height: h - 6)
        btn.autoresizingMask = [.width]
        btn.attributedTitle = clickTitle("확인 중…")

        view.addSubview(btn)
        view.addSubview(label)
        view.addSubview(sw)
        netButton = btn
        wifiSwitch = sw

        let item = NSMenuItem()
        item.view = view
        return item
    }

    @objc func netRowClicked() {
        netItem.menu?.cancelTracking()
        openNetwork()
    }

    @objc func toggleWifi(_ sender: NSSwitch) {
        let on = sender.state == .on
        guard let iface = CWWiFiClient.shared().interface() else { return }
        do {
            try iface.setPower(on)
        } catch {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
            p.arguments = ["-setairportpower", iface.interfaceName ?? "en0", on ? "on" : "off"]
            try? p.run()
        }
    }

    // 메뉴를 열 때마다 디스크·메모리 갱신
    func menuWillOpen(_ menu: NSMenu) { refreshStatus() }

    func refreshStatus() {
        diskInfo.attributedTitle = clickTitle(diskText())
        memInfo.title = memoryText()
    }

    // MARK: - 디스크

    func diskText() -> String {
        let root = URL(fileURLWithPath: "/")
        guard let v = try? root.resourceValues(forKeys: [
                .volumeAvailableCapacityForImportantUsageKey,
                .volumeTotalCapacityKey
              ]),
              let free = v.volumeAvailableCapacityForImportantUsage,
              let total = v.volumeTotalCapacity else {
            return "디스크 용량을 읽지 못했습니다"
        }
        let freeGB = Double(free) / 1_000_000_000
        let totalGB = Double(total) / 1_000_000_000
        return String(format: "디스크  사용 %.0f GB / 전체 %.0f GB · 남은 %.0f GB",
                      totalGB - freeGB, totalGB, freeGB)
    }

    @objc func openStorage() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.settings.Storage") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - 메모리

    func memoryText() -> String {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        let gib = 1_073_741_824.0
        let total = Double(ProcessInfo.processInfo.physicalMemory) / gib
        guard kr == KERN_SUCCESS else { return "메모리 정보를 읽지 못했습니다" }
        let page = Double(vm_kernel_page_size)
        let usedPages = Double(stats.internal_page_count) - Double(stats.purgeable_count)
                      + Double(stats.wire_count) + Double(stats.compressor_page_count)
        let used = usedPages * page / gib
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let freePct = sysctlbyname("kern.memorystatus_level", &level, &size, nil, 0) == 0 ? " · 여유 \(level)%" : ""
        return String(format: "메모리  사용 %.1f GB / 전체 %.0f GB", used, total) + freePct
    }

    @objc func openActivityMonitor() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
    }

    // MARK: - 네트워크

    @objc func openNetwork() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    func primaryInterface() -> String? {
        guard let store,
              let dict = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
        else { return nil }
        return dict["PrimaryInterface"] as? String
    }

    func readBytes(_ name: String) -> (UInt64, UInt64)? {
        var ptr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ptr) == 0, let first = ptr else { return nil }
        defer { freeifaddrs(ptr) }
        var result: (UInt64, UInt64)?
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = p.pointee
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_LINK),
                  String(cString: ifa.ifa_name) == name,
                  let data = ifa.ifa_data else { continue }
            let d = data.assumingMemoryBound(to: if_data.self).pointee
            result = (UInt64(d.ifi_ibytes), UInt64(d.ifi_obytes))
        }
        return result
    }

    func fmt(_ bps: Double) -> String {
        if bps < 1024 * 1000 { return "\(Int(bps / 1024)) KB/s" }
        return String(format: "%.1f MB/s", bps / 1024 / 1024)
    }

    @objc func tickNet() {
        let now = Date()
        let iface = primaryInterface()
        let wifi = CWWiFiClient.shared().interface()

        var symbol = "wifi.slash"
        var name: String? = nil
        var kind = "연결 없음"
        var down = 0.0, up = 0.0

        if let iface {
            if iface == wifi?.interfaceName {
                symbol = "wifi"
                let ssid = wifi?.ssid() ?? "Wi-Fi"
                name = ssid.count > 16 ? String(ssid.prefix(15)) + "…" : ssid
                kind = "Wi-Fi: \(ssid)"
            } else {
                symbol = "cable.connector"
                kind = "유선 (\(iface))"
            }
            if let b = readBytes(iface) {
                let dt = now.timeIntervalSince(lastTime)
                if iface == lastIface, dt > 0, b.0 >= lastIn, b.1 >= lastOut {
                    down = Double(b.0 - lastIn) / dt
                    up = Double(b.1 - lastOut) / dt
                }
                lastIn = b.0
                lastOut = b.1
            }
        }
        lastIface = iface ?? ""
        lastTime = now

        netItem.button?.image = render(symbol: symbol, name: name, down: down, up: up)
        netButton?.attributedTitle = clickTitle("\(kind)   ↓\(fmt(down))  ↑\(fmt(up))")
        wifiSwitch?.isEnabled = wifi != nil
        wifiSwitch?.state = (wifi?.powerOn() ?? false) ? .on : .off
    }

    func render(symbol: String, name: String?, down: Double, up: Double) -> NSImage {
        let nameAttr: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.black]
        let speedAttr: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular), .foregroundColor: NSColor.black]

        let downStr = "↓" + fmt(down) as NSString
        let upStr = "↑" + fmt(up) as NSString
        let speedW = max(("↓000 KB/s" as NSString).size(withAttributes: speedAttr).width,
                         ("↓00.0 MB/s" as NSString).size(withAttributes: speedAttr).width)
        let nameSize = name.map { ($0 as NSString).size(withAttributes: nameAttr) } ?? .zero

        let iconW: CGFloat = 16, gap: CGFloat = 4, h: CGFloat = 22
        let w = ceil(iconW + gap + (name != nil ? nameSize.width + gap : 0) + speedW)
        let sym = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))

        let img = NSImage(size: NSSize(width: w, height: h), flipped: false) { _ in
            var x: CGFloat = 0
            if let sym {
                let s = sym.size
                sym.draw(in: NSRect(x: x + (iconW - s.width) / 2, y: (h - s.height) / 2,
                                    width: s.width, height: s.height))
            }
            x += iconW + gap
            if let name {
                (name as NSString).draw(at: NSPoint(x: x, y: (h - nameSize.height) / 2), withAttributes: nameAttr)
                x += nameSize.width + gap
            }
            downStr.draw(at: NSPoint(x: x, y: 10), withAttributes: speedAttr)
            upStr.draw(at: NSPoint(x: x, y: 0), withAttributes: speedAttr)
            return true
        }
        img.isTemplate = true
        return img
    }

    // MARK: - 자동 업데이트

    var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }
        let y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0
            let q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }

    func alert(_ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "MyApp"
        a.informativeText = text
        a.runModal()
    }

    @objc func checkUpdateManual() { checkUpdate(manual: true) }

    func checkUpdate(manual: Bool) {
        guard !updating else { return }
        var req = URLRequest(url: releaseAPI)
        req.setValue("MyApp", forHTTPHeaderField: "User-Agent")
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 20
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            DispatchQueue.main.async { self?.handleRelease(data: data, manual: manual) }
        }.resume()
    }

    func handleRelease(data: Data?, manual: Bool) {
        guard let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String,
              let assets = json["assets"] as? [[String: Any]],
              let urlStr = assets.first(where: { ($0["name"] as? String) == assetName })?["browser_download_url"] as? String,
              let url = URL(string: urlStr) else {
            if manual { alert("업데이트 정보를 가져오지 못했습니다. 네트워크를 확인해 주세요.") }
            return
        }
        let latest = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard isNewer(latest, than: currentVersion) else {
            if manual { alert("최신 버전입니다 (v\(currentVersion)).") }
            return
        }
        install(from: url, manual: manual)
    }

    func install(from url: URL, manual: Bool) {
        let appPath = Bundle.main.bundlePath
        if appPath.contains("/AppTranslocation/") {
            if manual { alert("앱을 응용 프로그램 폴더로 옮긴 뒤 다시 실행해 주세요.") }
            return
        }
        updating = true
        URLSession.shared.downloadTask(with: url) { [weak self] tmp, _, _ in
            let fm = FileManager.default
            let dir = fm.temporaryDirectory.appendingPathComponent("MyAppUpdate-\(UUID().uuidString)")
            let zip = dir.appendingPathComponent("app.zip")
            let newApp = dir.appendingPathComponent("MyApp.app")
            var ok = false
            if let tmp {
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                if (try? fm.moveItem(at: tmp, to: zip)) != nil {
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                    p.arguments = ["-x", "-k", zip.path, dir.path]
                    if (try? p.run()) != nil {
                        p.waitUntilExit()
                        ok = p.terminationStatus == 0 && fm.fileExists(atPath: newApp.path)
                    }
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                if ok {
                    self.relaunch(newApp: newApp.path, appPath: appPath, tempDir: dir.path)
                } else {
                    self.updating = false
                    if manual { self.alert("업데이트 파일을 내려받지 못했습니다.") }
                }
            }
        }.resume()
    }

    func relaunch(newApp: String, appPath: String, tempDir: String) {
        let pid = ProcessInfo.processInfo.processIdentifier
        let script = """
        while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done
        rm -rf "\(appPath)"
        ditto "\(newApp)" "\(appPath)"
        xattr -dr com.apple.quarantine "\(appPath)" 2>/dev/null
        open "\(appPath)"
        rm -rf "\(tempDir)"
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script]
        do {
            try p.run()
            NSApp.terminate(nil)
        } catch {
            updating = false
        }
    }
}
