import Foundation
import AppKit
import SwiftUI
import CoreWLAN

// 와이파이 우선순위 자동 전환 (lidguard 방식을 단순화)
//  - 사용자가 저장된 네트워크에 순위를 매김 (위가 우선)
//  - 30초마다 인터넷 확인: 두 번 연속 끊기면 순위대로 연결 시도
//  - 온라인이지만 더 높은 순위가 강한 신호로 2회 연속 보이고 현재 망에 3분 이상 있었으면 이동,
//    옮긴 곳에 인터넷이 없으면 원래 망으로 복귀
//  - 직접 전환하면 30분간 자동 전환 멈춤
//  - 저장된 네트워크만 연결, macOS 설정은 바꾸지 않음
final class WifiKeeper: ObservableObject {
    static let shared = WifiKeeper()

    @Published var ranking: [String] = UserDefaults.standard.stringArray(forKey: "wifiRanking") ?? [] {
        didSet { UserDefaults.standard.set(ranking, forKey: "wifiRanking") }
    }
    @Published var autoSwitch: Bool = UserDefaults.standard.bool(forKey: "wifiAutoSwitch") {
        didSet {
            UserDefaults.standard.set(autoSwitch, forKey: "wifiAutoSwitch")
            if autoSwitch { poke() }
        }
    }
    @Published var status = ""
    @Published var busy = false
    @Published var saved: [String] = []

    private let queue = DispatchQueue(label: "wifi.keeper")
    private var timer: DispatchSourceTimer?
    private var offlineCount = 0
    private var seenHigher: [String: Int] = [:]
    private var currentSince = Date()
    private var lastSSID: String?
    private var failedAt: [String: Date] = [:]
    private var pinnedUntil: Date?

    func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 15, repeating: 30)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
        refreshSaved()
    }

    func poke() { queue.async { [weak self] in self?.tick() } }

    // MARK: - 도구

    var device: String? { CWWiFiClient.shared().interface()?.interfaceName }
    func currentSSID() -> String? { CWWiFiClient.shared().interface()?.ssid() }

    static func run(_ exe: String, _ args: [String]) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, "") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    func savedNetworks() -> [String] {
        guard let dev = device else { return [] }
        let (_, out) = Self.run("/usr/sbin/networksetup", ["-listpreferredwirelessnetworks", dev])
        let lines = out.split(separator: "\n").map { String($0) }
        guard let first = lines.first, first.lowercased().contains("preferred") else { return [] }
        return lines.dropFirst().map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    func refreshSaved() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let list = self.savedNetworks()
            DispatchQueue.main.async { self.saved = list }
        }
    }

    func visible() -> [String: Int] {
        guard let iface = CWWiFiClient.shared().interface(),
              let nets = try? iface.scanForNetworks(withSSID: nil) else { return [:] }
        var r: [String: Int] = [:]
        for n in nets {
            if let s = n.ssid { r[s] = max(r[s] ?? Int.min, n.rssiValue) }
        }
        return r
    }

    func internetOK() -> Bool {
        func probe(_ url: String, _ check: @escaping (Int, Data?) -> Bool) -> Bool {
            guard let u = URL(string: url) else { return false }
            var req = URLRequest(url: u)
            req.timeoutInterval = 5
            req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            let sem = DispatchSemaphore(value: 0)
            var ok = false
            URLSession.shared.dataTask(with: req) { data, resp, _ in
                if let h = resp as? HTTPURLResponse { ok = check(h.statusCode, data) }
                sem.signal()
            }.resume()
            _ = sem.wait(timeout: .now() + 7)
            return ok
        }
        if probe("https://captive.apple.com/hotspot-detect.html", { code, data in
            code == 200 && (data.flatMap { String(data: $0, encoding: .utf8) }?.contains("Success") ?? false)
        }) { return true }
        return probe("https://www.google.com/generate_204", { code, _ in code == 204 })
    }

    func join(_ ssid: String) -> Bool {
        guard let dev = device else { return false }
        let (rc, out) = Self.run("/usr/sbin/networksetup", ["-setairportnetwork", dev, ssid])
        let low = out.lowercased()
        if rc != 0 || low.contains("could not") || low.contains("error") || low.contains("failed") {
            failedAt[ssid] = Date()
            return false
        }
        for _ in 0..<15 {
            if currentSSID() == ssid { break }
            Thread.sleep(forTimeInterval: 1)
        }
        Thread.sleep(forTimeInterval: 3)
        return true
    }

    private func setStatus(_ s: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        let line = "\(f.string(from: Date()))  \(s)"
        DispatchQueue.main.async { self.status = line }
    }

    private func setBusy(_ b: Bool) { DispatchQueue.main.async { self.busy = b } }

    // MARK: - 직접 전환

    func manualSwitch(_ ssid: String) {
        queue.async {
            self.setBusy(true)
            self.setStatus("\(ssid) 연결 중…")
            let ok = self.join(ssid)
            self.pinnedUntil = Date().addingTimeInterval(1800)
            self.setStatus(ok ? "\(ssid) 연결됨 · 30분간 자동 전환 멈춤" : "\(ssid) 연결 실패")
            self.setBusy(false)
        }
    }

    // MARK: - 자동 전환

    private func tick() {
        guard UserDefaults.standard.bool(forKey: "wifiAutoSwitch") else { return }
        let rank = UserDefaults.standard.stringArray(forKey: "wifiRanking") ?? []
        guard !rank.isEmpty, let iface = CWWiFiClient.shared().interface(), iface.powerOn() else { return }
        if let pin = pinnedUntil, pin > Date() { return }

        let ssid = currentSSID()
        if ssid != lastSSID {
            lastSSID = ssid
            currentSince = Date()
            seenHigher = [:]
        }
        let online = internetOK()
        offlineCount = online ? 0 : offlineCount + 1

        func recentlyFailed(_ n: String) -> Bool {
            if let t = failedAt[n] { return Date().timeIntervalSince(t) < 600 }
            return false
        }
        let air = visible()
        let candidates = rank.filter { air[$0] != nil && !recentlyFailed($0) }

        if !online {
            guard offlineCount >= 2 else { return }
            setBusy(true)
            defer { setBusy(false) }
            for n in candidates where n != ssid {
                setStatus("인터넷 끊김 → \(n) 연결 시도")
                if join(n), internetOK() {
                    setStatus("인터넷 끊김 → \(n) 연결됨")
                    offlineCount = 0
                    return
                }
                failedAt[n] = Date()
            }
            setStatus("인터넷 끊김 · 연결할 수 있는 순위 네트워크 없음")
            return
        }

        // 온라인: 더 높은 순위로 이동할지
        guard let cur = ssid else { return }   // 유선이거나 이름을 모르면 건드리지 않음
        let curRank = rank.firstIndex(of: cur) ?? Int.max
        guard let best = candidates.first(where: {
            (rank.firstIndex(of: $0) ?? Int.max) < curRank && (air[$0] ?? -100) >= -70
        }) else {
            seenHigher = [:]
            return
        }
        seenHigher[best, default: 0] += 1
        guard (seenHigher[best] ?? 0) >= 2, Date().timeIntervalSince(currentSince) >= 180 else { return }

        setBusy(true)
        defer { setBusy(false) }
        setStatus("\(cur) → \(best) 전환 시도")
        if join(best), internetOK() {
            setStatus("\(cur) → \(best) 전환됨")
        } else {
            failedAt[best] = Date()
            _ = join(cur)
            setStatus("\(best) 인터넷 없음 → \(cur)로 복귀")
        }
        seenHigher = [:]
    }
}

// MARK: - 순위 창

struct RankingView: View {
    @ObservedObject var keeper: WifiKeeper
    var close: () -> Void
    @State private var list: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("와이파이 우선순위").font(.system(size: 17, weight: .bold))
            Text("위에 있을수록 먼저 연결합니다. 맥에 저장된 네트워크만 연결합니다.")
                .font(.system(size: 12)).foregroundColor(.secondary)

            Text("순위").font(.system(size: 14, weight: .semibold))
            if list.isEmpty {
                Text("아래 저장된 네트워크에서 + 를 눌러 추가하세요")
                    .font(.system(size: 13)).foregroundColor(.secondary)
            }
            ForEach(Array(list.enumerated()), id: \.element) { i, n in
                HStack(spacing: 8) {
                    Text("\(i + 1)").font(.system(size: 13).monospacedDigit())
                        .foregroundColor(.secondary).frame(width: 20)
                    Text(n).font(.system(size: 14)).lineLimit(1)
                    Spacer()
                    Button { move(i, -1) } label: { Image(systemName: "chevron.up") }.disabled(i == 0)
                    Button { move(i, 1) } label: { Image(systemName: "chevron.down") }.disabled(i == list.count - 1)
                    Button { list.remove(at: i) } label: {
                        Image(systemName: "minus.circle.fill").foregroundColor(.red)
                    }
                }
                .buttonStyle(.borderless)
            }

            Divider()

            Text("저장된 네트워크").font(.system(size: 14, weight: .semibold))
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(keeper.saved.filter { !list.contains($0) }, id: \.self) { n in
                        HStack {
                            Text(n).font(.system(size: 14)).lineLimit(1)
                            Spacer()
                            Button { list.append(n) } label: {
                                Image(systemName: "plus.circle.fill").foregroundColor(.green)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    if keeper.saved.isEmpty {
                        Text("불러오는 중…").font(.system(size: 13)).foregroundColor(.secondary)
                    }
                }
            }
            .frame(height: 180)

            HStack {
                Spacer()
                Button("취소") { close() }
                Button("저장") {
                    keeper.ranking = list
                    keeper.poke()
                    close()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 380)
        .onAppear {
            list = keeper.ranking
            keeper.refreshSaved()
        }
    }

    func move(_ i: Int, _ d: Int) {
        let j = i + d
        guard j >= 0, j < list.count else { return }
        list.swapAt(i, j)
    }
}
