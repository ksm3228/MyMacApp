import Foundation
import AppKit

// 맥 상태를 Firebase(ward-app-257c4, 가계부와 같은 프로젝트)의 mac_status/<맥ID> 에 5분마다 올림
// 사용자가 오른쪽 클릭 메뉴에서 켰을 때만 동작 (기본 꺼짐). 인증: Firebase 익명 로그인(REST).
// 앱 허브(ksm3228/apps)의 "맥북 상태" 카드가 읽음. 메모 내용은 보내지 않음.
final class StatusSync {
    static let shared = StatusSync()

    private let apiKey = "AIzaSyC9k6iGUcNObjxQGtlVOuP5_YSpErT9DtA"
    private let dbURL = "https://ward-app-257c4-default-rtdb.asia-southeast1.firebasedatabase.app"
    private let queue = DispatchQueue(label: "status.sync", qos: .utility)
    private var timer: Timer?
    private var idToken: String?
    private var tokenExpiry = Date.distantPast
    private var payload: (() -> [String: Any])?

    var onResult: ((String) -> Void)?

    /// 기본 꺼짐 — 사용자가 메뉴에서 켜야 전송
    var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: "statusSyncOn") }
        set { UserDefaults.standard.set(newValue, forKey: "statusSyncOn"); if newValue { sendSoon() } }
    }

    var deviceID: String {
        if let id = UserDefaults.standard.string(forKey: "statusDeviceID") { return id }
        let id = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased())
        UserDefaults.standard.set(id, forKey: "statusDeviceID")
        return id
    }

    func start(payload: @escaping () -> [String: Any]) {
        self.payload = payload
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.send() }
        let t = Timer(timeInterval: 300, repeats: true) { [weak self] _ in self?.send() }
        t.tolerance = 30
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func sendSoon() { DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.send() } }

    /// 메인 스레드에서 호출: 값을 모아 뒤에서 전송
    func send() {
        guard enabled, let payload else { return }
        var body = payload()
        body["updatedAt"] = Int(Date().timeIntervalSince1970 * 1000)
        guard let json = try? JSONSerialization.data(withJSONObject: body) else { return }
        let id = deviceID
        queue.async { [weak self] in
            guard let self else { return }
            let result: String
            do {
                let token = try self.token()
                try self.put(path: "mac_status/\(id)", json: json, token: token)
                result = "성공"
            } catch let e as SyncError {
                if case .http(let code, _) = e, code == 401 { self.idToken = nil }
                result = e.message
            } catch {
                result = "오류"
            }
            let f = DateFormatter(); f.dateFormat = "HH:mm"
            let line = "\(f.string(from: Date())) \(result)"
            DispatchQueue.main.async { self.onResult?(line) }
        }
    }

    // MARK: - REST

    enum SyncError: Error {
        case http(Int, String)
        case network
        var message: String {
            switch self {
            case .network: return "네트워크 오류"
            case .http(let code, let body):
                if body.contains("ADMIN_ONLY_OPERATION") || body.contains("OPERATION_NOT_ALLOWED") { return "익명 로그인이 꺼져 있음" }
                if code == 401 || body.lowercased().contains("permission") { return "쓰기 권한 없음(규칙)" }
                return "오류 \(code)"
            }
        }
    }

    private func request(_ url: URL, method: String, body: Data?, contentType: String = "application/json") throws -> Data {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.httpBody = body
        req.timeoutInterval = 20
        req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        let sem = DispatchSemaphore(value: 0)
        var out: (Data?, URLResponse?, Error?)
        URLSession.shared.dataTask(with: req) { d, r, e in out = (d, r, e); sem.signal() }.resume()
        _ = sem.wait(timeout: .now() + 25)
        guard let http = out.1 as? HTTPURLResponse, let data = out.0 else { throw SyncError.network }
        guard (200..<300).contains(http.statusCode) else {
            throw SyncError.http(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        return data
    }

    private func token() throws -> String {
        if let t = idToken, tokenExpiry > Date() { return t }
        let d = UserDefaults.standard
        if let refresh = d.string(forKey: "statusRefreshToken") {
            let url = URL(string: "https://securetoken.googleapis.com/v1/token?key=\(apiKey)")!
            let body = "grant_type=refresh_token&refresh_token=\(refresh)".data(using: .utf8)
            if let data = try? request(url, method: "POST", body: body, contentType: "application/x-www-form-urlencoded"),
               let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let t = o["id_token"] as? String {
                if let r = o["refresh_token"] as? String { d.set(r, forKey: "statusRefreshToken") }
                let exp = Double(o["expires_in"] as? String ?? "3600") ?? 3600
                idToken = t
                tokenExpiry = Date().addingTimeInterval(exp - 120)
                return t
            }
            d.removeObject(forKey: "statusRefreshToken")
        }
        // 익명 계정 새로 만들기
        let url = URL(string: "https://identitytoolkit.googleapis.com/v1/accounts:signUp?key=\(apiKey)")!
        let data = try request(url, method: "POST", body: #"{"returnSecureToken":true}"#.data(using: .utf8))
        let o = (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        guard let t = o["idToken"] as? String else { throw SyncError.network }
        if let r = o["refreshToken"] as? String { d.set(r, forKey: "statusRefreshToken") }
        let exp = Double(o["expiresIn"] as? String ?? "3600") ?? 3600
        idToken = t
        tokenExpiry = Date().addingTimeInterval(exp - 120)
        return t
    }

    private func put(path: String, json: Data, token: String) throws {
        let url = URL(string: "\(dbURL)/\(path).json?auth=\(token)")!
        _ = try request(url, method: "PUT", body: json)
    }
}
