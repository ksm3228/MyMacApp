import Foundation
import AppKit
import IOKit.pwr_mgt

// 잠자기 방지 (lidguard 방식)
//  - 뚜껑 닫아도: 관리자 권한으로 `pmset -a disablesleep 1`, 루트 백그라운드 작업이
//    정한 시간·배터리 5%·해제 요청 파일을 감시하다가 `disablesleep 0`으로 되돌림 (암호는 시작할 때 한 번)
//  - 뚜껑 열렸을 때만: 화면까지 켜 두는 전원 관리 assertion (화면 꺼짐·잠금 방지, 암호 필요 없음)
final class SleepGuard: ObservableObject {
    static let shared = SleepGuard()

    static let lidOptions: [(String, Int)] = [("끔", 0), ("15분", 900), ("30분", 1800), ("1시간", 3600),
                                               ("2시간", 7200), ("4시간", 14400), ("6시간", 21600)]
    static let openOptions: [(String, Int)] = [("끔", 0), ("30분", 1800), ("1시간", 3600),
                                                ("2시간", 7200), ("4시간", 14400), ("6시간", 21600), ("무한", -1)]

    let cancelPath = "/tmp/io.github.ksm3228.myapp.lidawake.cancel"

    @Published var lidChoice = 0
    @Published var lidUntil: Date?
    @Published var openChoice = 0
    @Published var openUntil: Date?      // distantFuture = 무한
    @Published var now = Date()
    @Published var message = ""

    private var assertion: IOPMAssertionID = 0
    private var timer: Timer?
    private var ticks = 0

    init() {
        if let d = UserDefaults.standard.object(forKey: "lidUntil") as? Date, d > Date() {
            lidUntil = d
            lidChoice = UserDefaults.standard.integer(forKey: "lidChoice")
        }
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    static func sleepDisabled() -> Bool {
        let (_, out) = WifiKeeper.run("/usr/bin/pmset", ["-g"])
        return out.range(of: #"SleepDisabled\s+1"#, options: .regularExpression) != nil
    }

    // MARK: - 뚜껑 닫아도 켜 두기

    func selectLid(_ i: Int) {
        guard i >= 0, i < Self.lidOptions.count else { return }
        let seconds = Self.lidOptions[i].1
        if seconds == 0 {
            cancelLid(reason: "해제됨")
            lidChoice = 0
            return
        }
        if startLid(seconds) {
            lidChoice = i
            UserDefaults.standard.set(i, forKey: "lidChoice")
        }
    }

    private func startLid(_ seconds: Int) -> Bool {
        try? FileManager.default.removeItem(atPath: cancelPath)
        let c = cancelPath
        let script = """
        /usr/bin/pmset -a disablesleep 1
        ( END=$(( $(/bin/date +%s) + \(seconds) ))
          while [ $(/bin/date +%s) -lt $END ]; do
            [ -e \(c) ] && break
            B=$(/usr/bin/pmset -g batt)
            if echo "$B" | /usr/bin/grep -q "Battery Power"; then
              P=$(echo "$B" | /usr/bin/grep -Eo '[0-9]+%' | /usr/bin/head -1 | /usr/bin/tr -d '%')
              [ -n "$P" ] && [ "$P" -le 5 ] && break
            fi
            /bin/sleep 10
          done
          /usr/bin/pmset -a disablesleep 0
          /bin/rm -f \(c) ) > /dev/null 2>&1 &
        """
        let escaped = script
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        let source = "do shell script \"\(escaped)\" with prompt \"뚜껑을 닫아도 맥이 잠들지 않게 하려면 관리자 암호가 필요합니다.\" with administrator privileges"
        var err: NSDictionary?
        NSApp.activate(ignoringOtherApps: true)
        _ = NSAppleScript(source: source)?.executeAndReturnError(&err)
        if err != nil {
            message = "암호 입력이 취소되어 시작하지 않았습니다"
            return false
        }
        let until = Date().addingTimeInterval(Double(seconds))
        lidUntil = until
        UserDefaults.standard.set(until, forKey: "lidUntil")
        message = ""
        return true
    }

    func cancelLid(reason: String) {
        guard lidUntil != nil else { return }
        FileManager.default.createFile(atPath: cancelPath, contents: Data())
        lidUntil = nil
        lidChoice = 0
        UserDefaults.standard.removeObject(forKey: "lidUntil")
        message = "뚜껑 닫아도 켜 두기 \(reason) · 10초 안에 원래대로 돌아갑니다"
    }

    // MARK: - 뚜껑 열렸을 때만 켜 두기

    func selectOpen(_ i: Int) {
        guard i >= 0, i < Self.openOptions.count else { return }
        let seconds = Self.openOptions[i].1
        stopOpen()
        openChoice = i
        guard seconds != 0 else { return }
        var id: IOPMAssertionID = 0
        let r = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                            IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                            "통합제어앱 잠자기 방지" as CFString, &id)
        if r == kIOReturnSuccess {
            assertion = id
            openUntil = seconds < 0 ? .distantFuture : Date().addingTimeInterval(Double(seconds))
        } else {
            openChoice = 0
            message = "잠자기 방지를 시작하지 못했습니다"
        }
    }

    func stopOpen() {
        if assertion != 0 {
            IOPMAssertionRelease(assertion)
            assertion = 0
        }
        openUntil = nil
        openChoice = 0
    }

    // MARK: - 1초마다

    private func tick() {
        if lidUntil != nil || openUntil != nil { now = Date() }
        ticks += 1
        if let u = openUntil, u != .distantFuture, u <= Date() { stopOpen() }
        if let u = lidUntil {
            if u <= Date() {
                lidUntil = nil
                lidChoice = 0
                UserDefaults.standard.removeObject(forKey: "lidUntil")
                message = "뚜껑 닫아도 켜 두기 시간이 끝났습니다"
            } else if ProcessInfo.processInfo.thermalState == .serious || ProcessInfo.processInfo.thermalState == .critical {
                cancelLid(reason: "과열로 해제")
            } else if ticks % 15 == 0 {
                // 실제로 해제되었는지 확인 (배터리 5% 등으로 루트 작업이 먼저 되돌린 경우)
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    let on = SleepGuard.sleepDisabled()
                    DispatchQueue.main.async {
                        guard let self, !on, self.lidUntil != nil else { return }
                        self.lidUntil = nil
                        self.lidChoice = 0
                        UserDefaults.standard.removeObject(forKey: "lidUntil")
                        self.message = "뚜껑 닫아도 켜 두기가 해제되었습니다 (배터리 부족 등)"
                    }
                }
            }
        }
    }

    /// 지금 시각 기준 남은 시간 (메뉴바용)
    func remainingNow(_ until: Date) -> String {
        let s = max(0, Int(until.timeIntervalSinceNow))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }

    func remaining(_ until: Date?) -> String {
        guard let until else { return "" }
        if until == .distantFuture { return "무한" }
        let s = max(0, Int(until.timeIntervalSince(now)))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }
}
