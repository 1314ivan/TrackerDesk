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
    var tint: Tint = .blue
    var fields: Set<Field> = [.key, .title, .priority, .deadline]
    var limit = 50
    var interval = 0
    var width = 300.0
    var hidden = false
    var sizingKey: String { "\(id):\(width)" }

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
            columns[index].source = try Search.normalizedSource(col.source)
        }
    }
}

extension Snapshot {
    func issues(matching text: String) -> [Issue] {
        let terms = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return issues }
        return issues.filter { issue in
            terms.allSatisfy { term in
                issue.key.localizedStandardContains(term) || issue.summary.localizedStandardContains(term)
            }
        }
    }
}

struct Feed {
    var snapshot: Snapshot?
    var loading = false
    var error: String?
    var lastAttempt: Date?
}

@MainActor final class Desk: ObservableObject {
    @Published private(set) var prefs = Preferences()
    @Published private(set) var feeds = [UUID: Feed]()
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
                              prefs.columns.allSatisfy { defaultSources.contains($0.source) }) else { return }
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

    func checkQuery(_ column: Column) {
        cancelPreview()
        guard canSearch, let connection else {
            previewMessage = "Сначала настройте подключение и подтвердите колонки."
            return
        }
        testing = true
        preview = Task {
            do {
                let query = try Search(column.source)
                let sample = try await client(connection).load(query, limit: 3)
                try Task.checkCancellation()
                let keys = sample.issues.map(\.key).joined(separator: ", ")
                previewMessage = "\(query.label) · \(sample.total ?? sample.issues.count) задач  " + keys
            } catch {
                guard !Task.isCancelled else { return }
                if let access = error as? AccessError {
                    if access == .unauthorized { expireAccess() }
                    else { deny(source: column.source, error: access) }
                }
                previewMessage = error.localizedDescription
            }
            testing = false
            preview = nil
        }
    }

    private func deny(source: String, error: AccessError) {
        let normalized = (try? Search.normalizedSource(source)) ?? source
        for col in prefs.columns where col.source == normalized {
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
            if col.source != updated?.source || col.limit != updated?.limit || updated?.hidden == true {
                jobs.removeValue(forKey: col.id)?.cancel()
                feeds[col.id] = nil
            }
        }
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
        edited.source = try Search.normalizedSource(edited.source)
        _ = try Search(edited.source)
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

    func refresh(_ id: UUID? = nil, dueOnly: Bool = false) {
        guard canSearch, let connection else { return }
        for col in prefs.columns where !col.hidden && (id == nil || id == col.id) && jobs[col.id] == nil {
            let interval = col.interval == 0 ? prefs.interval : col.interval
            if dueOnly, let last = feeds[col.id]?.lastAttempt, Date().timeIntervalSince(last) < Double(interval) { continue }
            feeds[col.id, default: Feed()].loading = true
            feeds[col.id]?.lastAttempt = Date()
            jobs[col.id] = Task {
                do {
                    let result = try await client(connection).load(Search(col.source), limit: col.limit)
                    try Task.checkCancellation()
                    feeds[col.id]?.snapshot = result
                    feeds[col.id]?.error = nil
                } catch {
                    if Task.isCancelled { return }
                    if let access = error as? AccessError {
                        if access == .unauthorized { expireAccess() }
                        else { deny(source: col.source, error: access) }
                        return
                    }
                    feeds[col.id]?.error = error.localizedDescription
                }
                feeds[col.id]?.loading = false
                jobs[col.id] = nil
            }
        }
    }
}
