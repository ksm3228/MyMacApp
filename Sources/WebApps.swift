import SwiftUI
import AppKit

// 내 웹앱 바로가기 — 앱 허브(ksm3228/apps)와 같은 목록
struct WebApp: Identifiable {
    let id: String       // GitHub Pages 경로
    let name: String
    let symbol: String   // SF Symbol
    let color: Color
    let category: String
    var url: URL { URL(string: "https://ksm3228.github.io/\(id)/")! }
}

private func hex(_ s: String) -> Color {
    var v: UInt64 = 0
    Scanner(string: s.replacingOccurrences(of: "#", with: "")).scanHexInt64(&v)
    return Color(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
}

let webAppCategories = ["진료", "생활·재정", "교회·모임", "기타"]

let webApps: [WebApp] = [
    WebApp(id: "ward-app", name: "병동 환자", symbol: "cross.case.fill", color: hex("#0a84ff"), category: "진료"),
    WebApp(id: "referral", name: "타과의뢰", symbol: "paperplane.fill", color: hex("#5e5ce6"), category: "진료"),
    WebApp(id: "weightreduction", name: "비만·골다공증", symbol: "scalemass.fill", color: hex("#30b0c7"), category: "진료"),
    WebApp(id: "telehealth", name: "비대면 진료", symbol: "video.fill", color: hex("#34c759"), category: "진료"),
    WebApp(id: "budget", name: "가계부", symbol: "wonsign.circle.fill", color: hex("#ff9f0a"), category: "생활·재정"),
    WebApp(id: "refund", name: "연말정산", symbol: "doc.text.fill", color: hex("#ff6482"), category: "생활·재정"),
    WebApp(id: "mortgage", name: "주택자금", symbol: "house.fill", color: hex("#bf5af2"), category: "생활·재정"),
    WebApp(id: "car_care", name: "차계부", symbol: "car.fill", color: hex("#64d2ff"), category: "생활·재정"),
    WebApp(id: "Exercise_weight", name: "운동·체중", symbol: "figure.walk", color: hex("#30d158"), category: "생활·재정"),
    WebApp(id: "migraine_med", name: "약 복용", symbol: "pills.fill", color: hex("#ff453a"), category: "생활·재정"),
    WebApp(id: "committee", name: "위원회 자료실", symbol: "folder.fill", color: hex("#ac8e68"), category: "교회·모임"),
    WebApp(id: "committe-budget", name: "회계 장부", symbol: "book.closed.fill", color: hex("#ffd60a"), category: "교회·모임"),
    WebApp(id: "mom_school", name: "어머니학교", symbol: "heart.fill", color: hex("#ff375f"), category: "교회·모임"),
    WebApp(id: "NCS", name: "콘티", symbol: "music.note", color: hex("#5856d6"), category: "교회·모임"),
    WebApp(id: "Danang_travel", name: "여행 플래너", symbol: "airplane", color: hex("#32ade6"), category: "기타"),
    WebApp(id: "PDF-to-PPTX", name: "PDF→PPTX", symbol: "doc.richtext.fill", color: hex("#ff9500"), category: "기타"),
    WebApp(id: "meeting_image", name: "모임 이미지", symbol: "photo.fill", color: hex("#8e8e93"), category: "기타"),
    WebApp(id: "Parkjongho_concert", name: "박종호 콘서트", symbol: "mic.fill", color: hex("#af52de"), category: "기타"),
    WebApp(id: "AI_bot_Apetite", name: "AI 봇", symbol: "cpu", color: hex("#636366"), category: "기타"),
]

struct WebAppsGrid: View {
    let open: (URL) -> Void
    @AppStorage("webAppsTab") private var tab = "진료"
    @AppStorage("hiddenWebApps") private var hiddenRaw = ""
    private var hidden: Set<String> { Set(hiddenRaw.split(separator: ",").map(String.init)) }
    private func setHidden(_ s: Set<String>) { hiddenRaw = s.sorted().joined(separator: ",") }

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 4)

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("", selection: $tab) {
                ForEach(webAppCategories, id: \.self) { Text($0).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            LazyVGrid(columns: columns, spacing: 10) {
                ForEach(webApps.filter { $0.category == tab && !hidden.contains($0.id) }) { app in
                    Button { open(app.url) } label: {
                        VStack(spacing: 5) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 9).fill(app.color).frame(width: 40, height: 40)
                                Image(systemName: app.symbol)
                                    .font(.system(size: 18, weight: .semibold))
                                    .foregroundColor(.white)
                            }
                            Text(app.name)
                                .font(.system(size: 11))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(app.url.absoluteString)
                    .contextMenu {
                        Button("숨기기") { var h = hidden; h.insert(app.id); setHidden(h) }
                    }
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
            let hiddenHere = webApps.filter { $0.category == tab && hidden.contains($0.id) }
            if !hiddenHere.isEmpty {
                Menu("숨긴 앱 \(hiddenHere.count)개") {
                    ForEach(hiddenHere) { app in
                        Button("\(app.name) 다시 보이기") { var h = hidden; h.remove(app.id); setHidden(h) }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .font(.system(size: 12))
            }
        }
    }
}

// MARK: - 항상 또렷한 스위치·체크 상자 (비활성 창에서도 파란색 유지)

struct BlueSwitchStyle: ToggleStyle {
    @Environment(\.isEnabled) var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        let on = configuration.isOn
        return HStack(spacing: 6) {
            configuration.label
            ZStack(alignment: on ? .trailing : .leading) {
                Capsule()
                    .fill(on ? Color(red: 0.0, green: 0.48, blue: 1.0) : Color.primary.opacity(0.18))
                    .frame(width: 38, height: 22)
                Circle()
                    .fill(Color.white)
                    .shadow(color: .black.opacity(0.25), radius: 1, y: 0.5)
                    .frame(width: 18, height: 18)
                    .padding(2)
            }
            .opacity(isEnabled ? 1 : 0.4)
            .animation(.easeInOut(duration: 0.15), value: on)
            .onTapGesture { if isEnabled { configuration.isOn.toggle() } }
        }
    }
}

struct BlueCheckboxStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        let on = configuration.isOn
        return Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(on ? Color(red: 0.0, green: 0.48, blue: 1.0) : Color.clear)
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(on ? Color.clear : Color.primary.opacity(0.35), lineWidth: 1)
                    if on {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.white)
                    }
                }
                .frame(width: 16, height: 16)
                configuration.label
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
