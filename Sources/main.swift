import AppKit
import CoreWLAN
import CoreLocation
import SystemConfiguration

// MyApp v1.3 — 메뉴바: 네트워크(이름·다운/업로드 속도)

@main
final class AppDelegate: NSObject, NSApplicationDelegate {
    var netItem: NSStatusItem!
    let netInfo = NSMenuItem(title: "확인 중…", action: nil, keyEquivalent: "")
    var netTimer: Timer?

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
        netItem.menu = makeMenu(info: netInfo, extra: [
            menuItem("네트워크 설정 열기", #selector(openNetwork), "")
        ])

        location.requestWhenInUseAuthorization()

        tickNet()
        netTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tickNet() }
        netTimer?.tolerance = 0.2
    }

    // MARK: - 메뉴

    func menuItem(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    func makeMenu(info: NSMenuItem, extra: [NSMenuItem]) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(info)
        menu.addItem(.separator())
        extra.forEach { menu.addItem($0) }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        return menu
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
        netInfo.title = "\(kind)   ↓\(fmt(down))  ↑\(fmt(up))"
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
}
