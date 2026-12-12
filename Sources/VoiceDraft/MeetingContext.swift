import AppKit
import Combine
import CryptoKit
@preconcurrency import EventKit
import UserNotifications

struct MeetingReminder: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let start: Date
    let joinURL: URL?

    var notificationID: String {
        "VoiceDraft.Meeting." + SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    func reminderDate(after now: Date) -> Date? {
        let date = start.addingTimeInterval(-300)
        return date.timeIntervalSince(now) >= 1 ? date : nil
    }
    static func joinURL(in values: [String]) -> URL? {
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        for value in values {
            let direct = URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines))
            let links = detector?.matches(in: value, range: NSRange(value.startIndex..., in: value)).compactMap(\.url) ?? []
            for url in [direct].compactMap({ $0 }) + links {
                guard let scheme = url.scheme?.lowercased(), ["https", "http", "zoommtg", "msteams", "webex"].contains(scheme),
                      url.host?.isEmpty == false, url.user == nil, url.password == nil else { continue }
                return url
            }
        }
        return nil
    }
    static func appHint(bundleID: String) -> String? {
        let names = ["us.zoom.xos": "Zoom", "com.microsoft.teams": "Microsoft Teams",
                     "com.microsoft.teams2": "Microsoft Teams", "com.cisco.webexmeetingsapp": "Webex",
                     "cisco-systems.spark": "Webex"]
        return names[bundleID.lowercased()].map { "\($0) 실행 감지 · 회의 참여 여부는 확인하지 않았습니다" }
    }
}

/// EventKit objects remain on this actor; only immutable meeting descriptors cross into the UI.
private actor MeetingCalendarReader {
    private var store: EKEventStore?
    func request() async throws -> Bool {
        let store = store ?? EKEventStore()
        self.store = store
        return try await withCheckedThrowingContinuation { continuation in
            store.requestFullAccessToEvents { granted, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: granted) }
            }
        }
    }
    func meetings(after now: Date) throws -> [MeetingReminder] {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else {
            throw MeetingError.calendarDenied
        }
        let store = store ?? EKEventStore()
        self.store = store
        let end = now.addingTimeInterval(86400)
        let predicate = store.predicateForEvents(withStart: now, end: end, calendars: nil)
        var ids = Set<String>()
        return store.events(matching: predicate).compactMap { event in
            guard !event.isAllDay, event.status != .canceled, let start = event.startDate,
                  start >= now, start <= end,
                  let url = MeetingReminder.joinURL(in: [event.url?.absoluteString, event.location, event.notes].compactMap({ $0 })) else { return nil }
            let id = event.calendarItemIdentifier + ":" + String(start.timeIntervalSince1970)
            guard ids.insert(id).inserted else { return nil }
            return MeetingReminder(id: id, title: event.title?.isEmpty == false ? event.title : "회의", start: start, joinURL: url)
        }.sorted { $0.start == $1.start ? $0.id < $1.id : $0.start < $1.start }
    }
}

private enum MeetingError: LocalizedError {
    case calendarDenied, calendarConfiguration, notificationsDenied
    var errorDescription: String? {
        switch self {
        case .calendarDenied: "캘린더 전체 접근이 허용되지 않았습니다. 시스템 설정의 개인정보 보호 및 보안에서 허용해 주세요."
        case .calendarConfiguration: "앱의 캘린더 권한 설정이 누락되어 접근을 요청할 수 없습니다."
        case .notificationsDenied: "회의 알림 권한이 없습니다. 시스템 설정의 알림에서 VoiceDraft를 허용해 주세요."
        }
    }
}

@MainActor final class MeetingContext: ObservableObject {
    @Published private(set) var upcoming: [MeetingReminder] = []
    @Published private(set) var candidateApp: String?
    @Published private(set) var errorMessage: String?
    @Published var enabled: Bool {
        didSet {
            guard enabled != oldValue else { return }
            if !fixture { UserDefaults.standard.set(enabled, forKey: Self.enabledKey) }
            configure()
            if enabled, started, !fixture { Task { await requestNotifications() } }
        }
    }
    private static let enabledKey = "VoiceDraft.meetingHintsEnabled"
    private static let calendarKey = "VoiceDraft.meetingCalendarApproved"
    private let fixture: Bool
    private let calendar = MeetingCalendarReader()
    private var calendarApproved: Bool
    private var started = false
    private var requestingCalendar = false
    private var refreshing = false
    private var generation = 0
    private var workspaceObservers: [NSObjectProtocol] = []
    private var calendarObserver: NSObjectProtocol?
    private var polling: Task<Void, Never>?
    private var pendingIDs = Set<String>()

    init(fixture: Bool = false) {
        self.fixture = fixture
        enabled = fixture ? false : UserDefaults.standard.bool(forKey: Self.enabledKey)
        calendarApproved = fixture ? false : UserDefaults.standard.bool(forKey: Self.calendarKey)
    }
    func start() {
        guard !started else { return }
        started = true
        configure() // Existing opt-in can resume; start never requests a permission.
    }
    func shutdown() {
        started = false
        configure()
    }
    private func configure() {
        let wasActive = !workspaceObservers.isEmpty || !pendingIDs.isEmpty
        generation += 1
        polling?.cancel(); polling = nil
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        workspaceObservers = []
        if let calendarObserver { NotificationCenter.default.removeObserver(calendarObserver) }
        calendarObserver = nil
        guard !fixture else { upcoming = []; candidateApp = nil; return }
        guard started, enabled else {
            upcoming = []; candidateApp = nil
            if wasActive { removeReminders() }
            return
        }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didActivateApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            workspaceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.updateCandidate() }
            })
        }
        calendarObserver = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: nil, queue: nil) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.refresh() }
        }
        updateCandidate()
        Task { await refresh() }
        polling = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                guard let self, self.started, self.enabled else { return }
                await self.refresh()
            }
        }
    }
    private func updateCandidate() {
        guard !fixture, started, enabled else { candidateApp = nil; return }
        let workspace = NSWorkspace.shared
        let front = workspace.frontmostApplication?.bundleIdentifier.flatMap(MeetingReminder.appHint(bundleID:))
        candidateApp = front ?? workspace.runningApplications.compactMap { $0.bundleIdentifier.flatMap(MeetingReminder.appHint(bundleID:)) }.first
    }
    func requestCalendar() async {
        guard !fixture, !requestingCalendar else { return }
        requestingCalendar = true
        defer { requestingCalendar = false }
        errorMessage = nil
        do {
            try Task.checkCancellation()
            guard Bundle.main.object(forInfoDictionaryKey: "NSCalendarsFullAccessUsageDescription") != nil else { throw MeetingError.calendarConfiguration }
            guard try await calendar.request() else { throw MeetingError.calendarDenied }
            try Task.checkCancellation()
            calendarApproved = true
            UserDefaults.standard.set(true, forKey: Self.calendarKey)
            await refresh()
        } catch { errorMessage = error.localizedDescription }
    }
    /// Call from an explicit permission button. Enabling while started also invokes this method.
    func requestNotifications() async {
        guard !fixture, enabled else { return }
        let revision = generation
        do {
            let center = UNUserNotificationCenter.current()
            guard try await center.requestAuthorization(options: [.alert, .sound]) else { throw MeetingError.notificationsDenied }
            guard enabled, started, revision == generation else { return }
            await scheduleReminders()
        } catch { errorMessage = error.localizedDescription }
    }
    func refresh() async {
        guard !fixture, started, enabled, !refreshing else { return }
        updateCandidate()
        guard calendarApproved else { upcoming = []; return }
        refreshing = true
        let revision = generation
        defer { refreshing = false }
        do {
            try Task.checkCancellation()
            let meetings = try await calendar.meetings(after: Date())
            try Task.checkCancellation()
            guard started, enabled, revision == generation else { return }
            upcoming = meetings
            errorMessage = nil
            await scheduleReminders()
        } catch {
            guard revision == generation else { return }
            upcoming = []; errorMessage = error.localizedDescription
            removeReminders()
        }
    }
    private func scheduleReminders() async {
        guard !fixture, started, enabled else { return }
        let revision = generation
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard started, enabled, revision == generation else { return }
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
            if settings.authorizationStatus == .denied { errorMessage = MeetingError.notificationsDenied.localizedDescription }
            return
        }
        let now = Date()
        let planned = upcoming.filter { $0.reminderDate(after: now) != nil }.prefix(60)
        let wanted = Set(planned.map(\.notificationID))
        let old = await center.pendingNotificationRequests().filter { $0.identifier.hasPrefix("VoiceDraft.Meeting.") }
        guard started, enabled, revision == generation else { return }
        center.removePendingNotificationRequests(withIdentifiers: old.map(\.identifier).filter { !wanted.contains($0) })
        pendingIDs = wanted
        for meeting in planned {
            guard let date = meeting.reminderDate(after: Date()), started, enabled, revision == generation else { continue }
            let content = UNMutableNotificationContent()
            content.title = "5분 뒤 회의가 시작됩니다"
            content.body = meeting.title
            content.sound = .default
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, date.timeIntervalSinceNow), repeats: false)
            let request = UNNotificationRequest(identifier: meeting.notificationID, content: content, trigger: trigger)
            do { try await center.add(request) } catch { errorMessage = error.localizedDescription }
            if !started || !enabled || revision != generation {
                center.removePendingNotificationRequests(withIdentifiers: [meeting.notificationID])
            }
        }
    }
    private func removeReminders() {
        guard !fixture else { return }
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: Array(pendingIDs))
        pendingIDs = []
        let revision = generation
        Task { @MainActor [weak self] in
            let old = await center.pendingNotificationRequests()
            guard let self, self.generation == revision, !self.started || !self.enabled else { return }
            center.removePendingNotificationRequests(withIdentifiers: old.map(\.identifier).filter { $0.hasPrefix("VoiceDraft.Meeting.") })
        }
    }
}
