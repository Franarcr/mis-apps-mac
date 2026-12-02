import SwiftUI
import UserNotifications

/// «Semana limpia»: cada día Fran marca si cumplió, comió dulce o comió de más. Cada día limpio es un punto;
/// si llega a su meta en la semana gana la recompensa que él mismo puso, y Vital guarda si la cobró.
/// Las semanas van de lunes a domingo y se numeran como en el calendario ISO (semana 48, etc.).
enum DayMark: String, Codable, CaseIterable {
    case clean, sweet, overate

    var title: String {
        switch self {
        case .clean: "Cumplí"
        case .sweet: "Comí dulce"
        case .overate: "Comí de más"
        }
    }

    var emoji: String {
        switch self {
        case .clean: "✅"
        case .sweet: "🍬"
        case .overate: "🍽️"
        }
    }
}

/// Meta y recompensa de una semana, y cuándo la cobró.
struct WeekPlan: Codable, Equatable {
    var goal: Int
    var reward: String
    var claimedAt: Date?
}

/// Una semana del calendario ISO (empieza el lunes).
struct CleanWeek: Hashable, Identifiable {
    let year: Int
    let number: Int
    let start: Date

    static let calendar: Calendar = {
        var c = Calendar(identifier: .iso8601)
        c.timeZone = .current
        c.locale = Locale(identifier: "es_CR")
        return c
    }()

    init(containing date: Date) {
        let cal = Self.calendar
        let parts = cal.dateComponents([.yearForWeekOfYear, .weekOfYear], from: date)
        year = parts.yearForWeekOfYear ?? 0
        number = parts.weekOfYear ?? 0
        start = cal.date(from: parts) ?? cal.startOfDay(for: date)
    }

    var id: String { "\(year)-\(number)" }
    var days: [Date] { (0..<7).map { Self.calendar.date(byAdding: .day, value: $0, to: start)! } }
    var end: Date { Self.calendar.date(byAdding: .day, value: 7, to: start)! }
    var previous: CleanWeek { CleanWeek(containing: Self.calendar.date(byAdding: .day, value: -7, to: start)!) }
    var isCurrent: Bool { Date.now >= start && Date.now < end }
    var isOver: Bool { Date.now >= end }
    var title: String { "Semana \(number)" }
    var range: String {
        let last = Self.calendar.date(byAdding: .day, value: 6, to: start)!
        return "\(start.formatted(.dateTime.day().month(.abbreviated))) – \(last.formatted(.dateTime.day().month(.abbreviated)))"
    }

    static func dayKey(_ date: Date) -> String {
        let p = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", p.year ?? 0, p.month ?? 0, p.day ?? 0)
    }
}

/// Lo guardado: la marca de cada día y el plan de cada semana. Va en UserDefaults como JSON.
@MainActor
final class CleanWeekStore: ObservableObject {
    private struct Saved: Codable {
        var days: [String: DayMark] = [:]
        var weeks: [String: WeekPlan] = [:]
    }

    private static let key = "semanaLimpia"
    private static let notificationID = "semana-limpia"
    @Published private var saved: Saved

    init() {
        saved = UserDefaults.standard.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } ?? Saved()
    }

    func mark(on day: Date) -> DayMark? { saved.days[CleanWeek.dayKey(day)] }

    func setMark(_ mark: DayMark?, on day: Date) {
        saved.days[CleanWeek.dayKey(day)] = mark
        persist()
    }

    /// El plan de la semana; si aún no tiene uno propio, la meta y la recompensa de la última semana que tuvo.
    func plan(for week: CleanWeek) -> WeekPlan? {
        if let own = saved.weeks[week.id] { return own }
        var w = week.previous
        for _ in 0..<104 {
            if let p = saved.weeks[w.id] { return WeekPlan(goal: p.goal, reward: p.reward) }
            w = w.previous
        }
        return nil
    }

    func setPlan(goal: Int, reward: String, for week: CleanWeek) {
        var p = plan(for: week) ?? WeekPlan(goal: goal, reward: reward)
        p.goal = goal
        p.reward = reward
        saved.weeks[week.id] = p
        persist()
    }

    func setClaimed(_ claimed: Bool, for week: CleanWeek) {
        guard var p = plan(for: week) else { return }
        p.claimedAt = claimed ? .now : nil
        saved.weeks[week.id] = p
        persist()
    }

    func points(in week: CleanWeek) -> Int { week.days.filter { mark(on: $0) == .clean }.count }

    func won(_ week: CleanWeek) -> Bool {
        guard let p = plan(for: week) else { return false }
        return points(in: week) >= p.goal
    }

    /// Ya no llega: aunque todos los días sin marcar fueran limpios, no alcanza la meta.
    func cannotWin(_ week: CleanWeek) -> Bool {
        guard let p = plan(for: week) else { return false }
        let open = week.days.filter { mark(on: $0) == nil }.count
        return points(in: week) + open < p.goal
    }

    /// Semanas con algo marcado o con plan propio, de la más nueva a la más vieja (siempre incluye la actual).
    var history: [CleanWeek] {
        var weeks = Set(saved.days.keys.compactMap(Self.date(fromKey:)).map(CleanWeek.init(containing:)))
        weeks.formUnion(saved.weeks.keys.compactMap(Self.week(fromID:)))
        weeks.insert(CleanWeek(containing: .now))
        return weeks.sorted { $0.start > $1.start }
    }

    private static func date(fromKey key: String) -> Date? {
        let p = key.split(separator: "-").compactMap { Int($0) }
        guard p.count == 3 else { return nil }
        return CleanWeek.calendar.date(from: DateComponents(year: p[0], month: p[1], day: p[2]))
    }

    private static func week(fromID id: String) -> CleanWeek? {
        let p = id.split(separator: "-").compactMap { Int($0) }
        guard p.count == 2,
              let d = CleanWeek.calendar.date(from: DateComponents(weekday: 2, weekOfYear: p[1], yearForWeekOfYear: p[0]))
        else { return nil }
        return CleanWeek(containing: d)
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(saved) { UserDefaults.standard.set(data, forKey: Self.key) }
        Task { await scheduleReminder() }
    }

    /// El domingo a las 20:00, si ganó la semana y aún no marcó la recompensa como cobrada.
    private func scheduleReminder() async {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.notificationID])
        let week = CleanWeek(containing: .now)
        guard won(week), let p = plan(for: week), p.claimedAt == nil,
              let sunday = week.days.last,
              let when = CleanWeek.calendar.date(bySettingHour: 20, minute: 0, second: 0, of: sunday), when > .now,
              (try? await center.requestAuthorization(options: [.alert, .sound])) == true
        else { return }
        let content = UNMutableNotificationContent()
        content.title = "\(week.title): ¡ganaste tu recompensa!"
        content.body = p.reward.isEmpty ? "Cuando la cobres, márcala en Vital." : "«\(p.reward)». Cuando la cobres, márcala en Vital."
        content.sound = .default
        let parts = CleanWeek.calendar.dateComponents([.year, .month, .day, .hour, .minute], from: when)
        try? await center.add(UNNotificationRequest(identifier: Self.notificationID, content: content,
                                                    trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)))
    }
}

// MARK: - Vistas

/// La tarjeta de una semana: los 7 días, los puntos, la recompensa y si la cobró.
struct CleanWeekCard: View {
    @ObservedObject var store: CleanWeekStore
    let week: CleanWeek
    var showsHistoryLink = true
    @State private var editingPlan = false

    private let letters = ["L", "M", "X", "J", "V", "S", "D"]

    var body: some View {
        let plan = store.plan(for: week)
        let points = store.points(in: week)
        Card {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Semana limpia").font(.headline)
                        Text("\(week.title) · \(week.range)").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if showsHistoryLink {
                        NavigationLink { CleanWeekHistory(store: store) } label: {
                            Label("Historial", systemImage: "clock.arrow.circlepath").labelStyle(.iconOnly)
                        }
                    }
                }

                HStack(spacing: 0) {
                    ForEach(Array(week.days.enumerated()), id: \.offset) { i, day in
                        dayButton(day, letter: letters[i]).frame(maxWidth: .infinity)
                    }
                }

                if let plan {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("\(points) de \(plan.goal) días limpios").font(.callout.weight(.semibold))
                            Spacer()
                            Button { editingPlan = true } label: { Image(systemName: "pencil") }
                        }
                        ProgressView(value: Double(min(points, plan.goal)), total: Double(max(1, plan.goal)))
                            .tint(store.won(week) ? .green : .cyan)
                        Text(plan.reward.isEmpty ? "Sin recompensa escrita" : "Recompensa: \(plan.reward)")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    rewardStatus(plan)
                } else {
                    Button { editingPlan = true } label: {
                        Label("Pon tu meta y tu recompensa", systemImage: "gift")
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .sheet(isPresented: $editingPlan) {
            CleanWeekPlanEditor(week: week, plan: plan) { goal, reward in
                store.setPlan(goal: goal, reward: reward, for: week)
            }
        }
    }

    private func dayButton(_ day: Date, letter: String) -> some View {
        let mark = store.mark(on: day)
        let future = day > .now
        let today = CleanWeek.calendar.isDateInToday(day)
        return Menu {
            ForEach(DayMark.allCases, id: \.self) { m in
                Button("\(m.emoji) \(m.title)") { store.setMark(m, on: day) }
            }
            if mark != nil {
                Button("Quitar marca", role: .destructive) { store.setMark(nil, on: day) }
            }
        } label: {
            VStack(spacing: 4) {
                Text(letter).font(.caption2.weight(today ? .bold : .regular))
                    .foregroundStyle(today ? .primary : .secondary)
                ZStack {
                    Circle().fill(.white.opacity(mark == nil ? 0.08 : 0.14))
                    if today { Circle().stroke(.white.opacity(0.7), lineWidth: 1.5) }
                    Text(mark?.emoji ?? "").font(.system(size: 17))
                }
                .frame(width: 38, height: 38)
            }
            .opacity(future ? 0.35 : 1)
        }
        .disabled(future)
    }

    @ViewBuilder
    private func rewardStatus(_ plan: WeekPlan) -> some View {
        if store.won(week) {
            if let claimed = plan.claimedAt {
                HStack {
                    Label("Recompensa cobrada el \(claimed.formatted(.dateTime.weekday(.wide).day().month(.abbreviated)))",
                          systemImage: "checkmark.seal.fill")
                        .font(.callout.weight(.semibold)).foregroundStyle(.green)
                    Spacer()
                    Button("Deshacer") { store.setClaimed(false, for: week) }.font(.caption)
                }
            } else {
                HStack {
                    Label("¡Ganaste tu recompensa!", systemImage: "gift.fill")
                        .font(.callout.weight(.semibold)).foregroundStyle(.green)
                    Spacer()
                    Button("Ya la cobré") { store.setClaimed(true, for: week) }.buttonStyle(.borderedProminent).tint(.green)
                }
            }
        } else if store.cannotWin(week) {
            Label(week.isOver ? "No llegaste a la meta" : "Esta semana ya no llegas a la meta",
                  systemImage: "xmark.circle").font(.callout).foregroundStyle(.orange)
        }
    }
}

/// Meta (días limpios de 7) y recompensa. Se usa también para las semanas siguientes hasta que la cambie.
struct CleanWeekPlanEditor: View {
    let week: CleanWeek
    let onSave: (Int, String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var goal: Int
    @State private var reward: String

    init(week: CleanWeek, plan: WeekPlan?, onSave: @escaping (Int, String) -> Void) {
        self.week = week
        self.onSave = onSave
        _goal = State(initialValue: plan?.goal ?? 7)
        _reward = State(initialValue: plan?.reward ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Stepper("\(goal) de 7 días limpios", value: $goal, in: 1...7)
                } header: { Text("Meta") }
                Section {
                    TextField("Por ejemplo: una pizza el domingo", text: $reward)
                } header: { Text("Recompensa") } footer: {
                    Text("Vale para la \(week.title.lowercased()) y para las siguientes hasta que la cambies.")
                }
            }
            .navigationTitle(week.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancelar") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Guardar") {
                        onSave(goal, reward.trimmingCharacters(in: .whitespacesAndNewlines))
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

/// Todas las semanas, con sus puntos y si la recompensa se ganó y se cobró.
struct CleanWeekHistory: View {
    @ObservedObject var store: CleanWeekStore

    var body: some View {
        let weeks = store.history
        let finished = weeks.filter { $0.isOver && store.plan(for: $0) != nil }
        let won = finished.filter { store.won($0) }
        let claimed = weeks.filter { store.won($0) && store.plan(for: $0)?.claimedAt != nil }
        List {
            if !finished.isEmpty {
                Section {
                    Text("Ganaste \(won.count) de \(finished.count) semanas · cobraste \(claimed.count) recompensas")
                        .font(.callout)
                }
            }
            Section {
                ForEach(weeks) { week in
                    NavigationLink {
                        ScrollView { CleanWeekCard(store: store, week: week, showsHistoryLink: false).padding() }
                            .navigationTitle(week.title)
                    } label: { row(week) }
                }
            }
        }
        .navigationTitle("Semanas")
    }

    private func row(_ week: CleanWeek) -> some View {
        let plan = store.plan(for: week)
        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(week.title) · \(String(week.year))").font(.body.weight(.semibold))
                Text("\(week.range) · \(store.points(in: week))\(plan.map { " de \($0.goal)" } ?? "") días limpios")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            status(week, plan)
        }
    }

    @ViewBuilder
    private func status(_ week: CleanWeek, _ plan: WeekPlan?) -> some View {
        if store.won(week) {
            if plan?.claimedAt != nil {
                Label("Cobrada", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
            } else {
                Label("Sin cobrar", systemImage: "gift").foregroundStyle(.orange)
            }
        } else if week.isOver {
            Text("No lograda").foregroundStyle(.secondary)
        } else {
            Text("En curso").foregroundStyle(.cyan)
        }
    }
}
