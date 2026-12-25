import SwiftUI
import Security

@MainActor protocol CredentialStore {
    func read() async throws -> Connection?
    func save(_ connection: Connection) throws
    func clear() throws
}

struct Vault: CredentialStore {
    private nonisolated static var record: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "local.trackerdesk.mac",
            kSecAttrAccount as String: "tracker"
        ]
    }

    func read() async throws -> Connection? {
        // Security may wait for a system prompt. Keep the menu and panels responsive.
        try await Task.detached(priority: .userInitiated) { try Self.readItem() }.value
    }

    private nonisolated static func readItem() throws -> Connection? {
        var query = record
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        let code = SecItemCopyMatching(query as CFDictionary, &item)
        if code == errSecItemNotFound { return nil }
        guard code == errSecSuccess, let bytes = item as? Data else {
            throw DeskError("Нет доступа к Связке ключей (\(code)).")
        }
        return try JSONDecoder().decode(Connection.self, from: bytes)
    }

    func save(_ connection: Connection) throws {
        try connection.validate()
        let fields = [kSecValueData as String: try JSONEncoder().encode(connection)]
        let code = SecItemUpdate(Self.record as CFDictionary, fields as CFDictionary)
        if code == errSecItemNotFound { return try insert(connection) }
        guard code == errSecSuccess else { throw DeskError("Не удалось сохранить в Связке ключей (\(code)).") }
    }

    func insert(_ connection: Connection) throws {
        try connection.validate()
        var item = Self.record
        item[kSecValueData as String] = try JSONEncoder().encode(connection)
        let code = SecItemAdd(item as CFDictionary, nil)
        if code == errSecDuplicateItem { throw DeskError("Подключение уже сохранено.") }
        guard code == errSecSuccess else { throw DeskError("Ошибка Связки ключей (\(code)).") }
    }

    func clear() throws {
        let code = SecItemDelete(Self.record as CFDictionary)
        guard code == errSecSuccess || code == errSecItemNotFound else { throw DeskError("Ошибка Связки ключей (\(code)).") }
    }
}

enum Field: String, CaseIterable, Codable {
    case key = "Ключ", title = "Заголовок", priority = "Приоритет", status = "Статус", deadline = "Срок"
    case assignee = "Исполнитель", type = "Тип", tags = "Теги", author = "Автор", estimate = "Оценка"
    case queue = "Очередь", updated = "Обновление"

    func value(_ issue: Issue) -> String? {
        switch self {
        case .key: return issue.key
        case .title: return issue.summary
        case .priority: return issue.priority?.display
        case .status: return issue.status?.display
        case .deadline: return issue.deadline.map { "До " + $0 }
        case .assignee: return issue.assignee?.display
        case .type: return issue.type?.display
        case .tags: return issue.tags?.joined(separator: ", ")
        case .author: return issue.createdBy?.display.map { "Автор · " + $0 }
        case .estimate: return issue.estimation
        case .queue: return issue.queue?.display
        case .updated: return issue.updatedAt.map { "Обн. " + $0.prefix(10) }
        }
    }
}

enum Tint: String, Codable, CaseIterable {
    case blue, amber, mint, lilac, rose, teal
    var color: Color {
        switch self {
        case .blue: return .blue
        case .amber: return .orange
        case .mint: return .green
        case .lilac: return .purple
        case .rose: return .pink
        case .teal: return .teal
        }
    }
}

struct Column: Codable, Identifiable, Equatable {
    var id = UUID()
    var group: UUID
    var name: String
    var source: String
    var queueKey: String?
    var tint: Tint = .blue
    var fields: Set<Field> = [.key, .title, .priority, .deadline]
    var limit = 50
    var interval = 0
    var width = 300.0
    var hidden = false
    var sizingKey: String { "\(id):\(width)" }

    func search() throws -> Search {
        try Search(source, queueKey: queueKey)
    }

    static func initial() -> [Column] {
        let group = UUID()
        func make(_ title: String, _ statuses: String, _ tint: Tint) -> Column {
            Column(group: group, name: title, source: "Assignee: me() Status: \(statuses) \"Sort by\": Updated DESC", tint: tint)
        }
        var attention = make("Требуют внимания", "return, needInfo", .amber)
        attention.fields.insert(.status)
        return [make("В работе", "inProgress", .blue), attention, make("Открытые", "open", .mint)]
    }
}

struct Preferences: Codable {
    static let intervals = [15, 30, 60, 120, 300, 600, 900, 1800, 3600]
    var owner: UUID?
    var interval = 60
    var opacity = 0.94
    var theme = "Системная"
    // Versions before 1.2 stored only the classic theme.
    private var glassStyle: Bool?
    var useGlass: Bool {
        get { glassStyle ?? true }
        set { glassStyle = newValue }
    }
    var floating = false
    var spaces = true
    var columns = Column.initial()

    mutating func validate() throws {
        guard Self.intervals.contains(interval), (0.1...1).contains(opacity),
              ["Системная", "Светлая", "Тёмная"].contains(theme),
              Set(columns.map(\.id)).count == columns.count else {
            throw DeskError("Недопустимые параметры панелей.")
        }
        guard columns.contains(where: { !$0.hidden }) else {
            throw DeskError("Оставьте хотя бы одну видимую колонку.")
        }
        for index in columns.indices {
            let col = columns[index]
            guard !col.name.trimmed.isEmpty, !col.fields.isDisjoint(with: [.title, .key]),
                  Tracker.limits.contains(col.limit), (250...600).contains(col.width),
                  col.interval == 0 || Self.intervals.contains(col.interval) else {
                throw DeskError("Недопустимые параметры колонки.")
            }
            columns[index].source = try Search.normalizedSource(col.source, queueKey: col.queueKey)
        }
    }
}

extension Snapshot {
    func issues(matching text: String) -> [Issue] {
        let matcher = IssueMatcher(text)
        return issues.filter { matcher.matches(key: $0.key, summary: $0.summary) }
    }
}

struct Feed {
    var snapshot: Snapshot?
    var unfiltered: Snapshot?
    var titles: [IssueTitle]?
    var loading = false
    var error: String?
    var lastAttempt: Date?
}

@MainActor final class Desk: ObservableObject {
    @Published private(set) var prefs = Preferences()
    @Published private(set) var feeds = [UUID: Feed]()
    @Published private(set) var searchTexts = [UUID: String]()
    @Published private(set) var connection: Connection?
    @Published private(set) var readingCredentials = false
    @Published private(set) var credentialError: String?
    @Published private(set) var recoveryNeeded = false
    @Published private(set) var cleanupNeeded = false
    @Published private(set) var accessExpired = false
    @Published private(set) var connecting = false
    @Published private(set) var testing = false
    @Published private(set) var previewMessage = ""
    @Published var warning: String?
    var layout: () -> Void = {}
    var edit: (Column?) -> Void = { _ in }
    var closeEditor: () -> Void = {}

    private var newSettings = false
    private let store: SettingsStore
    private let vault: any CredentialStore
    private let client: (Connection) -> Tracker
    private var jobs = [UUID: Task<Void, Never>]()
    private var verification: Task<Void, Never>?
    private var preview: Task<Void, Never>?

    var needsBinding: Bool {
        guard let connection else { return false }
        return prefs.owner != connection.scope
    }

    var canSearch: Bool {
        connection != nil && !recoveryNeeded && !needsBinding && !accessExpired
    }

    convenience init() {
        self.init(folder: URL.applicationSupportDirectory.appending(path: "TrackerDesk"),
                  vault: Vault(), client: { Tracker(connection: $0) })
    }

    init(folder: URL, vault: any CredentialStore, client: @escaping (Connection) -> Tracker) {
        store = SettingsStore(folder: folder)
        self.vault = vault
        self.client = client
        do {
            try store.prepare()
            retryCleanup()
            if let saved = try store.read() {
                prefs = saved
            } else {
                newSettings = true
            }
        } catch { recoveryNeeded = true }
    }

    func restoreConnection() async {
        guard !readingCredentials, !connecting, connection == nil else { return }
        readingCredentials = true
        credentialError = nil
        defer { readingCredentials = false }
        do {
            let saved = try await vault.read()
            bindDefaultColumns(to: saved)
            connection = saved
        } catch {
            credentialError = "Не удалось открыть сохранённое подключение. Повторите попытку и проверьте запрос macOS."
        }
    }

    private func bindDefaultColumns(to account: Connection?) {
        guard !recoveryNeeded else { return }
        let defaultSources = Set(Column.initial().map(\.source))
        guard newSettings || (account != nil && prefs.owner == nil &&
                              prefs.columns.allSatisfy { $0.queueKey == nil && defaultSources.contains($0.source) }) else { return }
        var next = prefs
        next.owner = account?.scope
        do {
            try store.write(next)
            newSettings = false
            prefs = next
        } catch { recoveryNeeded = true }
    }

    func retryCleanup() {
        do {
            try store.removeLegacyCache()
            cleanupNeeded = false
        } catch { cleanupNeeded = true }
    }

    func restoreDefaults() {
        guard recoveryNeeded, !readingCredentials, credentialError == nil else { return }
        do {
            try store.prepare()
            try store.backupIfPresent()
            var defaults = Preferences()
            defaults.owner = connection?.scope
            try store.write(defaults)
            recoveryNeeded = false
            newSettings = false
            prefs = defaults
            warning = nil
            retryCleanup()
            layout()
            refresh()
        } catch { warning = "Не удалось создать копию и восстановить настройки. Проверьте права на папку." }
    }

    func bindColumns(useDefaults: Bool) {
        guard let connection, !connecting, !recoveryNeeded, needsBinding else { return }
        do {
            var next = prefs
            if useDefaults { next.columns = Column.initial() }
            try store.backupIfPresent()
            next.owner = connection.scope
            try commit(next)
        } catch { warning = error.localizedDescription }
    }

    func cancelVerification() {
        verification?.cancel()
        verification = nil
        connecting = false
    }

    func connect(_ input: Connection, completion: @escaping (String) -> Void) {
        guard !readingCredentials, credentialError == nil else { return }
        cancelVerification()
        connecting = true
        verification = Task {
            var candidate = input
            do {
                let user = try await client(candidate).verify()
                try Task.checkCancellation()
                candidate.userID = user
                if let current = connection, current.userID == user,
                   current.org == candidate.org, current.cloud == candidate.cloud {
                    candidate.scope = current.scope
                } else {
                    candidate.scope = UUID()
                }
                try vault.save(candidate)
                switchConnection(to: candidate)
                completion("Подключено.")
            } catch {
                guard !Task.isCancelled else { return }
                if let current = connection, current.token == candidate.token,
                   current.org == candidate.org, current.cloud == candidate.cloud, error is AccessError {
                    expireAccess()
                }
                completion(error.localizedDescription)
            }
            connecting = false
            verification = nil
        }
    }

    func disconnect() throws {
        cancelVerification()
        try vault.clear()
        switchConnection(to: nil)
    }

    func eraseLocalData() throws {
        guard !readingCredentials else { throw DeskError("Дождитесь ответа Связки ключей.") }
        cancelVerification()
        try vault.clear()
        cancelLoads()
        closeEditor()
        connection = nil
        credentialError = nil
        accessExpired = false
        prefs = Preferences()
        do {
            try store.removeAppData()
        } catch {
            recoveryNeeded = true
            throw DeskError("Подключение удалено. Часть файлов осталась на Mac. Проверьте права на папку и повторите удаление.")
        }
    }

    private func switchConnection(to account: Connection?) {
        cancelLoads()
        closeEditor()
        bindDefaultColumns(to: account)
        connection = account
        warning = nil
        accessExpired = false
        retryCleanup()
        layout()
        refresh()
    }

    private func cancelLoads() {
        cancelPreview()
        for job in jobs.values { job.cancel() }
        jobs.removeAll()
        feeds.removeAll()
        searchTexts.removeAll()
    }

    private func expireAccess() {
        cancelLoads()
        accessExpired = true
    }

    func cancelPreview() {
        preview?.cancel()
        preview = nil
        testing = false
        previewMessage = ""
    }

    func availableQueues() async throws -> [TrackerQueue] {
        guard canSearch, let connection else {
            throw DeskError("Сначала настройте подключение и подтвердите колонки.")
        }
        do {
            let queues = try await client(connection).queues()
            guard canSearch, self.connection?.scope == connection.scope else { throw CancellationError() }
            return queues
        } catch AccessError.unauthorized {
            if !Task.isCancelled, self.connection?.scope == connection.scope,
               self.connection?.token == connection.token { expireAccess() }
            throw AccessError.unauthorized
        }
    }

    func checkQuery(_ column: Column) {
        cancelPreview()
        guard canSearch, let connection else {
            previewMessage = "Сначала настройте подключение и подтвердите колонки."
            return
        }
        testing = true
        preview = Task {
            do {
                let query = try column.search()
                let sample = try await client(connection).load(query, limit: 3)
                try Task.checkCancellation()
                let keys = sample.issues.map(\.key).joined(separator: ", ")
                previewMessage = "\(query.label) · \(sample.total ?? sample.issues.count) задач  " + keys
            } catch {
                guard !Task.isCancelled else { return }
                if let access = error as? AccessError {
                    if access == .unauthorized { expireAccess() }
                    else { deny(column, error: access) }
                }
                previewMessage = error.localizedDescription
            }
            testing = false
            preview = nil
        }
    }

    private func deny(_ column: Column, error: AccessError) {
        let normalized = try? Search.normalizedSource(column.source, queueKey: column.queueKey)
        for col in prefs.columns where col.source == normalized && col.queueKey == column.queueKey {
            jobs.removeValue(forKey: col.id)?.cancel()
            feeds[col.id] = Feed(error: error.localizedDescription, lastAttempt: Date())
        }
        cancelPreview()
    }

    private func commit(_ updated: Preferences) throws {
        guard !readingCredentials, credentialError == nil else { throw DeskError("Сначала проверьте доступ к Связке ключей.") }
        guard !recoveryNeeded else { throw DeskError("Сначала восстановите настройки.") }
        var next = updated
        try next.validate()
        do { try store.write(next) }
        catch { throw DeskError("Настройки не сохранены. Проверьте права на папку и место на диске.") }
        for col in prefs.columns {
            let updated = next.columns.first { $0.id == col.id }
            if col.group != updated?.group || col.source != updated?.source || col.queueKey != updated?.queueKey ||
                col.limit != updated?.limit || updated?.hidden == true {
                jobs.removeValue(forKey: col.id)?.cancel()
                feeds[col.id] = nil
            }
        }
        let groups = Set(next.columns.filter { !$0.hidden }.map(\.group))
        searchTexts = searchTexts.filter { groups.contains($0.key) }
        prefs = next
        warning = nil
        layout()
        refresh(dueOnly: true)
    }

    func change(_ update: (inout Preferences) -> Void) {
        var next = prefs
        update(&next)
        do { try commit(next) }
        catch { warning = error.localizedDescription }
    }

    func save(_ column: Column, creating: Bool) throws {
        var next = prefs
        var edited = column
        edited.name = edited.name.trimmed
        _ = try edited.search()
        if let index = next.columns.firstIndex(where: { $0.id == edited.id }) {
            guard !creating else { throw DeskError("Колонка уже существует.") }
            edited.hidden = next.columns[index].hidden
            next.columns[index] = edited
        } else {
            guard creating else { throw DeskError("Колонка удалена. Откройте редактор заново.") }
            next.columns.append(edited)
        }
        try commit(next)
    }

    func delete(_ id: UUID) throws {
        var next = prefs
        guard next.columns.count > 1, let index = next.columns.firstIndex(where: { $0.id == id }) else {
            throw DeskError("Эту колонку нельзя удалить.")
        }
        next.columns.remove(at: index)
        if next.columns.allSatisfy(\.hidden) { next.columns[0].hidden = false }
        try commit(next)
    }

    func search(_ text: String, in group: UUID) {
        let previous = searchTexts[group] ?? ""
        searchTexts[group] = text
        guard text.trimmed != previous.trimmed, canSearch else { return }
        for col in prefs.columns where col.group == group && !col.hidden {
            jobs.removeValue(forKey: col.id)?.cancel()
            var feed = feeds[col.id] ?? Feed()
            if previous.trimmed.isEmpty { feed.unfiltered = feed.snapshot }
            if text.trimmed.isEmpty {
                feeds[col.id] = Feed(snapshot: feed.unfiltered, lastAttempt: feed.unfiltered?.time)
                refresh(col.id, dueOnly: true)
                continue
            }
            feed.snapshot = nil
            feed.error = nil
            feed.loading = false
            if let original = feed.unfiltered, !original.hasNext, original.total == nil || original.total == original.issues.count {
                let matches = original.issues(matching: text)
                feed.snapshot = Snapshot(issues: matches, total: matches.count, time: original.time,
                                         searchedCount: original.issues.count)
                feeds[col.id] = feed
            } else {
                feeds[col.id] = feed
                load(col, request: .refresh(pages: 1), debounce: true)
            }
        }
    }

    func loadMore(_ id: UUID, after page: Int) {
        guard let col = prefs.columns.first(where: { $0.id == id && !$0.hidden }),
              let snapshot = feeds[id]?.snapshot, snapshot.loadedPages == page, snapshot.hasNext,
              jobs[id] == nil else { return }
        load(col, request: .more(snapshot))
    }

    func refresh(_ id: UUID? = nil, group: UUID? = nil, dueOnly: Bool = false) {
        guard canSearch else { return }
        for col in prefs.columns where !col.hidden && (id == nil || id == col.id) && jobs[col.id] == nil {
            if let group, col.group != group { continue }
            let interval = col.interval == 0 ? prefs.interval : col.interval
            if dueOnly, let last = feeds[col.id]?.lastAttempt, Date().timeIntervalSince(last) < Double(interval) { continue }
            feeds[col.id]?.unfiltered = nil
            load(col, request: .refresh(pages: feeds[col.id]?.snapshot?.loadedPages ?? 1))
        }
    }

    private func load(_ col: Column, request: IssueLoad, debounce: Bool = false) {
        guard canSearch, let connection else { return }
        let text = searchTexts[col.group]?.trimmed ?? ""
        let id = col.id
        let cachedTitles: [IssueTitle]?
        switch request {
        case .more: cachedTitles = feeds[id]?.titles
        case .refresh: cachedTitles = debounce ? feeds[id]?.titles : nil
        }
        feeds[id, default: Feed()].loading = true
        feeds[id]?.lastAttempt = Date()
        jobs[id] = Task {
            do {
                if debounce { try await Task.sleep(for: .milliseconds(350)) }
                let api = client(connection)
                let result: Snapshot
                if text.isEmpty {
                    result = try await api.load(col.search(), limit: col.limit, request: request)
                } else {
                    let titles: [IssueTitle]
                    if let cachedTitles {
                        titles = cachedTitles
                    } else {
                        titles = try await api.searchTitles(col.search())
                        try Task.checkCancellation()
                    }
                    result = try await api.matchingCards(titles, text: text, limit: col.limit, request: request)
                    try Task.checkCancellation()
                    feeds[id]?.titles = titles
                }
                try Task.checkCancellation()
                feeds[id]?.snapshot = result
                feeds[id]?.error = nil
            } catch {
                if Task.isCancelled { return }
                if let access = error as? AccessError {
                    if access == .unauthorized { expireAccess() }
                    else { deny(col, error: access) }
                    return
                }
                feeds[id]?.error = error.localizedDescription
            }
            feeds[id]?.loading = false
            feeds[id]?.lastAttempt = Date()
            jobs[id] = nil
        }
    }
}
