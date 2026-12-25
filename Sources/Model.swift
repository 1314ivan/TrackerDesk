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
            throw DeskError("Нет доступа к Связке ключей (\(code)).", diagnostic: .keychain(code))
        }
        return try JSONDecoder().decode(Connection.self, from: bytes)
    }

    func save(_ connection: Connection) throws {
        try connection.validate()
        let fields = [kSecValueData as String: try JSONEncoder().encode(connection)]
        let code = SecItemUpdate(Self.record as CFDictionary, fields as CFDictionary)
        if code == errSecItemNotFound { return try insert(connection) }
        guard code == errSecSuccess else {
            throw DeskError("Не удалось сохранить в Связке ключей (\(code)).", diagnostic: .keychain(code))
        }
    }

    func insert(_ connection: Connection) throws {
        try connection.validate()
        var item = Self.record
        item[kSecValueData as String] = try JSONEncoder().encode(connection)
        let code = SecItemAdd(item as CFDictionary, nil)
        if code == errSecDuplicateItem { throw DeskError("Подключение уже сохранено.", diagnostic: .keychain(code)) }
        guard code == errSecSuccess else { throw DeskError("Ошибка Связки ключей (\(code)).", diagnostic: .keychain(code)) }
    }

    func clear() throws {
        let code = SecItemDelete(Self.record as CFDictionary)
        guard code == errSecSuccess || code == errSecItemNotFound else {
            throw DeskError("Ошибка Связки ключей (\(code)).", diagnostic: .keychain(code))
        }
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
    var boardColumnID: Int?
    var unavailable: Bool?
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
    var rows: [PanelRow]?
    var issueActions: [IssueAction]?
    var actionProjects: [ActionProject]?

    mutating func validate() throws {
        try validateActions()
        guard Self.intervals.contains(interval), (0.1...1).contains(opacity),
              ["Системная", "Светлая", "Тёмная"].contains(theme),
              Set(columns.map(\.id)).count == columns.count else {
            throw DeskError("Недопустимые параметры панелей.")
        }
        guard columns.contains(where: { !$0.hidden }) else {
            throw DeskError("Оставьте хотя бы одну видимую колонку.")
        }
        if let rows {
            guard Set(rows.map(\.id)).count == rows.count,
                  rows.allSatisfy({ !$0.name.trimmed.isEmpty && ($0.height.map { (130...2400).contains($0) } ?? true) }) else {
                throw DeskError("Проверьте параметры групп.")
            }
            let ordered = orderedRows
            var boardIDs = [UUID: Set<Int>]()
            for row in ordered {
                if let boardID = row.boardID, !boardIDs[row.window, default: []].insert(boardID).inserted {
                    throw DeskError("Эта доска уже есть в выбранном окне.")
                }
            }
            self.rows = ordered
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
    let eventLog = EventLog()
    var showLog: () -> Void = {}
    @Published private(set) var testing = false
    @Published private(set) var previewMessage = ""
    @Published private(set) var boardNotices = [UUID: String]()
    @Published var warning: String?
    var layout: () -> Void = {}
    var edit: (Column?) -> Void = { _ in }
    var editBoard: (_ anchor: UUID?, _ existing: PanelRow?) -> Void = { _, _ in }
    var createRow: (UUID?) -> Void = { _ in }
    var closeEditor: () -> Void = {}

    private var newSettings = false
    private let store: SettingsStore
    private let vault: any CredentialStore
    private let client: (Connection) -> Tracker
    private var jobs = [UUID: Task<Void, Never>]()
    private var boardJobs = [Int: Task<Void, Never>]()
    private var boardChecks = [Int: Date]()
    private var blockedBoards = Set<Int>()
    private var requestedRows = Set<UUID>()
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
        eventLog.record(.app, "Запуск TrackerDesk")
        do {
            try store.prepare()
            retryCleanup()
            if let saved = try store.read() {
                prefs = saved
            } else {
                newSettings = true
            }
        } catch {
            recoveryNeeded = true
            eventLog.record(.app, "Не удалось прочитать настройки", error: error)
        }
    }

    func restoreConnection() async {
        guard !readingCredentials, !connecting, connection == nil else { return }
        readingCredentials = true
        credentialError = nil
        eventLog.record(.connection, "Чтение подключения из Связки ключей")
        defer { readingCredentials = false }
        do {
            let saved = try await vault.read()
            eventLog.record(.connection, saved == nil ? "Сохранённого подключения нет" : "Подключение прочитано")
            bindDefaultColumns(to: saved)
            connection = saved
            logLoadingBlock()
        } catch {
            eventLog.record(.connection, "Не удалось прочитать подключение", error: error)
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
        } catch {
            recoveryNeeded = true
            eventLog.record(.app, "Не удалось сохранить начальные настройки", error: error)
        }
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
            if useDefaults { next.columns = Column.initial(); next.rows = nil }
            try store.backupIfPresent()
            next.owner = connection.scope
            try commit(next)
            eventLog.record(.connection, useDefaults ? "Выбраны стандартные колонки" : "Подтверждены сохранённые колонки")
        } catch {
            eventLog.record(.connection, "Не удалось привязать колонки", error: error)
            warning = error.localizedDescription
        }
    }

    private func logLoadingBlock() {
        if recoveryNeeded { eventLog.record(.connection, "Загрузка приостановлена до восстановления настроек") }
        else if needsBinding { eventLog.record(.connection, "Загрузка приостановлена до подтверждения колонок") }
    }

    func settingsClosed() {
        if connecting { eventLog.record(.connection, "Окно настроек закрыто до завершения проверки") }
        cancelVerification()
    }

    private func cancelVerification() {
        if connecting { eventLog.record(.connection, "Проверка отменена. Подключение не сохранено") }
        verification?.cancel()
        verification = nil
        connecting = false
    }

    func connect(_ input: Connection, completion: @escaping (String) -> Void) {
        guard !readingCredentials, credentialError == nil else { return }
        cancelVerification()
        connecting = true
        eventLog.verification(input, current: connection)
        verification = Task {
            var candidate = input
            var verified = false
            do {
                let user = try await client(candidate).verify()
                try Task.checkCancellation()
                verified = true
                eventLog.record(.connection, "Проверка профиля · HTTP 200. Сохранение в Связке ключей")
                candidate.userID = user
                if let current = connection, current.userID == user,
                   current.org == candidate.org, current.cloud == candidate.cloud {
                    candidate.scope = current.scope
                } else {
                    candidate.scope = UUID()
                }
                try vault.save(candidate)
                eventLog.record(.connection, "Подключение сохранено")
                switchConnection(to: candidate)
                logLoadingBlock()
                completion("Подключено.")
            } catch {
                guard !Task.isCancelled else { return }
                eventLog.record(.connection, verified ? "Сбой записи в Связку ключей" : "Проверка профиля не пройдена", error: error)
                eventLog.record(.connection, "Подключение не сохранено")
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
        do { try vault.clear() }
        catch {
            eventLog.record(.connection, "Не удалось отключить аккаунт", error: error)
            throw error
        }
        switchConnection(to: nil)
        eventLog.record(.connection, "Аккаунт отключён. Подключение удалено")
    }

    func eraseLocalData() throws {
        guard !readingCredentials else { throw DeskError("Дождитесь ответа Связки ключей.") }
        cancelVerification()
        try vault.clear()
        eventLog.clear()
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
        for job in boardJobs.values { job.cancel() }
        boardJobs.removeAll()
        boardChecks.removeAll()
        boardNotices.removeAll()
        blockedBoards.removeAll()
        requestedRows.removeAll()
        for job in jobs.values { job.cancel() }
        jobs.removeAll()
        feeds.removeAll()
        searchTexts.removeAll()
    }

    private func expireAccess() {
        cancelLoads()
        accessExpired = true
        eventLog.record(.connection, "Доступ приостановлен. Задачи скрыты")
    }

    func cancelPreview() {
        preview?.cancel()
        preview = nil
        testing = false
        previewMessage = ""
    }

    func availableQueues() async throws -> [TrackerQueue] {
        try await catalog { try await $0.queues() }
    }

    func catalog<T>(_ load: (Tracker) async throws -> T) async throws -> T {
        guard canSearch, let connection else {
            throw DeskError("Сначала настройте подключение и подтвердите колонки.")
        }
        do {
            let values = try await load(client(connection))
            try Task.checkCancellation()
            guard canSearch, self.connection?.scope == connection.scope else { throw CancellationError() }
            return values
        } catch AccessError.unauthorized {
            if !Task.isCancelled, self.connection?.scope == connection.scope,
               self.connection?.token == connection.token {
                eventLog.record(.connection, "Загрузка справочника", error: AccessError.unauthorized)
                expireAccess()
            }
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
        eventLog.record(.columns, "«Проверить запрос»")
        preview = Task {
            do {
                let query = try column.search()
                let sample = try await client(connection).load(query, limit: 3)
                try Task.checkCancellation()
                eventLog.record(.columns, "Запрос проверен")
                let keys = sample.issues.map(\.key).joined(separator: ", ")
                previewMessage = "\(query.label) · \(sample.total ?? sample.issues.count) задач  " + keys
            } catch {
                guard !Task.isCancelled else { return }
                eventLog.record(.columns, "Не удалось проверить запрос", error: error)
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

    func commit(_ updated: Preferences, refreshAfterCommit: Bool = true) throws {
        guard !readingCredentials, credentialError == nil else { throw DeskError("Сначала проверьте доступ к Связке ключей.") }
        guard !recoveryNeeded else { throw DeskError("Сначала восстановите настройки.") }
        var next = updated
        try next.validate()
        do { try store.write(next) }
        catch {
            eventLog.record(.app, "Не удалось записать настройки на диск", error: error)
            throw DeskError("Настройки не сохранены. Проверьте права на папку и место на диске.")
        }
        for col in prefs.columns {
            let updated = next.columns.first { $0.id == col.id }
            if col.group != updated?.group || prefs.window(for: col.group) != next.window(for: col.group) ||
                col.source != updated?.source || col.queueKey != updated?.queueKey ||
                col.limit != updated?.limit || updated?.hidden == true || col.unavailable != updated?.unavailable {
                jobs.removeValue(forKey: col.id)?.cancel()
                feeds[col.id] = nil
            }
        }
        let groups = Set(next.columns.filter { !$0.hidden }.map { next.window(for: $0.group) })
        searchTexts = searchTexts.filter { groups.contains($0.key) }
        let currentRows = next.orderedRows
        let boardIDs = Set(currentRows.compactMap(\.boardID))
        for id in Array(boardJobs.keys) where !boardIDs.contains(id) {
            boardJobs.removeValue(forKey: id)?.cancel()
        }
        boardChecks = boardChecks.filter { boardIDs.contains($0.key) }
        blockedBoards.formIntersection(boardIDs)
        requestedRows.formIntersection(currentRows.map(\.id))
        boardNotices = boardNotices.filter { id, _ in currentRows.contains { $0.id == id } }
        prefs = next
        warning = nil
        layout()
        if refreshAfterCommit { refresh(dueOnly: true) }
    }

    func change(_ update: (inout Preferences) -> Void) {
        var next = prefs
        update(&next)
        do {
            try commit(next)
            eventLog.record(.panels, "Настройки панелей сохранены")
        } catch {
            eventLog.record(.panels, "Изменения не применены", error: error)
            warning = error.localizedDescription
        }
    }

    func save(_ column: Column, creating: Bool, newRow: String? = nil,
              placement: RowPlacement = RowPlacement(anchor: nil)) throws {
        var next = prefs
        var edited = column
        edited.name = edited.name.trimmed
        _ = try edited.search()
        if let newRow {
            let id = edited.group
            try next.insert(PanelRow(id: id, window: id, name: newRow.trimmed), at: placement)
        }
        if let index = next.columns.firstIndex(where: { $0.id == edited.id }) {
            guard !creating else { throw DeskError("Колонка уже существует.") }
            let current = next.columns[index]
            edited.hidden = current.hidden
            if current.boardColumnID != nil {
                edited.source = current.source
                edited.unavailable = current.unavailable
                if next.mirrorsBoard(current.group) { edited.name = current.name }
            }
            next.columns[index] = edited
        } else {
            guard creating else { throw DeskError("Колонка удалена. Откройте редактор заново.") }
            next.columns.append(edited)
        }
        try commit(next)
        eventLog.record(.columns, creating ? "Колонка добавлена" : "Колонка изменена")
    }

    func delete(_ id: UUID) throws {
        var next = prefs
        guard next.columns.count > 1, let index = next.columns.firstIndex(where: { $0.id == id }) else {
            throw DeskError("Эту колонку нельзя удалить.")
        }
        guard !next.mirrorsBoard(next.columns[index].group) else {
            throw DeskError("Для удаления колонки выберите режим «Свой набор».")
        }
        next.columns.remove(at: index)
        if next.columns.allSatisfy(\.hidden) { next.columns[0].hidden = false }
        try commit(next)
        eventLog.record(.columns, "Колонка удалена")
    }

    func search(_ text: String, in group: UUID) {
        let previous = searchTexts[group] ?? ""
        searchTexts[group] = text
        guard text.trimmed != previous.trimmed, canSearch else { return }
        if text.trimmed.isEmpty {
            eventLog.record(.search, "Поиск очищен")
        } else if previous.trimmed.isEmpty {
            eventLog.record(.search, "Поиск по колонкам панели")
        }
        var loading = false
        for col in prefs.columns where prefs.window(for: col.group) == group && !col.hidden && col.unavailable != true {
            if let board = prefs.boardID(for: col.group), blockedBoards.contains(board) { continue }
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
                loading = true
                load(col, request: .refresh(pages: 1), debounce: true)
            }
        }
        if !loading && !text.trimmed.isEmpty { eventLog.record(.search, "Поиск по загруженным задачам завершён") }
    }

    func loadMore(_ id: UUID, after page: Int) {
        guard let col = prefs.columns.first(where: { $0.id == id && !$0.hidden }),
              let snapshot = feeds[id]?.snapshot, snapshot.loadedPages == page, snapshot.hasNext,
              jobs[id] == nil else { return }
        eventLog.record(.columns, "Загрузка следующей страницы")
        load(col, request: .more(snapshot))
    }

    private static let boardCheckInterval: TimeInterval = 5 * 60

    func boardSaved(_ boardID: Int, rowID: UUID) {
        eventLog.record(.boards, "Группа из доски сохранена")
        boardJobs.removeValue(forKey: boardID)?.cancel()
        requestedRows.subtract(prefs.orderedRows.filter { $0.boardID == boardID }.map(\.id))
        boardChecks[boardID] = Date()
        boardNotices[rowID] = nil
        blockedBoards.remove(boardID)
        refresh(dueOnly: true)
    }

    private func checkBoard(_ boardID: Int, dueOnly: Bool, now: Date) {
        guard boardJobs[boardID] == nil else { return }
        if dueOnly, let last = boardChecks[boardID],
           now.timeIntervalSince(last) < Self.boardCheckInterval { return }
        boardChecks[boardID] = now
        boardJobs[boardID] = Task {
            do {
                let items = try await catalog { try await $0.boardColumns(boardID) }
                try Task.checkCancellation()
                let available = items.filter { !$0.statuses.isEmpty }
                let rows = prefs.orderedRows.filter { $0.boardID == boardID }
                var next = prefs
                for row in rows { try next.applyBoard(available, to: row.id) }
                if next.rows != prefs.rows || next.columns != prefs.columns {
                    try commit(next, refreshAfterCommit: false)
                    eventLog.record(.boards, "Изменения доски применены")
                }
                blockedBoards.remove(boardID)
                let ids = Set(available.map(\.id))
                for row in prefs.orderedRows where row.boardID == boardID {
                    let missing = row.members(prefs).filter { $0.unavailable == true }
                    let added = ids.subtracting(row.knownColumnIDs ?? Array(ids))
                    if !missing.isEmpty {
                        boardNotices[row.id] = "Недоступны · \(missing.count)"
                    } else if !added.isEmpty {
                        boardNotices[row.id] = "Новые · \(added.count)"
                    } else {
                        boardNotices[row.id] = nil
                    }
                }
            } catch {
                guard !Task.isCancelled, canSearch else { return }
                eventLog.record(.boards, "Не удалось обновить доску", error: error)
                let denied = error as? AccessError == .forbidden
                if denied { blockedBoards.insert(boardID) }
                for row in prefs.orderedRows where row.boardID == boardID {
                    boardNotices[row.id] = denied ? "Нет доступа" : "Сбой синхронизации"
                    if denied {
                        for column in row.members(prefs) {
                            jobs.removeValue(forKey: column.id)?.cancel()
                            feeds[column.id] = Feed(error: error.localizedDescription)
                        }
                    }
                }
            }
            boardJobs[boardID] = nil
            refreshTasks(boardID: boardID, dueOnly: true)
            requestedRows.subtract(prefs.orderedRows.filter { $0.boardID == boardID }.map(\.id))
        }
    }

    func refresh(_ id: UUID? = nil, group: UUID? = nil, dueOnly: Bool = false, now: Date = Date()) {
        guard canSearch else { return }
        if !dueOnly && id == nil {
            eventLog.record(.panels, group == nil ? "Обновление всех панелей" : "Обновление панели")
        }
        if id == nil {
            let targets = prefs.orderedRows.filter { group == nil || $0.window == group }
            if !dueOnly {
                requestedRows.formUnion(targets.filter { $0.boardID != nil }.map(\.id))
            }
            for boardID in Set(targets.compactMap(\.boardID)) {
                checkBoard(boardID, dueOnly: dueOnly, now: now)
            }
        }
        refreshTasks(id, group: group, dueOnly: dueOnly)
    }

    private func refreshTasks(_ id: UUID? = nil, group: UUID? = nil, boardID: Int? = nil, dueOnly: Bool) {
        guard canSearch else { return }
        for col in prefs.columns where !col.hidden && col.unavailable != true && (id == nil || id == col.id) && jobs[col.id] == nil {
            if let group, prefs.window(for: col.group) != group { continue }
            let board = prefs.boardID(for: col.group)
            if let boardID, board != boardID { continue }
            if let board, boardJobs[board] != nil || blockedBoards.contains(board) { continue }
            let interval = col.interval == 0 ? prefs.interval : col.interval
            if dueOnly, !requestedRows.contains(col.group), let last = feeds[col.id]?.lastAttempt, Date().timeIntervalSince(last) < Double(interval) { continue }
            feeds[col.id]?.unfiltered = nil
            load(col, request: .refresh(pages: feeds[col.id]?.snapshot?.loadedPages ?? 1))
        }
    }


    private func load(_ col: Column, request: IssueLoad, debounce: Bool = false) {
        guard canSearch, let connection else { return }
        guard col.unavailable != true else { return }
        if let board = prefs.boardID(for: col.group), blockedBoards.contains(board) { return }
        let text = searchTexts[prefs.window(for: col.group)]?.trimmed ?? ""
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
                if jobs.count == 1 && boardJobs.isEmpty && feeds.values.allSatisfy({ $0.error == nil }) {
                    if text.isEmpty { eventLog.record(.columns, "Задачи загружены") }
                    else { eventLog.record(.search, "Поиск завершён") }
                }
            } catch {
                if Task.isCancelled { return }
                eventLog.record(text.isEmpty ? .columns : .search, text.isEmpty ? "Не удалось загрузить задачи" : "Ошибка поиска", error: error)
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
