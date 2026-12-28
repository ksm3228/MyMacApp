import AppKit
import SwiftUI
import UniformTypeIdentifiers
import CoreWLAN
import CoreLocation
import SystemConfiguration
import IOKit
import IOKit.ps
import ServiceManagement

// MyApp v6.14 — 메뉴바: 네트워크(이름·다운/업로드 속도), 클릭하면 패널(네트워크·저장 공간·메모리), 자동 업데이트

// MARK: - 패널 데이터

final class Stats: ObservableObject {
    @Published var symbol = "wifi"
    @Published var name = "확인 중…"
    @Published var kind = ""
    @Published var down = "0 KB/s"
    @Published var up = "0 KB/s"
    @Published var wifiAvailable = false
    @Published var wifiOn = false
    @Published var diskUsed = 0.0
    @Published var diskTotal = 0.0
    @Published var memUsed = 0.0
    @Published var memTotal = 0.0
    @Published var memFreePct: Int? = nil
    @Published var version = ""
    @Published var barMode: String = UserDefaults.standard.string(forKey: "barMode") ?? "network" {
        didSet { UserDefaults.standard.set(barMode, forKey: "barMode") }
    }
    static let defaultOrder = ["network", "storage", "bluetooth", "battery", "apps", "sleep", "memo"]
    @Published var order: [String] = {
        let saved = UserDefaults.standard.stringArray(forKey: "sectionOrder") ?? []
        let valid = saved.filter { Stats.defaultOrder.contains($0) }
        return valid + Stats.defaultOrder.filter { !valid.contains($0) }
    }() {
        didSet { UserDefaults.standard.set(order, forKey: "sectionOrder") }
    }

    func move(_ id: String, by delta: Int) {
        guard let i = order.firstIndex(of: id) else { return }
        let j = i + delta
        guard j >= 0, j < order.count else { return }
        order.swapAt(i, j)
    }
    @Published var btDevices: [BTDevice] = []
    @Published var btLoaded = false
    @Published var hasBattery = false
    @Published var batPct = 0
    @Published var batCharging = false
    @Published var batOnAC = false
    @Published var batTime = ""
    @Published var batCycles: Int? = nil
    @Published var batHealth: Int? = nil
}

struct BTLevel: Hashable {
    let label: String   // "" / "왼쪽" / "오른쪽" / "케이스"
    let pct: Int
}

struct BTDevice: Identifiable {
    let id: String
    let name: String
    let symbol: String
    var levels: [BTLevel]
}

func batteryGlyph(_ pct: Int) -> String {
    switch pct {
    case 88...: return "battery.100"
    case 63...: return "battery.75"
    case 38...: return "battery.50"
    case 13...: return "battery.25"
    default: return "battery.0"
    }
}

struct PanelActions {
    var setWifi: (Bool) -> Void
    var openNetwork: () -> Void
    var openStorage: () -> Void
    var openActivityMonitor: () -> Void
    var openBluetooth: () -> Void
    var openBattery: () -> Void
    var openRanking: () -> Void
    var openURL: (URL) -> Void
    var openClaude: () -> Void
    var checkUpdate: () -> Void
    var quit: () -> Void
}

// MARK: - 패널 화면

// 사운드 메뉴와 같은 메뉴 재질 배경 (항상 활성 상태로 또렷하게)
struct PanelBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .menu
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

struct PanelView: View {
    @Environment(\.colorScheme) var scheme
    @ObservedObject var keeper = WifiKeeper.shared
    @ObservedObject var sleeper = SleepGuard.shared
    @ObservedObject var s: Stats
    let actions: PanelActions

    var memColor: Color {
        guard let p = s.memFreePct else { return .secondary }
        if p < 20 { return .red }
        if p < 45 { return .orange }
        return .secondary
    }

    func header(_ title: String, _ action: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal").font(.system(size: 12)).foregroundColor(.secondary)
            Text(title).font(.system(size: 15, weight: .semibold))
            Spacer()
            Button("설정…", action: action).controlSize(.small)
        }
    }

    // 왼쪽/오른쪽/케이스 그림 이름 (없으면 nil → 글자로 표시)
    func partSymbol(_ label: String, device: String) -> String? {
        let pro = device.lowercased().contains("pro")
        let candidates: [String]
        switch label {
        case "왼쪽": candidates = pro ? ["airpodspro.left", "airpod.left"] : ["airpod.left"]
        case "오른쪽": candidates = pro ? ["airpodspro.right", "airpod.right"] : ["airpod.right"]
        case "케이스": candidates = pro ? ["airpodspro.chargingcase.wireless", "airpods.chargingcase", "case"]
                                       : ["airpods.chargingcase", "airpods.chargingcase.wireless", "case"]
        default: return nil
        }
        return candidates.first { NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil }
    }

    func levelView(_ lv: BTLevel, device: String) -> some View {
        HStack(spacing: 4) {
            if let sym = partSymbol(lv.label, device: device) {
                Image(systemName: sym).font(.system(size: 15)).foregroundColor(.primary)
            } else if !lv.label.isEmpty {
                Text(lv.label).font(.system(size: 11)).foregroundColor(.secondary)
            }
            Text("\(lv.pct)%").font(.system(size: 13).monospacedDigit())
                .foregroundColor(lv.pct <= 20 ? .red : .secondary)
            Image(systemName: batteryGlyph(lv.pct))
                .font(.system(size: 14))
                .foregroundColor(lv.pct <= 20 ? .red : .secondary)
        }
        .lineLimit(1)
        .fixedSize()
    }

    var batSymbol: String {
        if s.batCharging { return "battery.100.bolt" }
        switch s.batPct {
        case 88...: return "battery.100"
        case 63...: return "battery.75"
        case 38...: return "battery.50"
        case 13...: return "battery.25"
        default: return "battery.0"
        }
    }

    var batState: String {
        if s.batCharging { return "충전 중" }
        if s.batOnAC { return "전원 연결됨" }
        return "배터리 사용 중"
    }

    @State private var dragging: String? = nil
    @AppStorage("memoText") private var memo = ""
    @AppStorage("wifiOnUnplug") private var wifiOnUnplug = true
    @State private var memoCopied = false
    @State private var contentHeight: CGFloat = 400

    // 화면 높이에서 메뉴바·제목줄·상태줄·여백을 뺀 만큼만 칸 영역으로 사용
    var maxScrollHeight: CGFloat {
        let h = NSScreen.main?.visibleFrame.height ?? 800
        return max(240, h - 170)
    }

    @ViewBuilder func section(_ id: String) -> some View {
        switch id {
        case "network": networkSection
        case "storage": storageSection
        case "bluetooth": bluetoothSection
        case "apps": appsSection
        case "sleep": sleepSection
        case "memo": memoSection
        default: batterySection
        }
    }

    @ViewBuilder var networkSection: some View {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "line.3.horizontal").font(.system(size: 12)).foregroundColor(.secondary)
                    Text("네트워크").font(.system(size: 15, weight: .semibold))
                    Spacer()
                    Text("와이파이").font(.system(size: 14)).foregroundColor(.secondary)
                    Toggle("", isOn: Binding(get: { s.wifiOn }, set: { actions.setWifi($0) }))
                        .toggleStyle(BlueSwitchStyle()).labelsHidden()
                        .disabled(!s.wifiAvailable)
                    Button("설정…") { actions.openNetwork() }.controlSize(.small)
                }
                HStack(spacing: 12) {
                    Image(systemName: s.symbol)
                        .font(.system(size: 20))
                        .foregroundColor(.accentColor)
                        .frame(width: 26)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(s.name).font(.system(size: 14, weight: .medium)).lineLimit(1)
                        Text(s.kind).font(.system(size: 11)).foregroundColor(.secondary).lineLimit(1)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 1) {
                        Text("↓ \(s.down)").font(.system(size: 13).monospacedDigit())
                        Text("↑ \(s.up)").font(.system(size: 13).monospacedDigit()).foregroundColor(.secondary)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))

                // 와이파이 우선순위 자동 전환
                HStack(spacing: 8) {
                    Toggle("자동 전환", isOn: $keeper.autoSwitch)
                        .toggleStyle(BlueCheckboxStyle())
                        .font(.system(size: 13))
                    Toggle("랜선 빠지면 와이파이 켜기", isOn: $wifiOnUnplug)
                        .toggleStyle(BlueCheckboxStyle())
                        .font(.system(size: 12))
                        .lineLimit(1)
                        .fixedSize()
                    if keeper.busy { ProgressView().controlSize(.small) }
                    Spacer()
                    Menu("연결") {
                        if keeper.ranking.isEmpty && keeper.saved.isEmpty {
                            Text("저장된 네트워크 없음")
                        }
                        ForEach(keeper.ranking, id: \.self) { n in
                            Button("\(n)") { keeper.manualSwitch(n) }
                        }
                        let others = keeper.saved.filter { !keeper.ranking.contains($0) }
                        if !others.isEmpty && !keeper.ranking.isEmpty { Divider() }
                        ForEach(others, id: \.self) { n in
                            Button(n) { keeper.manualSwitch(n) }
                        }
                    }
                    .fixedSize()
                    .controlSize(.small)
                    Button("순위…") { actions.openRanking() }.controlSize(.small)
                }
                if !keeper.status.isEmpty {
                    Text(keeper.status).font(.system(size: 11)).foregroundColor(.secondary).lineLimit(1)
                } else if keeper.autoSwitch && keeper.ranking.isEmpty {
                    Text("[순위…]에서 우선순위를 먼저 정해 주세요").font(.system(size: 12)).foregroundColor(.orange)
                }
            }
    }

    @ViewBuilder var sleepSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "line.3.horizontal").font(.system(size: 12)).foregroundColor(.secondary)
                Text("잠자기 방지").font(.system(size: 15, weight: .semibold))
                Spacer()
                if sleeper.lidUntil != nil {
                    Text("닫아도 \(sleeper.remaining(sleeper.lidUntil)) 남음")
                        .font(.system(size: 11).monospacedDigit()).foregroundColor(.accentColor)
                }
                if sleeper.openUntil != nil {
                    Text("열린 동안 \(sleeper.remaining(sleeper.openUntil))")
                        .font(.system(size: 11).monospacedDigit()).foregroundColor(.accentColor)
                }
            }
            HStack(spacing: 6) {
                Text("닫아도").font(.system(size: 12)).lineLimit(1).fixedSize().frame(width: 52, alignment: .leading)
                    .help("뚜껑을 닫아도 켜 두기 (관리자 암호 필요)")
                Picker("", selection: Binding(get: { sleeper.lidChoice }, set: { sleeper.selectLid($0) })) {
                    ForEach(SleepGuard.lidOptions.indices, id: \.self) { i in Text(SleepGuard.lidOptions[i].0).tag(i) }
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.small)
            }
            HStack(spacing: 6) {
                Text("열린 동안").font(.system(size: 12)).lineLimit(1).fixedSize().frame(width: 52, alignment: .leading)
                    .help("뚜껑이 열렸을 때만 켜 두기")
                Picker("", selection: Binding(get: { sleeper.openChoice }, set: { sleeper.selectOpen($0) })) {
                    ForEach(SleepGuard.openOptions.indices, id: \.self) { i in Text(SleepGuard.openOptions[i].0).tag(i) }
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.small)
            }
            if !sleeper.message.isEmpty {
                Text(sleeper.message).font(.system(size: 11)).foregroundColor(.secondary).lineLimit(1)
            }
        }
    }

    func quickLink(_ name: String, symbol: String = "", letter: String? = nil, color: Color,
                   _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                RoundedRectangle(cornerRadius: 6).fill(color).frame(width: 24, height: 24)
                if let letter {
                    Text(letter).font(.system(size: 15, weight: .heavy)).foregroundColor(.white)
                } else {
                    Image(systemName: symbol).font(.system(size: 12, weight: .semibold)).foregroundColor(.white)
                }
            }
        }
        .buttonStyle(.plain)
        .help(name)
    }

    @ViewBuilder var appsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "line.3.horizontal").font(.system(size: 12)).foregroundColor(.secondary)
                Text("내 웹앱").font(.system(size: 15, weight: .semibold))
                    .padding(.trailing, 4)
                quickLink("넷플릭스", letter: "N", color: Color(red: 0.90, green: 0.04, blue: 0.08)) {
                    actions.openURL(URL(string: "https://www.netflix.com")!)
                }
                quickLink("유튜브", symbol: "play.rectangle.fill", color: Color(red: 1.0, green: 0.0, blue: 0.0)) {
                    actions.openURL(URL(string: "https://www.youtube.com")!)
                }
                quickLink("클로드", symbol: "sparkle", color: Color(red: 0.85, green: 0.47, blue: 0.34)) {
                    actions.openClaude()
                }
                Spacer()
                Button("설정…") { actions.openURL(URL(string: "https://github.com/ksm3228/MyMacApp/releases")!) }
                    .controlSize(.small)
            }
            WebAppsGrid(open: actions.openURL)
        }
    }

    // 0: 여유, 1: 주의(40GB·20% 미만), 2: 부족(20GB·10% 미만)
    var diskLevel: Int {
        guard s.diskTotal > 0 else { return 0 }
        let free = s.diskTotal - s.diskUsed
        let ratio = free / s.diskTotal
        if free < 20 || ratio < 0.10 { return 2 }
        if free < 40 || ratio < 0.20 { return 1 }
        return 0
    }

    var diskColor: Color {
        switch diskLevel {
        case 2: return .red
        case 1: return .orange
        default: return Color(red: 0.0, green: 0.48, blue: 1.0)
        }
    }

    @ViewBuilder var storageSection: some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal").font(.system(size: 12)).foregroundColor(.secondary)
            Image(systemName: "internaldrive.fill").font(.system(size: 14)).foregroundColor(.secondary)
            Text("Macintosh HD").font(.system(size: 12)).foregroundColor(.secondary).lineLimit(1).fixedSize()
            // 막대: 남는 폭에 맞춰 늘고 줄어듦 (최대 140)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.10))
                    Capsule().fill(diskColor)
                        .frame(width: g.size.width * CGFloat(s.diskTotal > 0 ? min(1, s.diskUsed / s.diskTotal) : 0))
                }
            }
            .frame(minWidth: 40, maxWidth: 140)
            .frame(height: 8)
            .frame(maxWidth: .infinity)
            Button { actions.openStorage() } label: {
                Text(String(format: "%.2f GB / %.2f GB", s.diskTotal - s.diskUsed, s.diskTotal))
                    .font(.system(size: 12, weight: diskLevel > 0 ? .semibold : .regular).monospacedDigit())
                    .foregroundColor(diskLevel > 0 ? diskColor : .primary)
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("남은 용량 / 전체 · 누르면 저장 공간 설정")
        }
    }

    // 메모: 복붙용 임시 메모 (지우기 전까지 유지)
    @ViewBuilder var memoSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal").font(.system(size: 12)).foregroundColor(.secondary)
                Text("메모").font(.system(size: 15, weight: .semibold))
                Spacer()
                Button("붙여넣기") {
                    if let t = NSPasteboard.general.string(forType: .string) {
                        memo = memo.isEmpty ? t : memo + "\n" + t
                    }
                }
                .controlSize(.small)
                Button(memoCopied ? "복사됨" : "복사") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(memo, forType: .string)
                    memoCopied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { memoCopied = false }
                }
                .controlSize(.small)
                .disabled(memo.isEmpty)
                Button("지우기") { memo = "" }
                    .controlSize(.small)
                    .disabled(memo.isEmpty)
            }
            TextEditor(text: $memo)
                .font(.system(size: 13))
                .frame(height: 64)
                .padding(4)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
        }
    }

    @ViewBuilder var bluetoothSection: some View {
            VStack(alignment: .leading, spacing: 6) {
                header("블루투스", actions.openBluetooth)
                if !s.btLoaded {
                    Text("확인 중…").font(.system(size: 14)).foregroundColor(.secondary)
                } else if s.btDevices.isEmpty {
                    Text("연결된 기기 없음").font(.system(size: 14)).foregroundColor(.secondary)
                } else {
                    VStack(spacing: 5) {
                        ForEach(s.btDevices) { d in
                            HStack(spacing: 10) {
                                ZStack {
                                    Circle().fill(Color.accentColor).frame(width: 24, height: 24)
                                    Image(systemName: d.symbol)
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundColor(.white)
                                }
                                if d.levels.count > 1 {
                                    Text(d.name).font(.system(size: 13)).lineLimit(1)
                                    Spacer(minLength: 6)
                                    HStack(spacing: 10) {
                                            ForEach(d.levels, id: \.self) { lv in levelView(lv, device: d.name) }
                                    }
                                } else {
                                    Text(d.name).font(.system(size: 13)).lineLimit(1)
                                    Spacer(minLength: 8)
                                    if let lv = d.levels.first { levelView(lv, device: d.name) }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
                }
            }
    }

    @ViewBuilder var batterySection: some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal").font(.system(size: 12)).foregroundColor(.secondary)
            if s.hasBattery {
                BatteryGlyph(pct: s.batPct, fill: batFill, charging: s.batCharging)
                    .frame(width: 30, height: 14)
                Text("\(s.batPct)%")
                    .font(.system(size: 14, weight: .medium).monospacedDigit())
                    .foregroundColor(s.batPct <= 20 && !s.batOnAC ? .red : .primary)
                Text("· \(batShortState)").font(.system(size: 12)).foregroundColor(.secondary)
                if let h = s.batHealth, h < 80 {
                    Text("· 최대 \(h)%").font(.system(size: 12, weight: .semibold)).foregroundColor(.orange)
                }
                Spacer()
            } else {
                Image(systemName: "powerplug.fill").font(.system(size: 14)).foregroundColor(.secondary)
                Text("내장 배터리 없음").font(.system(size: 12)).foregroundColor(.secondary)
                Spacer()
            }
        }
        .lineLimit(1)
        .help(batTooltip)
    }

    var batFill: Color {
        if s.batCharging { return Color(red: 0.20, green: 0.78, blue: 0.35) }
        if s.batPct <= 20 && !s.batOnAC { return .red }
        return .primary
    }

    var batColor: Color {
        if s.batCharging { return Color(red: 0.20, green: 0.78, blue: 0.35) }
        if s.batPct <= 20 && !s.batOnAC { return .red }
        return Color(red: 0.0, green: 0.48, blue: 1.0)
    }

    var batShortState: String {
        if s.batCharging { return "충전 중" }
        if s.batOnAC { return "전원 연결" }
        return "배터리 사용"
    }

    var batTooltip: String {
        var parts: [String] = []
        if !s.batTime.isEmpty { parts.append(s.batTime) }
        if let h = s.batHealth { parts.append("최대 용량 \(h)%") }
        if let c = s.batCycles { parts.append("충전 횟수 \(c)회") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 제목줄
            HStack(alignment: .firstTextBaseline) {
                Text("통합제어앱").font(.system(size: 17, weight: .bold))
                Spacer()
                Text("메뉴바").font(.system(size: 13)).foregroundColor(.secondary)
                Picker("", selection: $s.barMode) {
                    Text("네트워크").tag("network")
                    Text("저장 공간").tag("storage")
                    Text("배터리").tag("battery")
                    Text("메모리").tag("memory")
                    Text("블루투스").tag("bluetooth")
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .frame(width: 100)
                Text("v\(s.version)").font(.system(size: 14)).foregroundColor(.secondary)
            }

            // 칸들 (끌어서 순서 바꾸기) — 화면보다 길면 스크롤
            ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 9) {
            ForEach(s.order, id: \.self) { id in
                section(id)
                    .contentShape(Rectangle())
                    .opacity(dragging == id ? 0.4 : 1)
                    .onDrag {
                        dragging = id
                        return NSItemProvider(object: id as NSString)
                    }
                    .onDrop(of: [UTType.text], delegate: SectionDrop(target: id, s: s, dragging: $dragging))
                    .contextMenu {
                        Button("위로 이동") { withAnimation { s.move(id, by: -1) } }
                            .disabled(s.order.first == id)
                        Button("아래로 이동") { withAnimation { s.move(id, by: 1) } }
                            .disabled(s.order.last == id)
                    }
                Divider()
            }
            }
            .padding(.trailing, 2)
            .frame(width: 392, alignment: .leading)
            .background(GeometryReader { g in
                Color.clear.preference(key: ContentHeightKey.self, value: g.size.height)
            })
            }
            .frame(height: min(contentHeight, maxScrollHeight))
            .onPreferenceChange(ContentHeightKey.self) { contentHeight = $0 }

            // 상태줄
            HStack(spacing: 8) {
                Button(action: actions.openActivityMonitor) {
                    HStack(spacing: 0) {
                        Text(String(format: "메모리 %.1f / %.0f GB", s.memUsed, s.memTotal))
                            .foregroundColor(.secondary)
                        if let p = s.memFreePct {
                            Text("  ·  ").foregroundColor(.secondary)
                            Text("여유 \(p)%").foregroundColor(memColor)
                        }
                    }
                    .font(.system(size: 13))
                }
                .buttonStyle(.plain)
                Spacer()
                Button("업데이트 확인") { actions.checkUpdate() }
                Button("종료") { actions.quit() }
            }
        }
        .padding(14)
        .frame(width: 420)
        .background(
            ZStack {
                PanelBackground()
                Color.white.opacity(scheme == .dark ? 0.05 : 0.45)
            }
            .ignoresSafeArea()
        )
    }
}

// 맥 메뉴바 모양 배터리 그림: 테두리 + 잔량만큼 채움 (+ 충전 중 번개)
struct BatteryGlyph: View {
    let pct: Int
    let fill: Color
    let charging: Bool
    var body: some View {
        GeometryReader { g in
            let nub: CGFloat = 2.5
            let w = g.size.width - nub - 1
            let h = g.size.height
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: h * 0.28)
                    .stroke(Color.primary.opacity(0.45), lineWidth: 1)
                    .frame(width: w, height: h)
                RoundedRectangle(cornerRadius: h * 0.18)
                    .fill(fill)
                    .frame(width: max(2, (w - 4) * CGFloat(min(100, max(0, pct))) / 100), height: h - 4)
                    .padding(.leading, 2)
                RoundedRectangle(cornerRadius: 1)
                    .fill(Color.primary.opacity(0.45))
                    .frame(width: nub, height: h * 0.38)
                    .offset(x: w + 1)
                if charging {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: h * 0.7, weight: .bold))
                        .foregroundColor(.white)
                        .shadow(color: .black.opacity(0.4), radius: 0.5)
                        .frame(width: w, height: h)
                }
            }
        }
    }
}

struct ContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

struct SectionDrop: DropDelegate {
    let target: String
    let s: Stats
    @Binding var dragging: String?

    func dropEntered(info: DropInfo) {
        guard let d = dragging, d != target,
              let from = s.order.firstIndex(of: d),
              let to = s.order.firstIndex(of: target) else { return }
        withAnimation {
            s.order.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        dragging = nil
        return true
    }
}

// MARK: - 앱

@main
final class AppDelegate: NSObject, NSApplicationDelegate {
    var netItem: NSStatusItem!
    var netTimer: Timer?
    var updateTimer: Timer?
    var updating = false
    let releaseAPI = URL(string: "https://api.github.com/repos/ksm3228/MyMacApp/releases/latest")!
    let assetName = "MyApp-macOS-arm64.zip"

    let stats = Stats()
    let popover = NSPopover()
    var rightMenu: NSMenu!
    var btLoading = false
    var outsideMonitor: Any?
    var keyMonitor: Any?
    var autoItem: NSMenuItem?
    var rankWindow: NSWindow?
    var btTick = 0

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
        if renameIfNeeded() {
            NSApp.terminate(nil)
            return
        }
        stats.version = currentVersion

        netItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        netItem.button?.target = self
        netItem.button?.action = #selector(statusClicked(_:))
        netItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])

        // 패널
        let actions = PanelActions(
            setWifi: { [weak self] on in self?.setWifi(on) },
            openNetwork: { [weak self] in self?.closePanel(); self?.openNetwork() },
            openStorage: { [weak self] in self?.closePanel(); self?.openStorage() },
            openActivityMonitor: { [weak self] in self?.closePanel(); self?.openActivityMonitor() },
            openBluetooth: { [weak self] in self?.closePanel(); self?.openPane("com.apple.BluetoothSettings") },
            openBattery: { [weak self] in self?.closePanel(); self?.openPane("com.apple.Battery-Settings.extension") },
            openRanking: { [weak self] in self?.closePanel(); self?.openRanking() },
            openURL: { [weak self] url in self?.closePanel(); NSWorkspace.shared.open(url) },
            openClaude: { [weak self] in
                self?.closePanel()
                // 크롬에서 claude.ai 열기 (크롬이 없으면 기본 브라우저)
                let ws = NSWorkspace.shared
                guard let u = URL(string: "https://claude.ai") else { return }
                if let chrome = ws.urlForApplication(withBundleIdentifier: "com.google.Chrome") {
                    ws.open([u], withApplicationAt: chrome, configuration: NSWorkspace.OpenConfiguration())
                } else {
                    ws.open(u)
                }
            },
            checkUpdate: { [weak self] in self?.closePanel(); self?.checkUpdate(manual: true) },
            quit: { NSApp.terminate(nil) }
        )
        let host = NSHostingController(rootView: PanelView(s: stats, actions: actions))
        popover.contentViewController = host
        popover.behavior = .transient
        // 팝오버 자체(화살표 포함)도 메뉴 재질·활성 상태로
        DispatchQueue.main.async { [weak self] in self?.fixPopoverBackground() }
        popover.animates = true
        popover.contentSize = host.view.fittingSize
        if #available(macOS 13.0, *) { host.sizingOptions = [.preferredContentSize] }

        // 오른쪽 클릭 메뉴
        rightMenu = NSMenu()
        let upd = NSMenuItem(title: "업데이트 확인", action: #selector(checkUpdateManual), keyEquivalent: "")
        upd.target = self
        rightMenu.addItem(upd)
        let auto = NSMenuItem(title: "로그인 시 자동 실행", action: #selector(toggleAutoLaunch(_:)), keyEquivalent: "")
        auto.target = self
        rightMenu.addItem(auto)
        autoItem = auto
        let syncItem = NSMenuItem(title: "웹앱(내 앱)으로 상태 보내기", action: #selector(toggleStatusSync(_:)), keyEquivalent: "")
        syncItem.target = self
        syncItem.state = StatusSync.shared.enabled ? .on : .off
        rightMenu.addItem(syncItem)
        let syncInfo = NSMenuItem(title: "   마지막 전송: 없음", action: nil, keyEquivalent: "")
        rightMenu.addItem(syncInfo)
        StatusSync.shared.onResult = { line in syncInfo.title = "   마지막 전송: \(line)" }
        let titleItem = NSMenuItem(title: "메뉴바에 '통합제어앱' 표시", action: #selector(toggleBarTitle(_:)), keyEquivalent: "")
        titleItem.target = self
        titleItem.state = UserDefaults.standard.bool(forKey: "barShowTitle") ? .on : .off
        rightMenu.addItem(titleItem)
        rightMenu.addItem(.separator())
        rightMenu.addItem(NSMenuItem(title: "종료  v\(currentVersion)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        location.requestWhenInUseAuthorization()
        WifiKeeper.shared.start()
        installEditShortcuts()
        StatusSync.shared.start { [weak self] in self?.statusPayload() ?? [:] }
        _ = SleepGuard.shared

        // 로그인 시 자동 실행: 처음엔 켬, 이후 사용자가 고른 값 유지
        if UserDefaults.standard.object(forKey: "autoLaunch") == nil {
            UserDefaults.standard.set(true, forKey: "autoLaunch")
        }
        applyAutoLaunch(UserDefaults.standard.bool(forKey: "autoLaunch"))

        refreshStatus()
        tickNet()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tickNet() }
        t.tolerance = 0.2
        RunLoop.main.add(t, forMode: .common)
        netTimer = t

        // 자동 업데이트: 실행 10초 뒤 한 번, 이후 10분마다
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.checkUpdate(manual: false) }
        updateTimer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in
            self?.checkUpdate(manual: false)
        }
    }

    // MARK: - 앱 이름 바꾸기 (MyApp.app → 통합제어앱.app)

    func renameIfNeeded() -> Bool {
        let path = Bundle.main.bundlePath
        guard (path as NSString).lastPathComponent == "MyApp.app",
              !path.contains("/AppTranslocation/") else { return false }
        let target = ((path as NSString).deletingLastPathComponent as NSString)
            .appendingPathComponent("통합제어앱.app")
        let fm = FileManager.default
        if fm.fileExists(atPath: target) { try? fm.removeItem(atPath: target) }
        do { try fm.moveItem(atPath: path, toPath: target) } catch { return false }
        let pid = ProcessInfo.processInfo.processIdentifier
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done; open \"\(target)\""]
        do { try p.run() } catch { return false }
        return true
    }

    // MARK: - 편집 단축키 (메뉴바 앱엔 '편집' 메뉴가 없어서 직접 처리)
    //  ⌘ 또는 Control + V/C/X/A/Z (Shift+Z = 다시 실행)
    func installEditShortcuts() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            let mods = e.modifierFlags.intersection([.command, .control, .option, .shift])
            let base = mods.subtracting(.shift)
            guard base == .command || base == .control,
                  let key = e.charactersIgnoringModifiers?.lowercased() else { return e }
            let shift = mods.contains(.shift)
            let action: Selector?
            switch key {
            case "v": action = #selector(NSText.paste(_:))
            case "c": action = #selector(NSText.copy(_:))
            case "x": action = #selector(NSText.cut(_:))
            case "a": action = #selector(NSText.selectAll(_:))
            case "z": action = shift ? Selector(("redo:")) : Selector(("undo:"))
            default: action = nil
            }
            guard let action, !shift || key == "z" else { return e }
            return NSApp.sendAction(action, to: nil, from: nil) ? nil : e
        }
    }

    // MARK: - 아이콘 클릭

    @objc func statusClicked(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            closePanel()
            netItem.menu = rightMenu
            netItem.button?.performClick(nil)
            netItem.menu = nil
            return
        }
        if popover.isShown {
            closePanel()
        } else {
            refreshStatus()
            loadBluetooth()
            WifiKeeper.shared.refreshSaved()
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
            startOutsideMonitor()
            fixPopoverBackground()
        }
    }

    // MARK: - 로그인 시 자동 실행

    var launchAgentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/io.github.ksm3228.myapp.plist")
    }

    func applyAutoLaunch(_ on: Bool) {
        var done = false
        if #available(macOS 13.0, *) {
            do {
                if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                done = true
            } catch {
                done = false
            }
        }
        // 예비 방법: LaunchAgent 파일
        let fm = FileManager.default
        if on && !done {
            let plist: [String: Any] = [
                "Label": "io.github.ksm3228.myapp",
                "ProgramArguments": ["/usr/bin/open", Bundle.main.bundlePath],
                "RunAtLoad": true
            ]
            try? fm.createDirectory(at: launchAgentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            (plist as NSDictionary).write(to: launchAgentURL, atomically: true)
        } else if !on || done {
            try? fm.removeItem(at: launchAgentURL)
        }
        autoItem?.state = on ? .on : .off
    }

    @objc func toggleStatusSync(_ sender: NSMenuItem) {
        let on = sender.state != .on
        StatusSync.shared.enabled = on
        sender.state = on ? .on : .off
    }

    // 웹앱으로 보낼 상태 (메인 스레드). 메모 내용은 넣지 않음.
    func statusPayload() -> [String: Any] {
        var net: [String: Any] = [:]
        switch stats.symbol {
        case "wifi": net = ["kind": "wifi", "name": stats.name, "detail": stats.kind]
        case "cable.connector": net = ["kind": "wired", "name": "유선", "detail": stats.kind]
        default: net = ["kind": "none"]
        }
        var bat: [String: Any] = ["has": stats.hasBattery]
        if stats.hasBattery {
            bat["pct"] = stats.batPct
            bat["charging"] = stats.batCharging
            bat["ac"] = stats.batOnAC
            if let h = stats.batHealth { bat["health"] = h }
            if let c = stats.batCycles { bat["cycles"] = c }
        }
        var mem: [String: Any] = ["total": stats.memTotal, "used": stats.memUsed]
        if let p = stats.memFreePct { mem["freePct"] = p }
        let bt: [[String: Any]] = stats.btDevices.map { d in
            var x: [String: Any] = ["name": d.name]
            if let p = d.levels.map(\.pct).min() { x["pct"] = p }
            return x
        }
        let sg = SleepGuard.shared
        var sleep = ""
        if sg.lidUntil != nil { sleep = "뚜껑 닫아도 켜 둠 (\(sg.remaining(sg.lidUntil)) 남음)" }
        else if sg.openUntil != nil { sleep = "열린 동안 켜 둠 (\(sg.remaining(sg.openUntil)))" }
        return [
            "name": Host.current().localizedName ?? "Mac",
            "version": currentVersion,
            "network": net,
            "battery": bat,
            "disk": ["total": stats.diskTotal, "used": stats.diskUsed],
            "memory": mem,
            "bluetooth": bt,
            "sleep": sleep
        ]
    }

    @objc func toggleBarTitle(_ sender: NSMenuItem) {
        let on = sender.state != .on
        UserDefaults.standard.set(on, forKey: "barShowTitle")
        sender.state = on ? .on : .off
        tickNet()
    }

    @objc func toggleAutoLaunch(_ sender: NSMenuItem) {
        let on = sender.state != .on
        UserDefaults.standard.set(on, forKey: "autoLaunch")
        applyAutoLaunch(on)
    }

    func openRanking() {
        if rankWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 480),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
            w.title = "와이파이 우선순위"
            w.isReleasedWhenClosed = false
            rankWindow = w
        }
        rankWindow?.contentViewController = NSHostingController(rootView:
            RankingView(keeper: WifiKeeper.shared, close: { [weak self] in self?.rankWindow?.close() }))
        rankWindow?.center()
        NSApp.activate(ignoringOtherApps: true)
        rankWindow?.makeKeyAndOrderFront(nil)
    }

    func fixPopoverBackground() {
        guard let frame = popover.contentViewController?.view.superview else { return }
        func walk(_ v: NSView) {
            if let fx = v as? NSVisualEffectView {
                fx.material = .menu
                fx.state = .active
            }
            v.subviews.forEach(walk)
        }
        walk(frame)
    }

    // 다른 앱·다른 메뉴바 아이콘을 누르면 패널 닫기
    func startOutsideMonitor() {
        if outsideMonitor != nil { return }
        outsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.closePanel()
        }
    }

    func closePanel() {
        if popover.isShown { popover.performClose(nil) }
        if let m = outsideMonitor {
            NSEvent.removeMonitor(m)
            outsideMonitor = nil
        }
    }

    func setWifi(_ on: Bool) {
        stats.wifiOn = on
        sampleQueue.async {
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
    }

    // MARK: - 디스크·메모리

    func refreshStatus() {
        sampleQueue.async { [weak self] in
            guard let self else { return }
            let st = self.collectStatus()
            DispatchQueue.main.async { self.apply(st) }
        }
    }

    func apply(_ st: StatusSample) {
        if let t = st.diskTotal { set(\.diskTotal, t) }
        if let u = st.diskUsed { set(\.diskUsed, (u * 100).rounded() / 100) }
        set(\.memTotal, st.memTotal)
        if let m = st.memUsed { set(\.memUsed, (m * 10).rounded() / 10) }
        set(\.memFreePct, st.memFreePct)
        set(\.hasBattery, st.hasBattery)
        set(\.batPct, st.batPct)
        set(\.batOnAC, st.batOnAC)
        set(\.batCharging, st.batCharging)
        set(\.batTime, st.batTime)
        set(\.batCycles, st.batCycles)
        set(\.batHealth, st.batHealth)
    }

    // 백그라운드에서 호출
    func collectStatus() -> StatusSample {
        var r = StatusSample()
        let root = URL(fileURLWithPath: "/")
        if let v = try? root.resourceValues(forKeys: [
                .volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]),
           let free = v.volumeAvailableCapacityForImportantUsage,
           let total = v.volumeTotalCapacity {
            r.diskTotal = Double(total) / 1_000_000_000
            r.diskUsed = Double(total) / 1_000_000_000 - Double(free) / 1_000_000_000
        }
        var vm = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        let gib = 1_073_741_824.0
        r.memTotal = Double(ProcessInfo.processInfo.physicalMemory) / gib
        if kr == KERN_SUCCESS {
            let pages = Double(vm.internal_page_count) - Double(vm.purgeable_count)
                      + Double(vm.wire_count) + Double(vm.compressor_page_count)
            r.memUsed = pages * Double(vm_kernel_page_size) / gib
        }
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        r.memFreePct = sysctlbyname("kern.memorystatus_level", &level, &size, nil, 0) == 0 ? Int(level) : nil
        collectBattery(&r)
        return r
    }

    func openPane(_ id: String) {
        if let url = URL(string: "x-apple.systempreferences:\(id)") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - 배터리

    func hm(_ minutes: Int) -> String {
        minutes >= 60 ? "\(minutes / 60)시간 \(minutes % 60)분" : "\(minutes)분"
    }

    func collectBattery(_ r: inout StatusSample) {
        if let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] {
            for ps in list {
                guard let d = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue() as? [String: Any],
                      (d[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType else { continue }
                r.hasBattery = true
                let cur = d[kIOPSCurrentCapacityKey] as? Int ?? 0
                let mx = d[kIOPSMaxCapacityKey] as? Int ?? 100
                r.batPct = mx > 0 ? min(100, cur * 100 / mx) : cur
                r.batOnAC = (d[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
                r.batCharging = d[kIOPSIsChargingKey] as? Bool ?? false
                let tte = d[kIOPSTimeToEmptyKey] as? Int ?? -1
                let ttf = d[kIOPSTimeToFullChargeKey] as? Int ?? -1
                if r.batCharging && ttf > 0 {
                    r.batTime = "완충까지 약 \(hm(ttf))"
                } else if !r.batOnAC && tte > 0 {
                    r.batTime = "약 \(hm(tte)) 남음"
                }
            }
        }
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        if svc != 0 {
            defer { IOObjectRelease(svc) }
            func prop(_ key: String) -> Int? {
                (IORegistryEntryCreateCFProperty(svc, key as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? NSNumber)?.intValue
            }
            r.batCycles = prop("CycleCount")
            if let raw = prop("AppleRawMaxCapacity"), let design = prop("DesignCapacity"), design > 0 {
                r.batHealth = min(100, raw * 100 / design)
            }
        }
    }

    // MARK: - 블루투스

    func loadBluetooth() {
        guard !btLoading else { return }
        btLoading = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var list: [BTDevice] = []
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
            p.arguments = ["SPBluetoothDataType", "-json"]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            if (try? p.run()) != nil {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                list = AppDelegate.parseBluetooth(data)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.stats.btDevices = list
                self.stats.btLoaded = true
                self.btLoading = false
            }
        }
    }

    // 전원 공급원 목록의 액세서리 배터리 (이름 → [왼쪽/오른쪽/케이스/본체])
    static func accessoryBatteryLevels() -> [String: [BTLevel]] {
        var result: [String: [BTLevel]] = [:]
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else { return result }
        for ps in list {
            guard let d = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue() as? [String: Any],
                  (d[kIOPSTypeKey] as? String) != kIOPSInternalBatteryType,
                  let name = d[kIOPSNameKey] as? String,
                  let cur = d[kIOPSCurrentCapacityKey] as? Int else { continue }
            let mx = d[kIOPSMaxCapacityKey] as? Int ?? 100
            let pct = mx > 0 ? min(100, cur * 100 / mx) : cur
            let part = (d["Part Identifier"] as? String ?? "").lowercased()
            let label = part.contains("left") ? "왼쪽" : part.contains("right") ? "오른쪽" : part.contains("case") ? "케이스" : ""
            result[name, default: []].append(BTLevel(label: label, pct: pct))
        }
        return result
    }

    // `pmset -g accps` 결과에서 이름이 있는 액세서리 배터리 읽기 (예: "-Flip Folio (id=…)  30%;")
    static func pmsetAccessoryLevels() -> [String: Int] {
        var result: [String: Int] = [:]
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        p.arguments = ["-g", "accps"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return result }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8),
              let re = try? NSRegularExpression(pattern: #"^\s*-(.+?)\s*\(id=-?\d+\)\s+(\d+)%"#,
                                                options: [.anchorsMatchLines]) else { return result }
        for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let nr = Range(m.range(at: 1), in: text), let pr = Range(m.range(at: 2), in: text),
                  let pct = Int(text[pr]) else { continue }
            let name = text[nr].trimmingCharacters(in: .whitespaces)
            if name.isEmpty || name.hasPrefix("InternalBattery") { continue }
            result[name] = pct
        }
        return result
    }

    // 입력 장치(키보드·마우스 등)가 IORegistry에 알려 주는 배터리 % (이름 → %)
    static func hidBatteryLevels() -> [String: Int] {
        var result: [String: Int] = [:]
        for cls in ["AppleDeviceManagementHIDEventService", "IOHIDDevice", "IOHIDEventService"] {
            var iter: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(cls), &iter) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(iter) }
            var svc = IOIteratorNext(iter)
            while svc != 0 {
                defer { IOObjectRelease(svc); svc = IOIteratorNext(iter) }
                guard let pctObj = IORegistryEntryCreateCFProperty(svc, "BatteryPercent" as CFString, kCFAllocatorDefault, 0)?
                        .takeRetainedValue() as? NSNumber,
                      let name = IORegistryEntryCreateCFProperty(svc, "Product" as CFString, kCFAllocatorDefault, 0)?
                        .takeRetainedValue() as? String else { continue }
                if result[name] == nil { result[name] = pctObj.intValue }
            }
        }
        return result
    }

    static func parseBluetooth(_ data: Data) -> [BTDevice] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let arr = root["SPBluetoothDataType"] as? [[String: Any]],
              let first = arr.first,
              let connected = first["device_connected"] as? [[String: Any]] else { return [] }
        let hidBattery = hidBatteryLevels()
        var accessories = accessoryBatteryLevels()
        for (k, v) in pmsetAccessoryLevels() where accessories[k] == nil { accessories[k] = [BTLevel(label: "", pct: v)] }
        func fuzzy<T>(_ dict: [String: T], _ name: String) -> T? {
            let n = name.lowercased()
            return dict.first(where: { $0.key.lowercased().contains(n) || n.contains($0.key.lowercased()) })?.value
        }
        var out: [BTDevice] = []
        for entry in connected {
            for (name, value) in entry {
                guard let info = value as? [String: Any] else { continue }
                let minor = (info["device_minorType"] as? String ?? "").lowercased()
                let symbol: String
                if minor.contains("head") { symbol = "headphones" }
                else if minor.contains("keyboard") { symbol = "keyboard" }
                else if minor.contains("mouse") { symbol = "magicmouse" }
                else if minor.contains("trackpad") { symbol = "hand.point.up.left" }
                else if minor.contains("speaker") { symbol = "hifispeaker" }
                else if minor.contains("game") { symbol = "gamecontroller" }
                else { symbol = "dot.radiowaves.left.and.right" }
                // 1) 기기 정보: 'battery'가 들어간 모든 항목에서 % 찾기
                var levels: [BTLevel] = []
                for (key, raw) in info {
                    let k = key.lowercased()
                    guard k.contains("battery"), let v = raw as? String, v.contains("%"),
                          let n = Int(v.filter { $0.isNumber }) else { continue }
                    let label = k.contains("left") ? "왼쪽" : k.contains("right") ? "오른쪽" : k.contains("case") ? "케이스" : ""
                    levels.append(BTLevel(label: label, pct: n))
                }
                // 2) 전원 공급원 목록(AirPods, BLE 키보드 등)
                if levels.isEmpty, let v = accessories[name] ?? fuzzy(accessories, name) { levels = v }
                // 3) 입력 장치 정보
                if levels.isEmpty, let v = hidBattery[name] ?? fuzzy(hidBattery, name) { levels = [BTLevel(label: "", pct: v)] }
                let order = ["": 0, "왼쪽": 1, "오른쪽": 2, "케이스": 3]
                levels.sort { (order[$0.label] ?? 9) < (order[$1.label] ?? 9) }
                let id = info["device_address"] as? String ?? name
                out.append(BTDevice(id: id, name: name, symbol: symbol, levels: levels))
            }
        }
        return out.sorted { $0.name < $1.name }
    }

    @objc func openStorage() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.settings.Storage") {
            NSWorkspace.shared.open(url)
        }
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

    let sampleQueue = DispatchQueue(label: "panel.sample", qos: .utility)
    var sampling = false
    var wasWired = false   // sampleQueue 에서만 사용
    var blinkOn = true

    struct NetSample {
        var symbol = "wifi.slash", name: String? = nil
        var title = "연결 없음", kind = "인터넷에 연결되어 있지 않습니다"
        var down = 0.0, up = 0.0
        var wifiAvailable = false, wifiOn = false
    }

    struct StatusSample {
        var diskTotal: Double?, diskUsed: Double?
        var memTotal = 0.0, memUsed: Double?, memFreePct: Int?
        var hasBattery = false, batPct = 0, batOnAC = false, batCharging = false, batTime = ""
        var batCycles: Int?, batHealth: Int?
    }

    func set<T: Equatable>(_ kp: ReferenceWritableKeyPath<Stats, T>, _ v: T) {
        if stats[keyPath: kp] != v { stats[keyPath: kp] = v }
    }

    // 1초마다: 와이파이·네트워크 정보는 뒤에서 읽고, 화면에는 결과만 반영 (화면이 멈추지 않게)
    @objc func tickNet() {
        guard !sampling else { return }
        sampling = true
        let mode = stats.barMode
        let wantStatus = popover.isShown || mode != "network"
        sampleQueue.async { [weak self] in
            guard let self else { return }
            let net = self.sampleNet()
            let st = wantStatus ? self.collectStatus() : nil
            DispatchQueue.main.async {
                self.sampling = false
                self.set(\.symbol, net.symbol)
                self.set(\.name, net.title)
                self.set(\.kind, net.kind)
                self.set(\.down, self.fmt(net.down))
                self.set(\.up, self.fmt(net.up))
                self.set(\.wifiAvailable, net.wifiAvailable)
                self.set(\.wifiOn, net.wifiOn)
                if let st { self.apply(st) }
                self.btTick += 1
                if (self.popover.isShown && self.btTick % 30 == 0) || (mode == "bluetooth" && !self.popover.isShown && self.btTick % 60 == 1) {
                    self.loadBluetooth()
                }
                self.updateBarIcon(mode: mode, symbol: net.symbol, name: net.name, down: net.down, up: net.up)
            }
        }
    }

    // sampleQueue 에서만 호출
    func sampleNet() -> NetSample {
        var r = NetSample()
        let now = Date()
        let iface = primaryInterface()
        let wifi = CWWiFiClient.shared().interface()
        r.wifiAvailable = wifi != nil
        r.wifiOn = wifi?.powerOn() ?? false

        // 랜선이 빠지면 꺼져 있던 와이파이 켜기
        let wiredNow = iface != nil && iface != wifi?.interfaceName
        let wifiOnUnplug = UserDefaults.standard.object(forKey: "wifiOnUnplug") as? Bool ?? true
        if wasWired && !wiredNow && wifiOnUnplug, let wifi, !r.wifiOn {
            do { try wifi.setPower(true) } catch {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
                p.arguments = ["-setairportpower", wifi.interfaceName ?? "en0", "on"]
                try? p.run()
            }
            r.wifiOn = true
            let f = DateFormatter(); f.dateFormat = "HH:mm"
            let line = "\(f.string(from: Date()))  랜선 해제 → 와이파이 켬"
            DispatchQueue.main.async {
                WifiKeeper.shared.status = line
                WifiKeeper.shared.poke()
            }
        }
        wasWired = wiredNow
        if let iface {
            if iface == wifi?.interfaceName {
                r.symbol = "wifi"
                let ssid = wifi?.ssid() ?? "Wi-Fi"
                r.name = ssid.count > 16 ? String(ssid.prefix(15)) + "…" : ssid
                r.title = ssid
                r.kind = "Wi-Fi · \(iface)"
            } else {
                r.symbol = "cable.connector"
                r.title = "유선 네트워크"
                r.kind = "유선 · \(iface)"
            }
            if let b = readBytes(iface) {
                let dt = now.timeIntervalSince(lastTime)
                if iface == lastIface, dt > 0, b.0 >= lastIn, b.1 >= lastOut {
                    r.down = Double(b.0 - lastIn) / dt
                    r.up = Double(b.1 - lastOut) / dt
                }
                lastIn = b.0
                lastOut = b.1
            }
        }
        lastIface = iface ?? ""
        lastTime = now
        return r
    }

    // 메뉴바에 보여 줄 대표 항목
    func updateBarIcon(mode: String, symbol: String, name: String?, down: Double, up: Double) {
        // 대표 표시의 아이콘과 글자
        let pair: (String, String)
        switch mode {
        case "storage":
            pair = ("internaldrive", String(format: "%.0fGB 남음", stats.diskTotal - stats.diskUsed))
        case "battery":
            pair = stats.hasBattery
                ? (stats.batCharging ? "battery.100.bolt" : batteryGlyph(stats.batPct), "\(stats.batPct)%")
                : ("powerplug", "전원")
        case "memory":
            pair = ("memorychip", stats.memFreePct.map { "여유 \($0)%" } ?? String(format: "%.1fGB", stats.memUsed))
        case "bluetooth":
            if let d = stats.btDevices.first(where: { !$0.levels.isEmpty }) {
                pair = (d.symbol, "\(d.levels.map(\.pct).min() ?? 0)%")
            } else {
                pair = ("dot.radiowaves.left.and.right", stats.btDevices.isEmpty ? "없음" : "\(stats.btDevices.count)대")
            }
        default:
            pair = (symbol, "↓\(fmt(down)) ↑\(fmt(up))")
        }
        let img: NSImage
        if WifiKeeper.shared.printingNow {
            // 출력 중: 윗줄 "출력중" 깜빡임
            blinkOn.toggle()
            img = renderTwoLine(title: "출력중", symbol: pair.0, text: pair.1, titleAlpha: blinkOn ? 1 : 0.15)
        } else if let left = sleepRemainingTitle() {
            // 잠자기 방지 중: 윗줄에 남은 시간
            img = renderTwoLine(title: left, symbol: pair.0, text: pair.1)
        } else if UserDefaults.standard.bool(forKey: "barShowTitle") {
            img = renderTwoLine(title: "통합제어앱", symbol: pair.0, text: pair.1)
        } else if mode == "network" || !["storage", "battery", "memory", "bluetooth"].contains(mode) {
            img = render(symbol: symbol, name: name, down: down, up: up)
        } else {
            img = renderSimple(symbol: pair.0, text: pair.1)
        }
        netItem.button?.image = img
    }

    /// 잠자기 방지가 동작 중이면 남은 시간 (닫아도 > 열린 동안 순)
    func sleepRemainingTitle() -> String? {
        let sg = SleepGuard.shared
        if let u = sg.lidUntil, u > Date() { return sg.remainingNow(u) }
        if let u = sg.openUntil {
            if u == .distantFuture { return "∞ 깨어 있음" }
            if u > Date() { return sg.remainingNow(u) }
        }
        return nil
    }

    // 두 줄: 윗줄 앱 이름, 아랫줄 아이콘 + 글자
    func renderTwoLine(title: String, symbol: String, text: String, titleAlpha: CGFloat = 1) -> NSImage {
        let topAttr: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 9, weight: .semibold), .foregroundColor: NSColor.black.withAlphaComponent(titleAlpha)]
        let botAttr: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular), .foregroundColor: NSColor.black]
        let ts = (title as NSString).size(withAttributes: topAttr)
        let bs = (text as NSString).size(withAttributes: botAttr)
        let sym = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .regular))
        let iconW: CGFloat = sym == nil ? 0 : 12, gap: CGFloat = sym == nil ? 0 : 2, h: CGFloat = 22
        let bottomW = iconW + gap + bs.width
        let w = ceil(max(ts.width, bottomW)) + 2
        let img = NSImage(size: NSSize(width: w, height: h), flipped: false) { _ in
            (title as NSString).draw(at: NSPoint(x: (w - ts.width) / 2, y: 11), withAttributes: topAttr)
            var x = (w - bottomW) / 2
            if let sym {
                let sz = sym.size
                sym.draw(in: NSRect(x: x + (iconW - sz.width) / 2, y: (11 - sz.height) / 2, width: sz.width, height: sz.height))
                x += iconW + gap
            }
            (text as NSString).draw(at: NSPoint(x: x, y: 0), withAttributes: botAttr)
            return true
        }
        img.isTemplate = true
        return img
    }

    func renderSimple(symbol: String, text: String) -> NSImage {
        let attr: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular), .foregroundColor: NSColor.black]
        let size = (text as NSString).size(withAttributes: attr)
        let sym = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
        let iconW: CGFloat = 20, gap: CGFloat = 3, h: CGFloat = 22
        let img = NSImage(size: NSSize(width: ceil(iconW + gap + size.width), height: h), flipped: false) { _ in
            if let sym {
                let sz = sym.size
                sym.draw(in: NSRect(x: (iconW - sz.width) / 2, y: (h - sz.height) / 2, width: sz.width, height: sz.height))
            }
            (text as NSString).draw(at: NSPoint(x: iconW + gap, y: (h - size.height) / 2), withAttributes: attr)
            return true
        }
        img.isTemplate = true
        return img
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
