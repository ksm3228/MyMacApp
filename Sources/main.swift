import AppKit

// MyApp v1.1 — 메뉴바에 남은 디스크 용량 표시

@main
final class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    let infoItem = NSMenuItem(title: "확인 중…", action: nil, keyEquivalent: "")
    var timer: Timer?

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "💾"

        let menu = NSMenu()
        menu.addItem(infoItem)
        menu.addItem(.separator())

        let refreshItem = NSMenuItem(title: "새로고침", action: #selector(refresh), keyEquivalent: "r")
        refreshItem.target = self
        menu.addItem(refreshItem)

        let storageItem = NSMenuItem(title: "저장 공간 관리 열기", action: #selector(openStorage), keyEquivalent: "")
        storageItem.target = self
        menu.addItem(storageItem)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu

        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    @objc func refresh() {
        let root = URL(fileURLWithPath: "/")
        guard let v = try? root.resourceValues(forKeys: [
                .volumeAvailableCapacityForImportantUsageKey,
                .volumeTotalCapacityKey
              ]),
              let free = v.volumeAvailableCapacityForImportantUsage,
              let total = v.volumeTotalCapacity else {
            statusItem.button?.title = "💾 ?"
            infoItem.title = "용량을 읽지 못했습니다"
            return
        }

        let freeGB = Double(free) / 1_000_000_000
        let totalGB = Double(total) / 1_000_000_000
        let usedGB = totalGB - freeGB

        statusItem.button?.title = String(format: "💾 %.0fGB", freeGB)
        infoItem.title = String(format: "Macintosh HD  사용 %.0f GB / 전체 %.0f GB · 남은 %.0f GB",
                                usedGB, totalGB, freeGB)
    }

    @objc func openStorage() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.settings.Storage") {
            NSWorkspace.shared.open(url)
        }
    }
}
