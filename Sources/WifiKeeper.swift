import Foundation
import AppKit
import SwiftUI
import CoreWLAN
import SystemConfiguration

// 와이파이 우선순위 자동 전환 — lidguard(MIT) NetGuard의 조건과 동일하게 맞춤
//  인터넷 확인: 온라인 60초마다, 실패 시 3초 뒤 재확인
//  끊김: 5초 간격 확인, 재시도 5→10→20→40초, 모두 실패 시 60초 쉬고 다시
//        인터넷이 끊긴 망은 10분간 뒤로, 순위 망이 없으면 강한(-65dBm↑) 저장 망 1개를 예비로
//  상향 이동: 현재 망 90초 이상, 높은 순위 망 -72dBm↑(강함 -65dBm↑이면 1회, 보통 2회) 포착,
//        스캔 30초(후보 있으면 15초, 순위 밖 망이면 10초), 2회까지 놓쳐도 유지,
//        실패 시 그 망 2→4→6분 쉼
//  불안정: 5분 안에 잠깐 끊김 2회 → 쓸 만한(-75dBm↑) 다른 망으로
//  흔들림 방지: 10분 안에 4번 바뀌면 3분간 이동 멈춤
//  직접 전환: 30분 유지
//  저장된 네트워크만 연결, macOS 설정은 바꾸지 않음
final class WifiKeeper: ObservableObject {
    static let shared = WifiKeeper()

    // lidguard 기본값
    let poll = 60.0, offlinePoll = 5.0, recheck = 3.0
    let backoff: [Double] = [5, 10, 20, 40], cooldown = 60.0
    let scanEvery = 30.0, minDwell = 90.0, upgradeHits = 3
    let upgradeBackoff: [Double] = [120, 240, 360]
    let upgradeMinRSSI = -72, upgradeStrongRSSI = -65, usableRSSI = -75
    let flapLimit = 4, flapWindow = 600.0, flapFreeze = 180.0
    let flakyLimit = 2, flakyWindow = 300.0
    let pinSeconds = 1800.0, joinWait = 20.0, lostPenalty = 600.0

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

    // 프린터(와이파이 다이렉트 등 인터넷 없는 망): 연결 중엔 자동 전환 멈춤, 자동 연결 후보에서 제외
    @Published var printersOn: [String] = UserDefaults.standard.stringArray(forKey: "wifiPrintersOn") ?? [] {
        didSet { UserDefaults.standard.set(printersOn, forKey: "wifiPrintersOn") }
    }
    @Published var printersOff: [String] = UserDefaults.standard.stringArray(forKey: "wifiPrintersOff") ?? [] {
        didSet { UserDefaults.standard.set(printersOff, forKey: "wifiPrintersOff") }
    }

    static func looksLikePrinter(_ n: String) -> Bool {
        let l = n.lowercased()
        return ["mg3000", "direct-", "printer", "canon", "epson", "brother", "hp-print",
                "officejet", "laserjet", "deskjet", "pixma", "samsung-m"].contains { l.contains($0) }
    }

    /// 어느 스레드에서나 호출 가능 (UserDefaults에서 직접 읽음)
    func isPrinter(_ n: String) -> Bool {
        let on = UserDefaults.standard.stringArray(forKey: "wifiPrintersOn") ?? []
        let off = UserDefaults.standard.stringArray(forKey: "wifiPrintersOff") ?? []
        return on.contains(n) || (!off.contains(n) && Self.looksLikePrinter(n))
    }

    func togglePrinter(_ n: String) {
        if isPrinter(n) {
            printersOn.removeAll { $0 == n }
            if Self.looksLikePrinter(n) && !printersOff.contains(n) { printersOff.append(n) }
        } else {
            printersOff.removeAll { $0 == n }
            if !printersOn.contains(n) { printersOn.append(n) }
        }
        poke()
    }

    private let wake = DispatchSemaphore(value: 0)
    private let opLock = NSLock()
    private let manualQueue = DispatchQueue(label: "wifi.manual")
    private var started = false
    // 공유 상태 (opLock 안에서 사용)
    private var failedUntil: [String: Date] = [:]
    private var pinnedUntil: Date?
    private var lastKeeperJoin: (ssid: String, at: Date)?
    private var nextSettingsAttempt = Date.distantPast
    // 인쇄 감지 → 프린터 망 자동 연결
    private var prePrinterSSID: String?
    private let printQueue = DispatchQueue(label: "wifi.print", qos: .utility)
    private var printTimer: DispatchSourceTimer?
    private var jobSeen: [String: Date] = [:]
    private var printTriedAt = Date.distantPast
    /// 프린터 망에 연결되어 있고 대기열에 문서가 있음 (메뉴바 "출력중" 깜빡임용)
    var printingNow = false
    var printOnDemand: Bool { UserDefaults.standard.object(forKey: "printOnDemand") as? Bool ?? true }
    private var discoveryMisses = 0
    private var phoneSettleUntil = Date.distantPast   // [연결]을 누른 뒤 시스템이 연결을 마칠 때까지 다른 명령 금지
    @Published var instantHotspot: Bool = UserDefaults.standard.bool(forKey: "instantHotspot") {
        didSet {
            UserDefaults.standard.set(instantHotspot, forKey: "instantHotspot")
            if instantHotspot { InstantHotspot.requestPermission() }
        }
    }
    var phoneSSID: String? { rankList.first(where: { looksLikePhone($0) }) }

    func start() {
        guard !started else { return }
        started = true
        Thread { [weak self] in self?.loop() }.start()
        let pt = DispatchSource.makeTimerSource(queue: printQueue)
        pt.schedule(deadline: .now() + 10, repeating: 5)
        pt.setEventHandler { [weak self] in self?.printTick() }
        pt.resume()
        printTimer = pt
        refreshSaved()
    }

    func poke() { wake.signal() }
    private func nap(_ seconds: Double) { _ = wake.wait(timeout: .now() + seconds) }

    // MARK: - 도구

    var device: String? { CWWiFiClient.shared().interface()?.interfaceName }
    func currentSSID() -> String? { CWWiFiClient.shared().interface()?.ssid() }
    private var enabled: Bool { UserDefaults.standard.bool(forKey: "wifiAutoSwitch") }
    private var rankList: [String] { UserDefaults.standard.stringArray(forKey: "wifiRanking") ?? [] }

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

    /// 기본 경로 인터페이스 (없으면 nil)
    func primaryInterface() -> String? {
        guard let store = SCDynamicStoreCreate(nil, "MyApp.keeper" as CFString, nil, nil),
              let dict = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
        else { return nil }
        return dict["PrimaryInterface"] as? String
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

    /// 저장된 망에 연결 명령만 보냄
    private func join(_ ssid: String) -> Bool {
        guard let dev = device else { return false }
        let (rc, out) = Self.run("/usr/sbin/networksetup", ["-setairportnetwork", dev, ssid])
        let low = out.lowercased()
        lastKeeperJoin = (ssid, Date())
        return !(rc != 0 || low.contains("could not") || low.contains("error") || low.contains("failed"))
    }

    /// 연결 후 최대 20초 동안 인터넷 확인
    private func joinChecked(_ ssid: String) -> Bool {
        guard join(ssid) else {
            failedUntil[ssid] = Date().addingTimeInterval(lostPenalty)
            return false
        }
        let end = Date().addingTimeInterval(joinWait)
        Thread.sleep(forTimeInterval: 3)
        while Date() < end {
            if (currentSSID() == nil || currentSSID() == ssid) && internetOK() { return true }
            Thread.sleep(forTimeInterval: 2)
        }
        failedUntil[ssid] = Date().addingTimeInterval(lostPenalty)
        return false
    }

    private func setStatus(_ s: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        let line = "\(f.string(from: Date()))  \(s)"
        DispatchQueue.main.async { self.status = line }
    }

    private func setBusy(_ b: Bool) { DispatchQueue.main.async { self.busy = b } }

    // MARK: - 직접 전환 (30분 유지)

    func manualSwitch(_ ssid: String) {
        manualQueue.async {
            self.opLock.lock()
            defer { self.opLock.unlock() }
            self.setBusy(true)
            self.setStatus("\(ssid) 연결 중…")
            let ok = self.joinChecked(ssid)
            self.pinnedUntil = Date().addingTimeInterval(self.pinSeconds)
            self.setStatus(ok ? "\(ssid) 연결됨 · 30분간 유지" : "\(ssid) 연결 실패")
            self.setBusy(false)
            self.poke()
        }
    }

    // MARK: - 인쇄 감지 → 프린터 망 자동 연결

    /// 대기열 이름(예: Canon_MG3000_series)과 이름이 겹치는 저장된 프린터 망 (하나뿐이면 그것)
    func printerSSID(forQueue q: String) -> String? {
        let printers = savedNetworks().filter { isPrinter($0) }
        let tokens = q.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
            .filter { $0.count >= 4 && $0.contains(where: { $0.isNumber }) }
        if let m = printers.first(where: { p in let pl = p.lowercased(); return tokens.contains { pl.contains($0) } }) {
            return m
        }
        return printers.count == 1 ? printers[0] : nil
    }

    private func printTick() {
        guard let iface = CWWiFiClient.shared().interface(), iface.powerOn() else {
            jobSeen = [:]
            printingNow = false
            return
        }
        let (_, out) = Self.run("/usr/bin/lpstat", ["-o"])
        let hasJobs = !out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        printingNow = hasJobs && (currentSSID().map { isPrinter($0) } ?? false)
        guard printOnDemand else { jobSeen = [:]; return }
        var jobs: [(id: String, queue: String)] = []
        for line in out.split(separator: "\n") {
            guard let first = line.split(separator: " ").first else { continue }
            let id = String(first)
            guard let dash = id.lastIndex(of: "-"), id[id.index(after: dash)...].allSatisfy({ $0.isNumber }) else { continue }
            jobs.append((id, String(id[..<dash])))
        }
        let now = Date()
        let ids = Set(jobs.map { $0.id })
        jobSeen = jobSeen.filter { ids.contains($0.key) }
        for j in jobs where jobSeen[j.id] == nil { jobSeen[j.id] = now }
        // 8초 넘게 대기 중인 문서가 있을 때만 (바로 출력되는 경우엔 그대로 둠)
        guard let job = jobs.first(where: { now.timeIntervalSince(jobSeen[$0.id] ?? now) >= 8 }) else { return }
        let cur = currentSSID()
        if let cur, isPrinter(cur) { return }
        guard now.timeIntervalSince(printTriedAt) >= 120 else { return }
        guard let target = printerSSID(forQueue: job.queue) else { return }
        guard opLock.try() else { return }
        printTriedAt = now
        if let cur, !isPrinter(cur) { prePrinterSSID = cur }
        setBusy(true)
        setStatus("인쇄 감지 → \(target) 연결 중…")
        var ok = join(target)
        if ok {
            ok = false
            for _ in 0..<20 {
                if currentSSID() == target { ok = true; break }
                Thread.sleep(forTimeInterval: 1)
            }
        }
        setBusy(false)
        opLock.unlock()
        setStatus(ok ? "인쇄 감지 → \(target) 연결됨 · 출력 중" : "인쇄 감지 · \(target) 연결 실패")
        poke()
    }

    // MARK: - 인스턴트 핫스팟 (시스템 설정에서 '연결' 대신 누르기)

    /// true: 핫스팟으로 인터넷 연결됨, false/nil: 실패 또는 시도 안 함
    private func activatePhone() -> Bool? {
        guard InstantHotspot.available, Date() >= nextSettingsAttempt, let phone = phoneSSID else { return nil }
        if currentSSID() == phone { return nil }
        if let cur = currentSSID(), isPrinter(cur) { return nil }   // 프린터 망에 있는 동안은 핫스팟 켜지 않음
        setStatus("아이폰 핫스팟 켜는 중 (시스템 설정)…")
        let result = InstantHotspot.select(phone: phone) { [weak self] in
            guard let self else { return false }
            return self.enabled && self.currentSSID() != phone
        }
        switch result {
        case .pressed, .uncertain, .alreadyOn:
            discoveryMisses = 0
            nextSettingsAttempt = Date().addingTimeInterval(90)
        case .cancelled:
            nextSettingsAttempt = Date().addingTimeInterval(15)
            return false
        default:
            discoveryMisses += 1
            let delay: Double = discoveryMisses <= 1 ? 15 : (discoveryMisses == 2 ? 30 : 90)
            nextSettingsAttempt = Date().addingTimeInterval(delay)
            setStatus("시스템 설정에서 아이폰 핫스팟을 찾지 못함 · \(Int(delay))초 뒤 다시")
            return nil
        }
        // 핫스팟이 켜지고 인터넷이 될 때까지 최대 60초 (이 동안 다른 연결 명령 없음)
        phoneSettleUntil = Date().addingTimeInterval(90)
        let until = Date().addingTimeInterval(60)
        repeat {
            if (currentSSID() == phone || currentSSID() == nil) && internetOK() {
                lastKeeperJoin = (phone, Date())
                failedUntil[phone] = nil
                return true
            }
            Thread.sleep(forTimeInterval: 1)
        } while Date() < until
        return false
    }

    // MARK: - 끊겼을 때 연결 순서 (lidguard candidates/order 와 같은 규칙)

    /// 이름으로 직접 불러 보는 스캔 (숨어 있는 아이폰 핫스팟을 깨움). 응답 없으면 nil
    func signalByName(_ ssid: String) -> Int? {
        guard let iface = CWWiFiClient.shared().interface(),
              let nets = try? iface.scanForNetworks(withName: ssid), !nets.isEmpty else { return nil }
        return nets.map { $0.rssiValue }.max()
    }

    func looksLikePhone(_ n: String) -> Bool {
        let l = n.lowercased()
        return l.contains("iphone") || l.contains("ipad") || l.contains("hotspot") || n.contains("핫스팟")
    }

    private func recoveryOrder(current: String?, blind: Bool = false) -> [String] {
        let saved = savedNetworks()
        let ranked = rankList.filter { (saved.contains($0) || looksLikePhone($0)) && !isPrinter($0) }
        var air = visible()
        // 일반 스캔에 안 보이는 순위 망은 이름으로 다시 찾기 (아이폰·핫스팟은 항상, 나머지는 최대 3개)
        var probes = 0
        for n in ranked where air[n] == nil {
            let phone = looksLikePhone(n)
            guard phone || probes < 3 else { continue }
            if !phone { probes += 1 }
            if let r = signalByName(n) { air[n] = r }
        }
        func rssi(_ n: String) -> Int { air[n] ?? Int.min }
        let now = Date()
        // 순위 망이 아닌 저장 망 중 가장 강한(-65dBm↑) 1개를 예비로
        let fallback = saved.filter {
            !ranked.contains($0) && !isPrinter($0) && rssi($0) >= upgradeStrongRSSI && rssi($0) < 0
                && (failedUntil[$0] ?? .distantPast) <= now
        }.max { rssi($0) < rssi($1) }
        var pool = ranked
        if let fallback { pool.append(fallback) }
        let first = ranked.filter { rssi($0) >= usableRSSI }
        let others = pool.filter { !ranked.contains($0) && rssi($0) >= usableRSSI }.sorted { rssi($0) > rssi($1) }
        let weak = pool.filter { !first.contains($0) && !others.contains($0) && rssi($0) > Int.min }
            .sorted { rssi($0) > rssi($1) }
        let list = first + others + weak
        let fresh = list.filter { (failedUntil[$0] ?? .distantPast) <= now }
        let stale = list.filter { (failedUntil[$0] ?? .distantPast) > now }
        // 첫 시도: 끝내 안 보인 순위 망도 이름만으로 연결해 봄 (아이폰 핫스팟 먼저)
        var blindList: [String] = []
        if blind {
            let unseen = ranked.filter { !list.contains($0) && $0 != current }
            blindList = unseen.filter { looksLikePhone($0) } + unseen.filter { !looksLikePhone($0) }.prefix(2)
        }
        return fresh + blindList + stale
    }

    // MARK: - 감시 루프

    private func loop() {
        var attempts = 0
        var nextAttempt = Date.distantPast
        var lastSwitch = Date.distantPast
        var lastScan = Date.distantPast
        var candidate: String?
        var candidateHits = 0
        var candidateMisses = 0
        var blockedUntil: [String: Date] = [:]
        var upgradeFails: [String: Int] = [:]
        var switches: [Date] = []
        var frozenUntil = Date.distantPast
        var flaky: [Date] = []
        var flakySSID: String?
        var lastSSID: String?
        var outageStarted = false
        var printerShown: String?
        var printerSince = Date()
        var printerIdleSince: Date?

        while true {
            let onPrinterNow = printOnDemand && (currentSSID().map { isPrinter($0) } ?? false)
            guard (enabled && !rankList.isEmpty) || onPrinterNow,
                  let iface = CWWiFiClient.shared().interface(), iface.powerOn() else {
                attempts = 0; candidate = nil; candidateHits = 0
                if let s = currentSSID(), !isPrinter(s) { lastSSID = s }
                nap(poll)
                continue
            }

            // 프린터 망: 출력 중엔 아무것도 하지 않고, 대기열이 비고 2분 지나면 원래 망으로 복귀
            if let cur = currentSSID(), isPrinter(cur) {
                let now = Date()
                if printerShown != cur {
                    printerShown = cur
                    printerSince = now
                    printerIdleSince = nil
                    if prePrinterSSID == nil, let prev = lastSSID, !isPrinter(prev) { prePrinterSSID = prev }
                    setStatus("프린터(\(cur)) 연결 중 · 자동 전환 멈춤")
                }
                attempts = 0; nextAttempt = .distantPast
                candidate = nil; candidateHits = 0
                outageStarted = false; flaky = []
                lastSSID = cur

                let (_, jobs) = Self.run("/usr/bin/lpstat", ["-o"])
                let printing = !jobs.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if printing {
                    if printerIdleSince != nil { setStatus("프린터(\(cur)) 출력 중 · 자동 전환 멈춤") }
                    printerIdleSince = nil
                } else if printerIdleSince == nil {
                    printerIdleSince = now
                }
                opLock.lock()
                let pinned = (pinnedUntil ?? .distantPast) > now
                opLock.unlock()
                if let idle = printerIdleSince, now.timeIntervalSince(idle) >= 180,
                   now.timeIntervalSince(printerSince) >= 60, !pinned, opLock.try() {
                    setBusy(true)
                    var targets: [String] = []
                    if let prev = prePrinterSSID { targets.append(prev) }
                    // 아이폰 핫스팟으로는 복귀하지 않음 (프린터가 아직 인쇄 중일 수 있음)
                    targets += recoveryOrder(current: cur).filter { !targets.contains($0) && !looksLikePhone($0) }
                    targets = targets.filter { !looksLikePhone($0) }
                    var back: String?
                    for t in targets.prefix(4) {
                        setStatus("프린터 출력 끝 → \(t)로 복귀 중…")
                        if joinChecked(t) { back = t; break }
                    }
                    setBusy(false)
                    opLock.unlock()
                    if let back {
                        setStatus("프린터 출력 끝 → \(back)로 복귀")
                        printerShown = nil
                        prePrinterSSID = nil
                        lastSSID = back
                        lastSwitch = Date()
                    } else {
                        setStatus("프린터 출력 끝 · 돌아갈 망을 찾지 못함 (1분 뒤 다시)")
                        printerIdleSince = Date().addingTimeInterval(-60)
                    }
                }
                nap(10)
                continue
            }
            if printerShown != nil {
                printerShown = nil
                prePrinterSSID = nil
                setStatus("프린터 망에서 나옴 · 자동 전환 다시 동작")
                lastSwitch = Date()
            }
            guard enabled, !rankList.isEmpty else { nap(poll); continue }

            // 인터넷 확인 (실패하면 3초 뒤 한 번 더)
            var online = internetOK()
            let firstFailed = !online
            if !online {
                nap(recheck)
                online = internetOK()
            }
            let ssid = currentSSID()
            let primary = primaryInterface()
            let onWifi = primary != nil && primary == iface.interfaceName
            let wired = primary != nil && !onWifi
            let now = Date()

            // 네트워크가 바뀌면 기록 (우리가 바꾼 것 포함)
            if let cur = ssid, cur != lastSSID {
                if lastSSID != nil {
                    switches.append(now)
                    lastSwitch = now
                }
                lastSSID = cur
            }
            switches = switches.filter { now.timeIntervalSince($0) < flapWindow }
            if switches.count >= flapLimit && frozenUntil < now {
                frozenUntil = now.addingTimeInterval(flapFreeze)
                switches.removeAll()
                setStatus("10분 안에 네트워크가 자주 바뀌어 3분간 자동 이동 멈춤")
            }

            var wait = poll

            if !online && !wired {
                // ── 인터넷 끊김 ──
                wait = offlinePoll
                candidate = nil; candidateHits = 0
                if !outageStarted {
                    outageStarted = true
                    if let cur = ssid {   // 끊긴 망은 10분간 뒤로
                        opLock.lock(); failedUntil[cur] = now.addingTimeInterval(lostPenalty); opLock.unlock()
                    }
                }
                if now < phoneSettleUntil {
                    setStatus("아이폰 핫스팟 연결 기다리는 중…")
                } else if now >= nextAttempt, opLock.try() {
                    attempts += 1
                    setBusy(true)
                    var joined: String?
                    // 1) 보이는 순위 망 → 2) 아이폰 핫스팟 켜기(시스템 설정) → 3) 첫 시도면 이름만으로 연결
                    //    '아이폰 핫스팟 자동 켜기'가 켜져 있으면 핫스팟에는 이름으로 연결하지 않음 (시스템과 경쟁 방지)
                    let phone = phoneSSID
                    let viaSettings = InstantHotspot.available && phone != nil
                    let seen = recoveryOrder(current: ssid).filter { !(viaSettings && $0 == phone) }
                    for n in seen {
                        setStatus("인터넷 끊김 → \(n) 연결 시도 (\(attempts)회차)")
                        if joinChecked(n) { joined = n; break }
                    }
                    if joined == nil, viaSettings, let phone, activatePhone() == true {
                        joined = phone
                    }
                    if joined == nil && attempts == 1 && Date() >= phoneSettleUntil {
                        let blind = recoveryOrder(current: ssid, blind: true)
                            .filter { !seen.contains($0) && !(viaSettings && $0 == phone) }
                        for n in blind {
                            setStatus("인터넷 끊김 → \(n) 이름으로 연결 시도")
                            if joinChecked(n) { joined = n; break }
                        }
                    }
                    if joined == nil && seen.isEmpty && attempts == 1 {
                        setStatus("인터넷 끊김 · 주변에서 순위 네트워크를 찾지 못함")
                    }
                    setBusy(false)
                    opLock.unlock()
                    if let n = joined {
                        setStatus("인터넷 끊김 → \(n) 연결됨")
                        attempts = 0; nextAttempt = .distantPast
                        lastSwitch = Date(); wait = 1
                    } else if attempts >= backoff.count {
                        setStatus("연결할 수 있는 네트워크 없음 · \(Int(cooldown))초 뒤 다시 시도")
                        nextAttempt = Date().addingTimeInterval(cooldown)
                        attempts = 0
                    } else {
                        let w = backoff[min(attempts - 1, backoff.count - 1)]
                        setStatus("연결 실패 · \(Int(w))초 뒤 다시 시도")
                        nextAttempt = Date().addingTimeInterval(w)
                    }
                }
            } else if online {
                outageStarted = false
                attempts = 0; nextAttempt = .distantPast

                // 잠깐 끊겼다 돌아온 횟수 (불안정 감지)
                if ssid != flakySSID { flaky = []; flakySSID = ssid }
                if firstFailed { flaky.append(now) }
                flaky = flaky.filter { now.timeIntervalSince($0) < flakyWindow }
                if !flaky.isEmpty { wait = min(wait, 20) }

                opLock.lock()
                let pinned = (pinnedUntil ?? .distantPast) > now
                opLock.unlock()
                let dwellOK = now.timeIntervalSince(lastSwitch) >= minDwell
                let rank = rankList

                if onWifi, let cur = ssid, flaky.count >= flakyLimit, !pinned, dwellOK, now >= frozenUntil,
                   opLock.try() {
                    // ── 불안정한 망: 쓸 만한 다른 망으로 ──
                    setBusy(true)
                    let air = visible()
                    let targets = recoveryOrder(current: cur).filter { $0 != cur && (air[$0] ?? Int.min) >= usableRSSI }
                    setStatus("\(cur) 연결 불안정 → 다른 네트워크 찾는 중")
                    var moved: String?
                    for t in targets where joinChecked(t) { moved = t; break }
                    if moved == nil && !targets.isEmpty && !internetOK() { _ = joinChecked(cur) }
                    setStatus(moved.map { "\(cur) 불안정 → \($0) 전환됨" } ?? "\(cur) 불안정 · 더 안정적인 네트워크 없음")
                    setBusy(false)
                    opLock.unlock()
                    flaky = []; lastSwitch = Date(); wait = 1
                } else if onWifi, let cur = ssid, rank.first != cur, !pinned, now >= frozenUntil {
                    // ── 더 높은 순위로 이동 ──
                    let curIdx = rank.firstIndex(of: cur)
                    let every = curIdx == nil ? min(10, scanEvery) : (candidate != nil ? max(1, scanEvery / 2) : scanEvery)
                    wait = min(wait, every)
                    if now.timeIntervalSince(lastScan) >= every - 0.5 {
                        lastScan = now
                        let air = visible()
                        let saved = savedNetworks()
                        let limit = curIdx ?? rank.count
                        let better = rank.prefix(limit).first {
                            !isPrinter($0) && (air[$0] ?? Int.min) >= upgradeMinRSSI && (air[$0] ?? 0) < 0
                                && saved.contains($0) && (blockedUntil[$0] ?? .distantPast) <= now
                        }
                        if let b = better, b != cur {
                            candidateHits = b == candidate ? candidateHits + 1 : 1
                            candidate = b
                            candidateMisses = 0
                        } else if candidate != nil && candidateMisses < 2 {
                            candidateMisses += 1     // 스캔이 가끔 놓치므로 2회까지 유지
                        } else {
                            candidate = nil; candidateHits = 0
                        }
                        // 강한 신호 1회, 보통 2회
                        let needed = candidate == nil ? upgradeHits
                            : (candidate.flatMap { air[$0] } ?? Int.min) >= upgradeStrongRSSI ? 1
                            : min(2, upgradeHits)
                        if let target = candidate, candidateMisses == 0, candidateHits >= needed, dwellOK,
                           opLock.try() {
                            setBusy(true)
                            setStatus("\(cur) → \(target) 전환 시도")
                            if joinChecked(target) {
                                upgradeFails[target] = nil
                                setStatus("\(cur) → \(target) 전환됨")
                            } else {
                                let n = (upgradeFails[target] ?? 0) + 1
                                upgradeFails[target] = n
                                let w = upgradeBackoff[min(n - 1, upgradeBackoff.count - 1)]
                                blockedUntil[target] = Date().addingTimeInterval(w)
                                if !internetOK() { _ = joinChecked(cur) }
                                setStatus("\(target) 인터넷 없음 → \(cur) 유지 · \(Int(w / 60))분 뒤 다시")
                            }
                            setBusy(false)
                            opLock.unlock()
                            candidate = nil; candidateHits = 0
                            lastSwitch = Date(); wait = 1
                        }
                    }
                } else {
                    candidate = nil; candidateHits = 0
                }
            }
            nap(wait)
        }
    }
}

// MARK: - 순위 창

struct RankingView: View {
    @ObservedObject var keeper: WifiKeeper
    var close: () -> Void
    @State private var list: [String] = []
    @State private var diagState = ""
    @AppStorage("printOnDemand") private var printOnDemand = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("와이파이 우선순위").font(.system(size: 17, weight: .bold))
            Text("위에 있을수록 먼저 연결합니다. 맥에 저장된 네트워크만 연결합니다. 🖨 표시(주황)된 프린터 망에 연결된 동안은 자동 전환을 멈춥니다.")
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
                    printerButton(n)
                    Button { move(i, -1) } label: { Image(systemName: "chevron.up") }.disabled(i == 0)
                    Button { move(i, 1) } label: { Image(systemName: "chevron.down") }.disabled(i == list.count - 1)
                    Button { list.remove(at: i) } label: {
                        Image(systemName: "minus.circle.fill").foregroundColor(.red)
                    }
                }
                .buttonStyle(.borderless)
            }

            Toggle("출력하면 프린터 망 자동 연결", isOn: $printOnDemand)
                .toggleStyle(.checkbox)
                .font(.system(size: 14))
                .help("인쇄 대기열에 문서가 8초 넘게 남아 있으면 🖨 프린터 망으로 옮겨 출력하고, 끝나면 원래 망으로 돌아옵니다")

            VStack(alignment: .leading, spacing: 4) {
                Toggle("아이폰 핫스팟 자동 켜기", isOn: $keeper.instantHotspot)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 14))
                Text("인터넷이 끊기고 핫스팟이 안 보일 때 시스템 설정 › Wi-Fi에서 아이폰 핫스팟 '연결'을 대신 누릅니다. 순위 목록의 iPhone 이름을 사용하며 '손쉬운 사용' 권한이 필요합니다.")
                    .font(.system(size: 11)).foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(diagState.isEmpty ? "핫스팟 진단 복사" : diagState) {
                    diagState = "진단 중…"
                    let phone = keeper.phoneSSID
                    DispatchQueue.global(qos: .userInitiated).async {
                        let text = InstantHotspot.diagnose(phone: phone)
                        DispatchQueue.main.async {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(text, forType: .string)
                            diagState = "복사됨 · 채팅에 붙여 넣어 주세요"
                        }
                    }
                }
                .font(.system(size: 12))
                if keeper.instantHotspot && !InstantHotspot.trusted {
                    Button("손쉬운 사용 권한 열기") {
                        InstantHotspot.requestPermission()
                        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                            NSWorkspace.shared.open(u)
                        }
                    }
                    .font(.system(size: 12))
                }
            }

            Divider()

            Text("저장된 네트워크").font(.system(size: 14, weight: .semibold))
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(keeper.saved.filter { !list.contains($0) }, id: \.self) { n in
                        HStack {
                            Text(n).font(.system(size: 14)).lineLimit(1)
                            Spacer()
                            printerButton(n)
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

    func printerButton(_ n: String) -> some View {
        let on = keeper.isPrinter(n)
        return Button { keeper.togglePrinter(n) } label: {
            Image(systemName: "printer.fill").foregroundColor(on ? .orange : Color.secondary.opacity(0.35))
        }
        .buttonStyle(.borderless)
        .help(on ? "프린터 망: 연결 중엔 자동 전환 멈춤, 자동 연결 안 함 (눌러서 해제)"
                 : "눌러서 프린터 망으로 지정")
    }

    func move(_ i: Int, _ d: Int) {
        let j = i + d
        guard j >= 0, j < list.count else { return }
        list.swapAt(i, j)
    }
}
