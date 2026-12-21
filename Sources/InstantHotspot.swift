import AppKit
import ApplicationServices

// 인스턴트 핫스팟: 시스템 설정 › Wi-Fi 화면에서 아이폰 핫스팟 항목의 '연결' 동작을 대신 실행
// lidguard(MIT, © 2026 carg)의 InstantHotspot.swift 방식을 따름.
// 다른 와이파이 항목, 전원 스위치, 화면 좌표는 절대 누르지 않음.
enum InstantHotspot {
    static var enabled: Bool { UserDefaults.standard.bool(forKey: "instantHotspot") }
    static var trusted: Bool { AXIsProcessTrusted() }
    static var available: Bool { enabled && trusted }

    /// 사용자가 켤 때만 권한 요청 창 표시
    static func requestPermission() {
        guard !trusted else { return }
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    enum Result { case pressed, uncertain, missing, cancelled, unavailable, alreadyOn }

    private static let settingsID = "com.apple.systempreferences"
    private static let wifiURL = URL(string: "x-apple.systempreferences:com.apple.wifi-settings-extension")!
    private static let actionLabels: Set<String> = ["연결", "Connect", "Join"]

    private static func value(_ e: AXUIElement, _ key: String) -> CFTypeRef? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, key as CFString, &v) == .success else { return nil }
        return v
    }
    private static func children(_ e: AXUIElement) -> [AXUIElement] {
        value(e, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }
    private static func identifier(_ e: AXUIElement) -> String {
        value(e, kAXIdentifierAttribute) as? String ?? ""
    }
    private static func text(_ e: AXUIElement) -> String? {
        guard value(e, kAXRoleAttribute) as? String == kAXStaticTextRole else { return nil }
        return value(e, kAXValueAttribute) as? String
    }

    private struct Target {
        let element: AXUIElement
        let action: String
    }

    private enum Found {
        case target(Target)
        case alreadyOn
        case notYet
    }

    private static func find(in app: AXUIElement, phone: String, deadline: TimeInterval) -> Found {
        guard let windows = value(app, kAXWindowsAttribute) as? [AXUIElement],
              let window = windows.first(where: { identifier($0) == "Main" }) ?? windows.first else { return .notYet }
        if children(window).contains(where: { value($0, kAXRoleAttribute) as? String == "AXSheet" }) { return .notYet }
        var queue = [window]
        var index = 0
        var matches: [Target] = []
        var markers = 0
        while index < queue.count && index < 90 {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return .notYet }
            let parent = queue[index]
            index += 1
            let items = children(parent)
            if items.contains(where: { identifier($0) == "wifi-current-network-name" && text($0) == phone }) {
                return .alreadyOn
            }
            // 개인용 핫스팟 묶음: 이름, (자물쇠), 핫스팟 아이콘이 나란히 있음
            //  - 이전 macOS: wifi-network-<이름>-secure / wifi-network-<이름>-hotspot
            //  - macOS 26.7: lock.fill / personalhotspot
            let hotspotIDs: Set<String> = ["wifi-network-\(phone)-hotspot", "personalhotspot"]
            let lockIDs: Set<String> = ["wifi-network-\(phone)-secure", "lock.fill"]
            for i in items.indices where hotspotIDs.contains(identifier(items[i])) {
                guard i > 0 else { continue }
                var j = i - 1
                if j > 0 && lockIDs.contains(identifier(items[j])) { j -= 1 }
                let e = items[j]
                guard text(e) == phone else { continue }
                markers += 1
                guard value(e, kAXEnabledAttribute) as? Bool != false else { continue }
                var raw: CFArray?
                guard AXUIElementCopyActionNames(e, &raw) == .success, let names = raw as? [String] else { continue }
                let picks = names.filter { name in
                    var label: CFString?
                    _ = AXUIElementCopyActionDescription(e, name as CFString, &label)
                    return actionLabels.contains((label as String?) ?? name)
                }
                if picks.count == 1 { matches.append(Target(element: e, action: picks[0])) }
            }
            for item in items {
                let role = value(item, kAXRoleAttribute) as? String ?? ""
                if ["AXSplitGroup", "AXScrollArea", "AXGroup", "AXUnknown"].contains(role) { queue.append(item) }
            }
        }
        // 정확히 하나일 때만 누름
        guard markers == 1, matches.count == 1 else { return .notYet }
        return .target(matches[0])
    }

    /// 진단: 시스템 설정 › Wi-Fi 화면의 항목 구조를 글로 정리 (아무것도 누르지 않음)
    static func diagnose(phone: String?) -> String {
        var lines: [String] = []
        let v = ProcessInfo.processInfo.operatingSystemVersion
        lines.append("macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion) · 손쉬운 사용 권한: \(trusted ? "있음" : "없음") · 순위의 핫스팟 이름: \(phone ?? "없음")")
        guard trusted else { return lines.joined(separator: "\n") }
        _ = NSWorkspace.shared.open(wifiURL)
        let deadline = Date().addingTimeInterval(8)
        var app: AXUIElement?
        while Date() < deadline {
            if let r = NSRunningApplication.runningApplications(withBundleIdentifier: settingsID).first {
                let a = AXUIElementCreateApplication(r.processIdentifier)
                if let w = value(a, kAXWindowsAttribute) as? [AXUIElement], !w.isEmpty { app = a; break }
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        Thread.sleep(forTimeInterval: 2.5)   // 목록이 채워질 시간
        guard let app, let windows = value(app, kAXWindowsAttribute) as? [AXUIElement] else {
            lines.append("시스템 설정 창을 읽지 못함")
            return lines.joined(separator: "\n")
        }
        AXUIElementSetMessagingTimeout(app, 1.0)
        var count = 0
        func walk(_ e: AXUIElement, _ depth: Int) {
            guard count < 600, depth < 25 else { return }
            count += 1
            let role = value(e, kAXRoleAttribute) as? String ?? ""
            let id = identifier(e)
            let val = (value(e, kAXValueAttribute) as? String) ?? ""
            let title = (value(e, kAXTitleAttribute) as? String) ?? ""
            let desc = (value(e, kAXDescriptionAttribute) as? String) ?? ""
            var acts = ""
            var raw: CFArray?
            if AXUIElementCopyActionNames(e, &raw) == .success, let names = raw as? [String] {
                let labels = names.filter { !$0.hasPrefix("AXScrollTo") && $0 != "AXShowMenu" }.map { n -> String in
                    var label: CFString?
                    _ = AXUIElementCopyActionDescription(e, n as CFString, &label)
                    return (label as String?) ?? n
                }
                if !labels.isEmpty { acts = " acts=[\(labels.joined(separator: ","))]" }
            }
            let info = [id.isEmpty ? "" : "id=\(id)", val.isEmpty ? "" : "v=\(val)",
                        title.isEmpty ? "" : "t=\(title)", desc.isEmpty ? "" : "d=\(desc)"]
                .filter { !$0.isEmpty }.joined(separator: " ")
            if !info.isEmpty || !acts.isEmpty || depth < 3 {
                lines.append(String(repeating: " ", count: depth) + role + " " + info + acts)
            }
            for c in children(e) { walk(c, depth + 1) }
        }
        for w in windows { walk(w, 0) }
        return lines.joined(separator: "\n")
    }

    /// 백그라운드에서 호출. 최대 15초 동안 와이파이 화면에서 핫스팟 항목을 찾아 '연결' 실행
    static func select(phone: String, stillNeeded: () -> Bool) -> Result {
        guard available else { return .unavailable }
        let workspace = NSWorkspace.shared
        let previous = workspace.frontmostApplication
        let wasOpen = NSRunningApplication.runningApplications(withBundleIdentifier: settingsID).first
        let hadWindows = wasOpen.flatMap {
            value(AXUIElementCreateApplication($0.processIdentifier), kAXWindowsAttribute) as? [AXUIElement]
        }?.isEmpty == false
        var settings: NSRunningApplication?
        defer {
            // 우리가 연 창이면 숨기고, 원래 앞에 있던 앱으로 돌려놓기
            if let settings, settings.isActive, previous?.bundleIdentifier != settingsID {
                if !hadWindows { _ = settings.hide() }
                if let previous, !previous.isTerminated { _ = previous.activate(options: []) }
            }
        }
        guard workspace.open(wifiURL) else { return .unavailable }
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        repeat {
            if let running = NSRunningApplication.runningApplications(withBundleIdentifier: settingsID).first {
                settings = running
                let app = AXUIElementCreateApplication(running.processIdentifier)
                AXUIElementSetMessagingTimeout(app, 0.6)
                switch find(in: app, phone: phone, deadline: deadline) {
                case .alreadyOn:
                    return .alreadyOn
                case .target(let t):
                    guard enabled, trusted, stillNeeded() else { return .cancelled }
                    let r = AXUIElementPerformAction(t.element, t.action as CFString)
                    return r == .success ? .pressed : .uncertain
                case .notYet:
                    break
                }
            }
            if !enabled || !trusted || !stillNeeded() { return .cancelled }
            Thread.sleep(forTimeInterval: 0.45)
        } while ProcessInfo.processInfo.systemUptime < deadline
        return .missing
    }
}
