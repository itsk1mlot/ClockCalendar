import AppKit
import ApplicationServices
import EventKit
import ServiceManagement
import SwiftUI

// MARK: - 달력 데이터

struct DayEvent: Identifiable {
    let id: String
    let title: String
    let time: String
    let color: Color
}

/// 화면에 보이는 42일 중 일정이 걸친 구간
struct EventSpan {
    let calendarID: String
    let title: String
    let time: String
    let color: Color
    let days: ClosedRange<Int>
    let startsEarlier: Bool
    let endsLater: Bool
    var isMultiDay: Bool { days.count > 1 || startsEarlier || endsLater }
}

/// 날짜 밑에 그릴 표시
struct DayMarks {
    struct Bar { let color: Color, isStart: Bool, isEnd: Bool }
    static let lanes = 2
    var bars: [Bar?] = Array(repeating: nil, count: lanes)
    var dots: [Color] = []
}

final class CalendarModel: ObservableObject {
    @Published var month = Date()
    @Published var today = Date()
    /// 날짜(자정) → 그날 일정
    @Published var events: [Date: [DayEvent]] = [:]
    @Published var marks: [Date: DayMarks] = [:]
    /// 아래에 일정을 보여줄 날짜. 항상 하나는 골라져 있다.
    @Published private(set) var selected = Calendar.autoupdatingCurrent.startOfDay(for: Date())
    /// 목록 높이가 달라져야 할 때 불린다.
    var onListChange: () -> Void = {}

    private let store = EKEventStore()
    private let queue = DispatchQueue(label: "calendar-events", qos: .userInitiated)
    private var request = 0

    var calendar: Calendar { Calendar.autoupdatingCurrent }

    func reset() {
        today = Date()
        month = today
        selected = calendar.startOfDay(for: today) // 열면 오늘 일정이 바로 보인다
        loadEvents()
        onListChange()
    }

    /// 맥 캘린더 앱에 연결된 계정(iCloud 등)의 일정을 읽는다. 읽기만 하고 고치지 않는다.
    func connectCalendar() {
        NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: store, queue: .main) { [weak self] _ in
            self?.loadEvents()
        }
        store.requestFullAccessToEvents { [weak self] granted, _ in
            guard granted else { return }
            DispatchQueue.main.async {
                self?.store.reset() // 허용 전에 만든 저장소는 비어 있을 수 있다
                self?.loadEvents()
            }
        }
    }

    /// 조회가 느려도 달력이 늦게 뜨지 않도록 뒤에서 읽고, 끝나면 내용만 바꾼다.
    private func loadEvents() {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return onListChange() }
        request += 1
        let current = request, cal = calendar, days = days, store = store
        queue.async {
            let end = cal.date(byAdding: .day, value: 1, to: days.last!)!
            let events = store.events(matching: store.predicateForEvents(withStart: days[0], end: end, calendars: nil))
                .filter { event in
                    event.status != .canceled
                        && event.attendees?.first(where: \.isCurrentUser)?.participantStatus != .declined
                }
                .sorted { $0.isAllDay == $1.isAllDay ? $0.startDate < $1.startDate : $0.isAllDay }
            let spans: [EventSpan] = events.compactMap { event in
                guard let source = event.calendar, let color = source.cgColor else { return nil }
                // 자정에 끝나면 그 다음 날은 뺀다.
                let covered = days.indices.filter { i in
                    let next = i + 1 < days.count ? days[i + 1] : end
                    return event.startDate < next && (event.endDate > days[i] || event.startDate >= days[i])
                }
                guard let first = covered.first, let last = covered.last else { return nil }
                let earlier = event.startDate < days[0], later = event.endDate > end
                return EventSpan(
                    calendarID: source.calendarIdentifier,
                    title: event.title?.isEmpty == false ? event.title : "제목 없음",
                    time: Self.timeText(event, isMultiDay: first != last || earlier || later),
                    color: Color(cgColor: color), days: first...last, startsEarlier: earlier, endsLater: later)
            }
            let result = Self.arrange(spans, days: days)
            DispatchQueue.main.async {
                guard self.request == current else { return }
                // 다른 달을 보다가 닫아도 오늘 일정은 남아 있어야 다음에 열 때 높이가 흔들리지 않는다.
                self.events.merge(result.events) { $1 }
                self.marks = result.marks
                self.onListChange()
            }
        }
    }

    private static func timeText(_ event: EKEvent, isMultiDay: Bool) -> String {
        func day(_ date: Date) -> String { date.formatted(.dateTime.month().day()) }
        func clock(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }
        switch (event.isAllDay, isMultiDay) {
        case (true, false): return "하루 종일"
        case (true, true): return "\(day(event.startDate)) – \(day(event.endDate.addingTimeInterval(-1)))"
        case (false, true): return "\(day(event.startDate)) \(clock(event.startDate)) – \(day(event.endDate)) \(clock(event.endDate))"
        case (false, false):
            return event.startDate == event.endDate ? clock(event.startDate) : "\(clock(event.startDate)) – \(clock(event.endDate))"
        }
    }

    func move(_ months: Int) {
        // 31일 → 2월처럼 날짜가 밀리지 않도록 항상 1일 기준으로 이동
        let first = calendar.dateInterval(of: .month, for: month)!.start
        month = calendar.date(byAdding: .month, value: months, to: first)!
        // 넘긴 달에서도 일정 칸이 비지 않게, 이번 달이면 오늘을, 아니면 1일을 고른다.
        selected = calendar.isDate(today, equalTo: month, toGranularity: .month) ? calendar.startOfDay(for: today) : month
        loadEvents() // 다 읽은 뒤에 높이를 한 번만 바꾼다
    }

    func select(_ date: Date) {
        selected = date
        onListChange()
    }

    /// 날짜별 목록과 표시를 만든다. 여러 날 일정은 이어진 막대, 하루 일정은 점.
    static func arrange(_ spans: [EventSpan], days: [Date]) -> (events: [Date: [DayEvent]], marks: [Date: DayMarks]) {
        var events = days.map { _ in [DayEvent]() }
        var marks = days.map { _ in DayMarks() }
        var seen = days.map { _ in Set<String>() }
        func addDot(_ span: EventSpan, on day: Int) {
            // 한 캘린더에 일정이 여러 개여도 점은 하나
            if marks[day].dots.count < 4, seen[day].insert(span.calendarID).inserted { marks[day].dots.append(span.color) }
        }
        for (index, span) in spans.enumerated() {
            for day in span.days {
                events[day].append(DayEvent(id: "\(index)", title: span.title, time: span.time, color: span.color))
                if !span.isMultiDay { addDot(span, on: day) }
            }
        }
        // 막대는 한 주 안에서 같은 줄을 유지해야 이어져 보인다. 먼저 시작하고 긴 일정부터 자리를 준다.
        let long = spans.filter(\.isMultiDay).sorted {
            $0.days.lowerBound == $1.days.lowerBound ? $0.days.count > $1.days.count : $0.days.lowerBound < $1.days.lowerBound
        }
        for week in 0..<(days.count / 7) {
            let range = (week * 7)...(week * 7 + 6)
            for span in long where span.days.overlaps(range) {
                let part = span.days.clamped(to: range)
                guard let lane = (0..<DayMarks.lanes).first(where: { lane in part.allSatisfy { marks[$0].bars[lane] == nil } }) else {
                    part.forEach { addDot(span, on: $0) } // 줄이 모자라면 점으로
                    continue
                }
                for day in part {
                    marks[day].bars[lane] = DayMarks.Bar(
                        color: span.color, isStart: day == span.days.lowerBound && !span.startsEarlier,
                        isEnd: day == span.days.upperBound && !span.endsLater)
                }
            }
        }
        return (Dictionary(uniqueKeysWithValues: zip(days, events)), Dictionary(uniqueKeysWithValues: zip(days, marks)))
    }

    /// 6주(42일) 고정이라 달을 넘겨도 창 크기가 변하지 않는다.
    var days: [Date] {
        let first = calendar.dateInterval(of: .month, for: month)!.start
        let offset = (calendar.component(.weekday, from: first) - calendar.firstWeekday + 7) % 7
        return (0..<42).map { calendar.date(byAdding: .day, value: $0 - offset, to: first)! }
    }

    /// 이번 달이 걸친 주만 그린다.
    var weeks: [[Date]] {
        let all = days
        return (0..<6).map { Array(all[$0 * 7..<$0 * 7 + 7]) }
            .filter { week in week.contains { calendar.isDate($0, equalTo: month, toGranularity: .month) } }
    }

    var weekdays: [(index: Int, name: String)] {
        (0..<7).map {
            let i = (calendar.firstWeekday - 1 + $0) % 7
            return (i, calendar.veryShortStandaloneWeekdaySymbols[i])
        }
    }
}

// MARK: - 달력 화면

/// 화면 치수. 창 높이를 미리 계산해야 해서 모두 고정한다.
private enum Metrics {
    static let width: CGFloat = 344
    static let side: CGFloat = 11 // 남는 322를 7로 나누면 한 칸이 딱 46이라 띠 사이에 틈이 안 생긴다
    static let top: CGFloat = 14, title: CGFloat = 28, titleGap: CGFloat = 8, weekday: CGFloat = 18, weekdayGap: CGFloat = 4
    static let week: CGFloat = 38, bottom: CGFloat = 10
    static let disc: CGFloat = 28
    static let corner: CGFloat = 22
    static let trayInset: CGFloat = 8, trayPadding: CGFloat = 12, trayTitle: CGFloat = 16, trayGap: CGFloat = 10
    static let row: CGFloat = 34, rowGap: CGFloat = 10, visibleRows = 3

    static func month(weeks: Int) -> CGFloat {
        top + title + titleGap + weekday + weekdayGap + CGFloat(weeks) * week + bottom
    }
    static func rows(_ count: Int) -> CGFloat {
        let shown = CGFloat(min(count, visibleRows))
        return shown * row + max(0, shown - 1) * rowGap
    }
    static func tray(_ count: Int) -> CGFloat {
        trayPadding * 2 + trayTitle + (count > 0 ? trayGap + rows(count) : 0)
    }
}

/// 누른 날짜의 일정
struct EventTray: View {
    let date: Date
    let today: Date
    let calendar: Calendar
    let events: [DayEvent]

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.trayGap) {
            HStack(spacing: 6) {
                if let relative { Text(relative).foregroundStyle(.primary) }
                Text(date.formatted(.dateTime.month(.wide).day().weekday(.wide)))
                    .foregroundStyle(relative == nil ? .primary : .secondary)
                Spacer()
                if events.isEmpty {
                    Text("일정 없음").foregroundStyle(.secondary)
                } else if events.count > Metrics.visibleRows {
                    Text("\(events.count)개").foregroundStyle(.secondary) // 스크롤하면 더 있다는 표시
                }
            }
            .font(.system(size: 12, weight: .semibold))
            .frame(height: Metrics.trayTitle)
            if !events.isEmpty {
                ScrollView {
                    VStack(spacing: Metrics.rowGap) { ForEach(events) { row($0) } }
                }
                .scrollIndicators(.never)
                .scrollDisabled(events.count <= Metrics.visibleRows)
                .frame(height: Metrics.rows(events.count))
                .id(date) // 날짜를 바꾸면 맨 위부터 보인다
            }
        }
        .padding(Metrics.trayPadding)
        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: Metrics.corner - Metrics.trayInset))
        .padding([.horizontal, .bottom], Metrics.trayInset)
    }

    private var relative: String? {
        switch calendar.dateComponents([.day], from: calendar.startOfDay(for: today), to: date).day {
        case 0: return "오늘"
        case 1: return "내일"
        case -1: return "어제"
        default: return nil
        }
    }

    private func row(_ event: DayEvent) -> some View {
        HStack(spacing: 10) {
            Capsule().fill(event.color).frame(width: 4)
            VStack(alignment: .leading, spacing: 2) {
                Text(event.title).font(.system(size: 13, weight: .medium))
                Text(event.time).font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
            }
            .lineLimit(1)
            Spacer(minLength: 0)
        }
        .frame(height: Metrics.row)
        .accessibilityElement(children: .combine)
    }
}

struct CalendarView: View {
    /// 기준 크기(5주짜리 달, 일정 칸 제외). 실제 높이는 여기서 늘고 준다.
    static let baseSize = NSSize(width: Metrics.width, height: Metrics.month(weeks: 5))

    /// 지금 보여줄 내용에 맞는 높이
    static func height(for model: CalendarModel) -> CGFloat {
        Metrics.month(weeks: model.weeks.count) + Metrics.tray(model.events[model.selected]?.count ?? 0) + Metrics.trayInset
    }

    @ObservedObject var model: CalendarModel
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            monthView
            EventTray(date: model.selected, today: model.today, calendar: model.calendar, events: model.events[model.selected] ?? [])
        }
        .frame(width: Metrics.width)
        // 제 크기대로 놓고, 창이 늘어난 만큼만 보이게 한다.
        .fixedSize(horizontal: false, vertical: true)
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
        .clipShape(RoundedRectangle(cornerRadius: Metrics.corner))
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: Metrics.corner))
    }

    private var monthView: some View {
        let weeks = model.weeks
        return VStack(spacing: 0) {
            HStack(spacing: 7) {
                Text(model.month.formatted(.dateTime.month(.wide))).fontWeight(.bold)
                Text(verbatim: "\(model.calendar.component(.year, from: model.month))").fontWeight(.light).foregroundStyle(.secondary)
                Spacer()
                HStack(spacing: 0) {
                    iconButton("chevron.left", "이전 달") { model.move(-1) }
                    Button { model.reset() } label: {
                        Text("오늘").font(.system(size: 12, weight: .medium)).frame(height: 26).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    iconButton("chevron.right", "다음 달") { model.move(1) }
                }
                .background(Color.primary.opacity(0.08), in: Capsule())
            }
            .font(.system(size: 21, design: .rounded))
            .padding(.leading, 7)
            .padding(.trailing, 3)
            .frame(height: Metrics.title)
            .padding(.bottom, Metrics.titleGap)

            HStack(spacing: 0) {
                ForEach(model.weekdays, id: \.index) { day in
                    Text(day.name)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(day.index == 0 ? Color.red : Color.secondary)
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(height: Metrics.weekday)
            .padding(.bottom, Metrics.weekdayGap)

            ForEach(weeks, id: \.first) { week in
                HStack(spacing: 0) { ForEach(week, id: \.self) { dayCell($0) } }
            }
        }
        .padding(.horizontal, Metrics.side)
        .padding(.top, Metrics.top)
        .frame(height: Metrics.month(weeks: weeks.count), alignment: .top)
    }

    private func iconButton(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .bold))
                .frame(width: 30, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func dayCell(_ date: Date) -> some View {
        let cal = model.calendar
        let isToday = cal.isDate(date, inSameDayAs: model.today)
        let isSelected = model.selected == date
        let inMonth = cal.isDate(date, equalTo: model.month, toGranularity: .month)
        let isSunday = cal.component(.weekday, from: date) == 1
        let marks = model.marks[date] ?? DayMarks()
        // 시스템 글자색은 유리 배경과 섞여 띠 위에서 흐려지므로 불투명한 색을 쓴다.
        let ink = colorScheme == .dark ? Color.white : Color.black, paper = colorScheme == .dark ? Color.black : Color.white
        return Button { model.select(date) } label: {
            Text("\(cal.component(.day, from: date))")
                .font(.system(size: 14, weight: isToday ? .bold : .medium, design: .rounded))
                .monospacedDigit()
                // 색은 일정에만 쓰고, 오늘은 글자색을 뒤집은 원으로 표시한다.
                .foregroundStyle(isToday ? paper : isSunday && marks.bars[0] == nil ? Color.red : Color.primary)
                .frame(width: Metrics.disc, height: Metrics.disc)
                .background { if isToday { Circle().fill(ink) } }
                .overlay { if isSelected && !isToday { Circle().strokeBorder(Color.primary.opacity(0.7), lineWidth: 1.5) } }
                .frame(maxWidth: .infinity)
                .background { if let bar = marks.bars[0] { band(bar, radius: Metrics.disc / 2, inset: 9).opacity(0.38) } }
                .frame(height: Metrics.week, alignment: .top)
                .overlay(alignment: .top) { underMarks(marks).padding(.top, Metrics.disc + 2) }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(inMonth || isSelected ? 1 : 0.3)
        .accessibilityLabel(date.formatted(.dateTime.month().day().weekday()) + ", 일정 \(model.events[date]?.count ?? 0)개")
    }

    /// 여러 날 일정의 한 칸. 이어지는 쪽은 칸 끝까지 채워서 옆 칸과 맞닿는다.
    private func band(_ bar: DayMarks.Bar, radius: CGFloat, inset: CGFloat) -> some View {
        UnevenRoundedRectangle(
            topLeadingRadius: bar.isStart ? radius : 0, bottomLeadingRadius: bar.isStart ? radius : 0,
            bottomTrailingRadius: bar.isEnd ? radius : 0, topTrailingRadius: bar.isEnd ? radius : 0)
            .fill(bar.color)
            .padding(.leading, bar.isStart ? inset : 0)
            .padding(.trailing, bar.isEnd ? inset : 0)
    }

    /// 날짜 아래: 겹친 두 번째 여러 날 일정은 줄, 하루 일정은 점
    private func underMarks(_ marks: DayMarks) -> some View {
        VStack(spacing: 1) {
            if let bar = marks.bars[1] { band(bar, radius: 1.5, inset: 9).frame(height: 3) }
            HStack(spacing: 3) {
                ForEach(Array(marks.dots.enumerated()), id: \.offset) { _, color in
                    Circle().fill(color).frame(width: 4, height: 4)
                }
            }
        }
    }
}

// MARK: - 창

final class CalendarPanel: NSPanel {
    // 키 윈도우가 되면 둥근 모서리 밖으로 네모난 테두리가 생긴다. 글자를 입력할 일이 없으니 막는다.
    override var canBecomeKey: Bool { false }

    /// 키 윈도우가 아니고 클릭도 대신 전달받는 창이라 SwiftUI의 contextMenu가 열리지 않는다. 직접 띄운다.
    /// 누르고 있던 버튼을 떼면서 메뉴가 바로 닫히지 않도록, 뗄 때 연다.
    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .rightMouseDown: break
        case .rightMouseUp: makeMenu().popUp(positioning: nil, at: convertPoint(toScreen: event.locationInWindow), in: nil)
        default: super.sendEvent(event)
        }
    }

    func makeMenu() -> NSMenu {
        let menu = NSMenu()
        let login = menu.addItem(withTitle: "로그인 시 자동 실행", action: #selector(toggleLoginItem), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(.separator())
        menu.addItem(withTitle: "시계 달력 종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "").target = NSApp
        return menu
    }

    @objc private func toggleLoginItem() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSAlert(error: error).runModal()
        }
    }
}

/// 첫 클릭이 창 활성화에 먹히지 않고 바로 버튼에 전달되게 한다.
final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - 옆에서 밀려 나오는 움직임

/// 알림 센터의 움직임을 녹화해서 장면별 위치로 맞춘 값.
/// 다시 빌드하지 않고 조절할 수 있다. 예: defaults write local.clockcalendar startDelayMs -int 127
enum Tuning {
    private static func value(_ key: String, _ fallback: Double) -> Double {
        UserDefaults.standard.object(forKey: key) == nil ? fallback : UserDefaults.standard.double(forKey: key)
    }
    /// 클릭 후 출발까지
    static var openDelay: TimeInterval { value("startDelayMs", 128) / 1000 }
    static var closeDelay: TimeInterval { value("closeDelayMs", 22) / 1000 }
    /// 연타 뒤 이만큼 조용하면 알림 센터의 실제 상태에 맞춘다.
    static var settleDelay: TimeInterval { value("settleDelayMs", 600) / 1000 }
    /// 스프링 세기. 클수록 빠르다.
    static var openSpeed: CGFloat { max(1, value("openSpeed", 21.5)) }
    static var closeSpeed: CGFloat { max(1, value("closeSpeed", 19.5)) }
}

/// 창을 오른쪽 화면 밖과 제자리 사이에서 움직인다. 움직이는 도중에 방향을 바꿔도 속도가 이어진다.
final class PanelSlider: NSObject {
    private var stiffness: CGFloat = 1
    private let panel: NSPanel
    private var link: CADisplayLink?
    private var last: CFTimeInterval = 0
    private var rest = NSRect.zero
    private var travel: CGFloat = 0
    private var fades = false
    private var offset: CGFloat = 0
    private var velocity: CGFloat = 0
    private var target: CGFloat = 0
    /// 일정 목록 때문에 아래로 늘어난 높이
    private var extra: CGFloat = 0
    private var extraVelocity: CGFloat = 0
    private var extraTarget: CGFloat = 0
    /// 지금 보이는 높이. 알림 센터를 이만큼 내린다.
    var height: CGFloat { rest.height + extra }
    var onStep: () -> Void = {}

    init(panel: NSPanel) { self.panel = panel }

    /// 시작 위치(화면 밖)를 정한다. 아직 나가는 중이면 그 자리에서 이어 간다.
    func prepare(rest: NSRect, on screen: NSScreen) {
        let continuing = panel.isVisible && rest == self.rest
        self.rest = rest
        // 오른쪽에 다른 모니터가 붙어 있으면 그쪽으로 넘어가 보이므로 짧게 밀면서 흐리게 한다.
        let edge = NSPoint(x: screen.frame.maxX + 1, y: rest.midY)
        fades = NSScreen.screens.contains { $0.frame.contains(edge) }
        travel = fades ? 16 : screen.frame.maxX - rest.minX + 20
        if !continuing { offset = travel; velocity = 0; extra = extraTarget; extraVelocity = 0 }
        apply()
    }

    func slideIn() {
        target = 0
        stiffness = Tuning.openSpeed
        apply()
        panel.orderFrontRegardless()
        start()
    }

    func slideOut() {
        target = travel
        stiffness = Tuning.closeSpeed
        if panel.isVisible { start() }
    }

    func grow(to value: CGFloat) {
        guard value != extraTarget else { return }
        extraTarget = value
        if panel.isVisible { start() }
    }

    private func start() {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { offset = target; extra = extraTarget }
        guard link == nil else { return }
        last = CACurrentMediaTime()
        link = (panel.screen ?? NSScreen.screens[0]).displayLink(target: self, selector: #selector(step))
        link?.add(to: .main, forMode: .common)
    }

    @objc private func step(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        let dt = CGFloat(min(now - last, 0.05))
        last = now
        spring(&offset, &velocity, to: target, stiffness, dt)
        spring(&extra, &extraVelocity, to: extraTarget, Tuning.openSpeed, dt)
        let done = velocity == 0 && extraVelocity == 0
        apply()
        if done {
            link.invalidate()
            self.link = nil
            if target != 0 { panel.orderOut(nil) }
        }
        onStep()
    }

    private func spring(_ x: inout CGFloat, _ v: inout CGFloat, to goal: CGFloat, _ k: CGFloat, _ dt: CGFloat) {
        let a = x - goal, b = v + k * a, decay = exp(-k * dt)
        x = goal + (a + b * dt) * decay
        v = (b - k * (a + b * dt)) * decay
        if abs(x - goal) < 0.5 && abs(v) < 10 { x = goal; v = 0 }
    }

    private func apply() {
        panel.setFrame(NSRect(x: rest.minX + offset, y: rest.minY - extra, width: rest.width, height: height), display: true)
        panel.alphaValue = fades ? max(0, 1 - offset / travel) : 1
    }
}

// MARK: - 달력을 눌러도 알림 센터가 닫히지 않게

/// 알림 센터는 자기 바깥의 클릭을 보면 닫힌다. 달력 위의 클릭만 먼저 받아서 달력에 직접 전달한다.
/// 달력이 떠 있는 동안에만 켜지고, 손쉬운 사용 권한이 없으면 아무것도 하지 않는다.
final class ClickShield {
    private let panel: NSPanel
    private var tap: CFMachPort?
    private var held: Set<CGEventType> = []

    init(panel: NSPanel) { self.panel = panel }

    var isActive: Bool { tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false }

    func start() {
        if tap == nil, AXIsProcessTrusted() { create() }
        if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
    }

    func stop() {
        // 누른 채로 닫히면 떼는 신호까지는 받아야 한다.
        if held.isEmpty, let tap { CGEvent.tapEnable(tap: tap, enable: false) }
    }

    private func create() {
        let types: [CGEventType] = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask,
            callback: { _, type, event, info in
                let shield = Unmanaged<ClickShield>.fromOpaque(info!).takeUnretainedValue()
                return shield.handle(type, event) ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard let tap else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
    }

    /// true면 다른 앱에는 전달하지 않는다.
    private func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        let point = NSPoint(x: event.location.x, y: NSScreen.screens[0].frame.maxY - event.location.y)
        switch type {
        case .leftMouseDown, .rightMouseDown:
            // 우클릭 메뉴처럼 달력 위에 다른 창이 있으면 그 창의 클릭이다.
            guard panel.isVisible, panel.frame.contains(point),
                  NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0) == panel.windowNumber else { return false }
            held.insert(type)
            deliver(type == .leftMouseDown ? .leftMouseDown : .rightMouseDown, at: point)
            return true
        case .leftMouseUp:
            guard held.remove(.leftMouseDown) != nil else { return false }
            deliver(.leftMouseUp, at: point)
            return true
        case .rightMouseUp:
            guard held.remove(.rightMouseDown) != nil else { return false }
            deliver(.rightMouseUp, at: point)
            return true
        case .tapDisabledByTimeout:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        default:
            return false
        }
    }

    func deliver(_ type: NSEvent.EventType, at point: NSPoint) {
        guard let event = NSEvent.mouseEvent(
            with: type, location: panel.convertPoint(fromScreen: point), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return }
        NSApp.postEvent(event, atStart: false)
    }
}

// MARK: - 알림 센터 감지

enum NotificationCenterWatcher {
    /// 닫혀 있을 때 화면 밖에 있다가, 열리면 화면에 나타나는 알림 센터 창을 찾는다.
    /// 바탕화면 위젯도 같은 프로세스 소유지만 레이어가 음수라서 구분된다.
    static var isOpen: Bool {
        guard let app = NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.apple.notificationcenterui").first,
            let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]]
        else { return false }
        return windows.contains {
            ($0[kCGWindowOwnerPID as String] as? Int32) == app.processIdentifier
                && ($0[kCGWindowLayer as String] as? Int ?? 0) > 0
        }
    }
}

// MARK: - 알림 센터 내리기 (손쉬운 사용 권한 필요)

final class NotificationCenterMover {
    /// 내려 둔 창과 원래 자리
    private var moved: (window: AXUIElement, home: CGRect)?
    /// 열 때마다 바뀐다. 닫힌 직후 다시 열면 예약해 둔 원위치를 취소하는 데 쓴다.
    private var session = 0
    private var logsLeft = 0
    private var busy = false
    /// 다른 앱의 응답을 기다리는 작업이라 메인 스레드에서 하면 달력이 늦게 그려진다.
    private let queue = DispatchQueue(label: "notification-center-mover", qos: .userInteractive)

    static func askPermission() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    func begin() { queue.async { self.session += 1; self.logsLeft = 6; self.busy = false } }

    func keepDown(home: CGRect, distance: CGFloat) {
        queue.async {
            guard !self.busy else { return }
            self.busy = true
            self.performPush(home: home, distance: distance)
            // 밀린 요청이 쌓이지 않게, 이미 줄 서 있던 것들을 흘려보낸 뒤 다시 받는다.
            self.queue.async { self.busy = false }
        }
    }

    /// 알림 센터가 미끄러져 나가는 동안 위로 튀지 않도록 조금 기다렸다가 돌려놓는다.
    func restoreSoon() {
        queue.async {
            let current = self.session
            self.queue.asyncAfter(deadline: .now() + 0.4) {
                if self.session == current { self.performRestore() }
            }
        }
    }

    func restoreAndWait() { queue.sync { performRestore() } }
    func note(_ text: String) { queue.async { self.log(text) } }

    /// "내렸다"고 기억하지 않고 매번 실제 위치를 본다.
    /// 알림 센터는 다시 열릴 때 창을 새로 만들거나 제자리로 돌려놓기 때문이다.
    private func performPush(home: CGRect, distance: CGFloat) {
        guard AXIsProcessTrusted() else { return logLimited("권한 없음") }
        guard let app = NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.apple.notificationcenterui").first else { return }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.5)
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &value)
        let target = CGPoint(x: home.minX, y: home.minY + distance)
        // 위치만 옮긴다. 높이는 창도 안쪽 목록도 macOS가 바꿔주지 않아서 아래쪽은 Dock 뒤로 내려간다.
        // 바탕화면 위젯 창은 작다. 화면 폭만 한 창이 알림 센터.
        for window in value as? [AXUIElement] ?? [] {
            guard let size = size(of: window), abs(size.width - home.width) < 2,
                  let now = position(of: window), abs(now.x - home.minX) < 2 else { continue }
            moved = (window, home)
            if abs(now.y - target.y) >= 0.5 {
                let result = setPosition(target, of: window)
                logLimited("내리기: \(now.y) → \(target.y), 오류 \(result.rawValue)")
            }
        }
    }

    /// 다음에 뜨는 알림 배너까지 내려가 있지 않도록 원래 자리로 돌린다.
    private func performRestore() {
        guard let moved else { return }
        self.moved = nil
        // 창이 이미 사라졌으면 실패하는데, 그때는 되돌릴 것도 없다.
        _ = setPosition(moved.home.origin, of: moved.window)
    }

    private func logLimited(_ text: String) {
        guard logsLeft > 0 else { return }
        logsLeft -= 1
        log(text)
    }

    private func position(of element: AXUIElement) -> CGPoint? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &value) == .success,
              let value else { return nil }
        var point = CGPoint.zero
        return AXValueGetValue(value as! AXValue, .cgPoint, &point) ? point : nil
    }

    private func size(of element: AXUIElement) -> CGSize? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &value) == .success,
              let value else { return nil }
        var size = CGSize.zero
        return AXValueGetValue(value as! AXValue, .cgSize, &size) ? size : nil
    }

    private func setPosition(_ point: CGPoint, of element: AXUIElement) -> AXError {
        var point = point
        return AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &point)!)
    }

    private func log(_ text: String) {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/ClockCalendar.log")
        let line = Data("\(Date().formatted(.iso8601)) \(text)\n".utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
        } else {
            try? line.write(to: url)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = CalendarModel()
    private let mover = NotificationCenterMover()
    private var panel: CalendarPanel!
    private var slider: PanelSlider!
    private var clickShield: ClickShield!
    /// 다 나왔을 때의 자리
    private var restFrame = NSRect.zero
    /// 알림 센터의 원래 자리(손쉬운 사용 좌표)
    private var home = CGRect.zero
    private var monitors: [Any] = []
    private var timer: Timer?
    private var openedAt = Date.distantPast
    private var startTimer: DispatchSourceTimer?
    private var settleTimer: Timer?
    private var lastClockClick: TimeInterval = 0

    /// 달력이 떠 있는지. 사라지는 애니메이션 중에는 창이 보여도 false.
    private var isShown = false
    /// 달력을 누르면 알림 센터는 닫힐 수 있다. 그때도 달력은 남겨 둔다.
    private var pinned = false

    /// 알림 센터 내용과 화면 오른쪽 끝 사이 여백
    private let rightMargin: CGFloat = 16

    func applicationDidFinishLaunching(_ notification: Notification) {
        let view = FirstClickHostingView(rootView: CalendarView(model: model))
        view.sizingOptions = [] // 창 크기는 직접 움직인다
        panel = CalendarPanel(contentRect: NSRect(origin: .zero, size: CalendarView.baseSize),
                              styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = view
        slider = PanelSlider(panel: panel)
        slider.onStep = { [weak self] in
            guard let self, self.isShown, NotificationCenterWatcher.isOpen else { return }
            self.pushNotificationCenter()
        }
        model.onListChange = { [weak self] in
            guard let self else { return }
            self.slider.grow(to: CalendarView.height(for: self.model) - CalendarView.baseSize.height)
        }
        clickShield = ClickShield(panel: panel)
        panel.level = .popUpMenu
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        // 첫 클릭부터 빠르도록 미리 한 번 그려 둔다.
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        panel.displayIfNeeded()
        panel.orderOut(nil)
        panel.alphaValue = 1
        _ = NotificationCenterWatcher.isOpen
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown]
        if let m = NSEvent.addGlobalMonitorForEvents(matching: clicks, handler: { [weak self] in self?.clickedElsewhere($0) }) {
            monitors.append(m)
        }
        if let m = NSEvent.addLocalMonitorForEvents(matching: clicks, handler: { [weak self] in
            // 클릭을 가로챘다면 알림 센터가 그대로 열려 있으니 고정할 필요가 없다.
            if self?.clickShield.isActive != true { self?.pinned = true }
            return $0
        }) {
            monitors.append(m)
        }

        // 알림을 눌러 다른 앱으로 넘어가면 알림 센터도 닫힌다.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self, self.isShown, !self.pinned, Date().timeIntervalSince(self.openedAt) > 0.5 else { return }
                self.hide()
            }

        if !CommandLine.arguments.contains("--show") {
            NotificationCenterMover.askPermission()
            model.connectCalendar()
            mover.note("시작: 손쉬운 사용 \(AXIsProcessTrusted() ? "켜짐" : "꺼짐"), 캘린더 \(EKEventStore.authorizationStatus(for: .event) == .fullAccess ? "켜짐" : "꺼짐")")
        }
        if CommandLine.arguments.contains("--show"), let screen = NSScreen.screens.first {
            pinned = true
            place(on: screen)
            slider.slideIn()
        }
    }

    private func clickedElsewhere(_ event: NSEvent) {
        let point = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) }) else { return }
        let barHeight = max(screen.frame.maxY - screen.visibleFrame.maxY, NSStatusBar.system.thickness)
        let inBar = point.y >= screen.frame.maxY - barHeight
        let onClock = event.type == .leftMouseDown && inBar && point.x >= screen.frame.maxX - clockWidth()

        if onClock {
            // 움직이는 중에 연달아 누르면 알림 센터가 클릭을 건너뛰기도 해서, 횟수만 세면 상태가 뒤집힌다.
            // 천천히 누를 때는 하지 않는다. 배너만 남은 것을 열린 것으로 착각할 수 있다.
            settleTimer?.invalidate()
            if event.timestamp - lastClockClick < 0.8 {
                settleTimer = Timer.scheduledTimer(withTimeInterval: Tuning.settleDelay, repeats: false) { [weak self] _ in
                    self?.matchNotificationCenter(on: screen)
                }
            }
            lastClockClick = event.timestamp
        }

        if isShown {
            // 달력만 남아 있을 때 시계를 누르면 알림 센터가 새로 열린다.
            if onClock, pinned, !NotificationCenterWatcher.isOpen { return open(on: screen, clickedAt: event.timestamp) }
            // 알림 목록 안을 누르는 동안에는 알림 센터가 열려 있다. 그 밖을 누르면 닫힌다.
            // 창이 화면에 있는지만 보면 안 된다. 알림 배너도 같은 창을 쓴다.
            let inList = !inBar && point.x >= restFrame.minX - 8 && screen.frame.contains(restFrame.origin)
            if !inList || !NotificationCenterWatcher.isOpen { hide() }
        } else if onClock {
            open(on: screen, clickedAt: event.timestamp)
        }
    }

    private func matchNotificationCenter(on screen: NSScreen) {
        let isOpen = NotificationCenterWatcher.isOpen
        guard isOpen != isShown, !pinned else { return }
        mover.note("상태 맞춤: 알림 센터 \(isOpen ? "열림" : "닫힘")")
        if isOpen {
            open(on: screen, clickedAt: ProcessInfo.processInfo.systemUptime, delay: 0)
        } else {
            hide()
        }
    }

    /// 날짜까지 표시된 시계의 폭. 맨 오른쪽 여백을 더한다.
    private func clockWidth() -> CGFloat {
        let text = Date().formatted(.dateTime.month().day().weekday().hour().minute())
        return (text as NSString).size(withAttributes: [.font: NSFont.menuBarFont(ofSize: 0)]).width + 26
    }

    private func open(on screen: NSScreen, clickedAt: TimeInterval, delay: TimeInterval = Tuning.openDelay) {
        timer?.invalidate()
        startTimer?.cancel()
        pinned = false
        openedAt = Date()
        place(on: screen)
        mover.begin()

        // 손쉬운 사용 좌표는 주 화면 왼쪽 위가 원점
        let top = NSScreen.screens[0].frame.maxY
        home = CGRect(x: screen.frame.minX, y: top - screen.frame.maxY, width: screen.frame.width, height: screen.frame.height)
        // 알림 센터가 움직이기 시작하는 때에 맞춰 출발한다(녹화로 잰 값).
        // 일반 타이머는 10ms 넘게 밀릴 때가 있어서 정밀 타이머를 쓴다.
        func elapsed() -> TimeInterval { ProcessInfo.processInfo.systemUptime - clickedAt }
        let start = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        start.schedule(deadline: .now() + max(0, delay - elapsed()), leeway: .nanoseconds(0))
        start.setEventHandler { [weak self] in
            guard let self, self.isShown else { return }
            self.slider.slideIn()
            self.mover.note("달력 출발: 클릭 후 \(Int(elapsed() * 1000))ms")
        }
        start.resume()
        startTimer = start

        timer = Timer.scheduledTimer(withTimeInterval: 0.015, repeats: true) { [weak self] t in
            guard let self, self.isShown else { t.invalidate(); return }
            if NotificationCenterWatcher.isOpen {
                self.pushNotificationCenter()
            } else if Date().timeIntervalSince(self.openedAt) > 0.4 {
                // 닫혔거나, 처음부터 알림 센터가 열리는 클릭이 아니었다.
                if self.pinned { t.invalidate(); self.mover.restoreSoon() } else { self.hide() }
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) { mover.restoreAndWait() }

    private func pushNotificationCenter() {
        mover.keepDown(home: home, distance: slider.height + 8)
    }

    private func place(on screen: NSScreen) {
        model.reset()
        let size = CalendarView.baseSize
        restFrame = NSRect(x: screen.frame.maxX - rightMargin - size.width,
                           y: screen.visibleFrame.maxY - size.height - 8, width: size.width, height: size.height)
        slider.prepare(rest: restFrame, on: screen)
        isShown = true
        clickShield.start()
    }

    private func hide() {
        guard isShown else { return }
        isShown = false
        clickShield.stop()
        timer?.invalidate()
        startTimer?.cancel()
        mover.restoreSoon()
        DispatchQueue.main.asyncAfter(deadline: .now() + Tuning.closeDelay) { [weak self] in
            guard let self, !self.isShown else { return } // 그사이 다시 열렸다
            self.slider.slideOut()
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
