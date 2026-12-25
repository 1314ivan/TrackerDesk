import Foundation

struct DeskError: LocalizedError {
    enum Diagnostic {
        case invalidCredentials
        case missingProfile
        case http(Int)
        case keychain(Int32)
    }

    let errorDescription: String?
    let diagnostic: Diagnostic?

    init(_ message: String, diagnostic: Diagnostic? = nil) {
        errorDescription = message
        self.diagnostic = diagnostic
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

struct Connection: Codable {
    var org = ""
    var cloud = false
    var token = ""
    var scope = UUID()
    var userID: String?

    func validate() throws {
        guard org.range(of: "^[a-zA-Z0-9_-]+$", options: .regularExpression) != nil,
              !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw DeskError("Укажите ID организации и токен без префикса OAuth.", diagnostic: .invalidCredentials)
        }
    }
}

struct Search {
    let body: Data
    let label: String

    static func normalizedSource(_ input: String, queueKey: String? = nil) throws -> String {
        if let queueKey, !TrackerQueue.validKey(queueKey) {
            throw DeskError("Выберите корректную очередь.")
        }
        let value = input.trimmed
        guard !value.isEmpty || queueKey != nil else { throw DeskError("Выберите очередь или введите запрос.") }
        guard isLink(value) else { return value }
        let parts = value.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        if parts.count == 2 {
            let fragment = String(parts[1])
            if (fragment.removingPercentEncoding ?? fragment).range(
                of: #"(?i)(^|[?&])(access_token|token|oauth|auth|secret|password|refresh_token)="#,
                options: .regularExpression) != nil {
                throw DeskError("Удалите секретные параметры из ссылки.")
            }
        }
        return String(parts[0]).trimmed
    }

    private static func isLink(_ value: String) -> Bool {
        let lower = value.lowercased()
        return lower.hasPrefix("https://") || lower.hasPrefix("http://") ||
            value.hasPrefix("tracker.yandex.") || value.hasPrefix("?") ||
            value.range(of: #"^_?[a-zA-Z][a-zA-Z0-9_.-]*="#, options: .regularExpression) != nil
    }

    init(_ input: String, queueKey: String? = nil) throws {
        let value = try Self.normalizedSource(input, queueKey: queueKey)
        let criteria = try Criteria(value)
        let object: [String: Any]
        switch criteria {
        case .query(let text):
            object = ["query": queueKey.map { Self.scopedQuery(text, queue: $0) } ?? text]
            label = value.isEmpty ? "Вся очередь" : "Запрос"
        case .fields(var fields, let order):
            if let queueKey {
                if let queues = fields["queue"], !queues.contains(where: { $0.uppercased() == queueKey }) {
                    throw DeskError("В ссылке другая очередь. Измените выбор или уберите queue из ссылки.")
                }
                fields["queue"] = [queueKey]
            }
            var filter: [String: Any] = ["filter": fields]
            filter["order"] = order
            object = filter
            label = "Фильтр из ссылки"
        case .query2(let query):
            object = ["query2": Self.scopedJSON(query, queue: queueKey)]
            label = "Запрос 2.0"
        case .filterID(let id):
            if let queueKey {
                let include = ["$include": ["include.id": ["$eq": id]]]
                object = ["query2": Self.scopedJSON(include, queue: queueKey)]
            } else {
                object = ["filterId": id]
            }
            label = "Фильтр №\(id)"
        }
        body = try JSONSerialization.data(withJSONObject: object)
    }

    // Group alternatives under the queue condition, keeping the sort clause outside.
    private static func scopedQuery(_ text: String, queue: String) -> String {
        let scope = "Queue: \(queue)"
        if text.isEmpty { return scope + #" "Sort by": Updated DESC"# }
        let sort = text.range(of: #"(?i)(?:^|\s)"sort by"\s*:"#, options: .regularExpression)
        let end = sort?.lowerBound ?? text.endIndex
        let conditions = String(text[..<end]).trimmed
        let order = String(text[end...]).trimmed
        var query = scope
        if !conditions.isEmpty { query += " AND (\(conditions))" }
        if !order.isEmpty { query += " " + order }
        return query
    }

    private static func scopedJSON(_ query: [String: Any], queue: String?) -> [String: Any] {
        guard let queue else { return query }
        return ["$and": [["queue": ["$eq": queue]], query]]
    }

    private enum Criteria {
        case query(String)
        case fields([String: [String]], order: String?)
        case query2([String: Any])
        case filterID(Int)

        init(_ value: String) throws {
            if value.hasPrefix("{") {
                try self.init(json: value)
            } else if Search.isLink(value) {
                try self.init(link: value)
            } else if value.range(of: #"^[+-]?[0-9]+$"#, options: .regularExpression) != nil {
                guard let id = Int(value), id > 0 else { throw DeskError("Нужен положительный ID фильтра.") }
                self = .filterID(id)
            } else {
                self = .query(value)
            }
        }

        private init(json: String) throws {
            guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
                  !object.isEmpty else { throw DeskError("Ожидается непустой JSON-объект.") }
            let wrappers = Set(object.keys).intersection(["query", "query2", "filterId"])
            if wrappers.isEmpty {
                self = .query2(object)
                return
            }
            guard object.count == 1 else { throw DeskError("Оставьте один запрос в JSON.") }
            if let inner = object["query2"] as? [String: Any], !inner.isEmpty {
                self = .query2(inner)
            } else if let query = object["query"] as? String, !query.trimmed.isEmpty {
                self = .query(query)
            } else if let number = object["filterId"] as? NSNumber,
                      CFGetTypeID(number) != CFBooleanGetTypeID(), let id = number as? Int, id > 0 {
                self = .filterID(id)
            } else {
                throw DeskError("Проверьте JSON. Нужен непустой query, объект query2 или положительный filterId.")
            }
        }

        private init(link: String) throws {
            let parameters = try TrackerLink(link)
            if let selector = parameters.selector {
                switch selector.name {
                case "filterId", "_f", "filter":
                    guard let id = Int(selector.value), id > 0 else { throw DeskError("Нужен числовой ID фильтра.") }
                    self = .filterID(id)
                case "query2", "_q2":
                    try self.init(json: selector.value)
                default:
                    if selector.value.hasPrefix("{") {
                        try self.init(json: selector.value)
                    } else {
                        self = .query(selector.value)
                    }
                }
            } else {
                self = .fields(parameters.fields, order: parameters.order)
            }
        }
    }
}

// Tracker's list view stores its layout and search criteria in the same query string.
private struct TrackerLink {
    private(set) var fields = [String: [String]]()
    private(set) var selector: (name: String, value: String)?
    private(set) var order: String?

    init(_ input: String) throws {
        let link = input.hasPrefix("tracker.yandex.") ? "https://" + input : input
        let components = link.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let rawParameters: String
        if components.count == 1, !link.contains("://") {
            rawParameters = link
        } else {
            if !components[0].isEmpty {
                let hosts = ["tracker.yandex.ru", "tracker.yandex.com", "tracker.yandex.kz",
                             "tracker.yandex.com.tr", "st.yandex-team.ru"]
                guard let url = URLComponents(string: String(components[0])), url.scheme == "https",
                      hosts.contains(url.host ?? ""), url.user == nil, url.password == nil, url.port == nil,
                      url.fragment == nil else {
                    throw DeskError("Нужна HTTPS-ссылка на поиск Трекера или текст запроса.")
                }
                let path = url.path.split(separator: "/")
                if path.count == 2, ["filters", "filter"].contains(path[0]) {
                    selector = ("filterId", String(path[1]))
                }
            }
            rawParameters = components.count == 2 ? String(components[1]) : ""
        }

        // Decode each component once. Copied links can mix literal JSON quotes with %5B and %5D.
        for item in rawParameters.split(separator: "&") {
            let pair = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { throw DeskError("В ссылке пропущено значение параметра.") }
            let name = try Self.decode(pair[0])
            let value = try Self.decode(pair[1])
            if value.isEmpty { continue }
            switch name {
            case "_f" where Int(value) == nil:
                continue // Visible table fields, often priority+type+key+summary.
            case "_q", "q", "query", "query2", "_q2", "filterId", "_f", "filter":
                guard selector == nil else { throw DeskError("В ссылке несколько запросов. Оставьте один.") }
                selector = (name, value)
            case "_o":
                order = try Self.sort(value)
            case "_view", "_ff", "_ganttSettings", "_ganttFields", "_newUi", "_g",
                 "_page", "_perPage", "_group", "_columns", "_sort", "_tab", "_layout":
                continue
            default:
                guard name.range(of: "^[a-zA-Z][a-zA-Z0-9_.-]*$", options: .regularExpression) != nil,
                      !["token","oauth","access_token","refresh_token","auth","password","secret"].contains(name.lowercased()) else {
                    throw DeskError("Неподдерживаемый параметр ссылки. Вставьте текст запроса.")
                }
                let values = try Self.values(value)
                if values.isEmpty || values.contains("any()") { continue }
                fields[name, default: []].append(contentsOf: values)
            }
        }
        guard selector != nil || !fields.isEmpty else {
            throw DeskError("В ссылке нет условий поиска. Добавьте фильтр или вставьте текст запроса.")
        }
        guard selector == nil || fields.isEmpty else {
            throw DeskError("Ссылка сочетает запрос и отдельные условия. Вставьте полный текст запроса.")
        }
    }

    private static func decode(_ part: Substring) throws -> String {
        guard let decoded = part.replacingOccurrences(of: "+", with: " ").removingPercentEncoding else {
            throw DeskError("Повреждена кодировка ссылки. Скопируйте её заново.")
        }
        return decoded.trimmed
    }

    private static func values(_ value: String) throws -> [String] {
        if !value.hasPrefix("[") && !value.hasPrefix("\"") && !value.hasPrefix("{") { return [value] }
        let bytes = Data(value.utf8)
        let decoder = JSONDecoder()
        if let single = try? decoder.decode(String.self, from: bytes) { return [single] }
        if let list = try? decoder.decode([String].self, from: bytes) { return list }
        if let ids = try? decoder.decode([Int64].self, from: bytes) { return ids.map(String.init) }
        throw DeskError("Сложное условие в ссылке. Вставьте текст запроса или JSON 2.0.")
    }

    private static func sort(_ value: String) throws -> String {
        let pieces = value.split(whereSeparator: { $0 == "+" || $0.isWhitespace })
        guard pieces.count == 2, ["ASC", "DESC"].contains(pieces[1].uppercased()) else {
            throw DeskError("Не удалось прочитать сортировку. Используйте запрос с «Sort by».")
        }
        let field = String(pieces[0])
        let apiField = ["updated": "updatedAt", "created": "createdAt", "resolved": "resolvedAt"][field] ?? field
        return (pieces[1].uppercased() == "DESC" ? "-" : "+") + apiField
    }
}

struct TrackerQueue: Decodable, Equatable {
    let key: String
    let name: String

    static func validKey(_ key: String) -> Bool {
        key.range(of: #"^[A-Z][A-Z0-9_]*\z"#, options: .regularExpression) != nil
    }
}

struct Ref: Codable {
    let key: String?
    let display: String?
}

struct Issue: Codable, Identifiable {
    let key: String
    let summary: String
    let priority, status, assignee, createdBy, type, queue: Ref?
    let deadline, estimation, updatedAt: String?
    let tags: [String]?
    var id: String { key }
    var url: URL { URL(string: "https://tracker.yandex.ru/")!.appendingPathComponent(key) }
}

struct IssueMatcher {
    private let terms: [String]

    init(_ text: String) {
        terms = text.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    func matches(key: String, summary: String) -> Bool {
        terms.allSatisfy { key.localizedStandardContains($0) || summary.localizedStandardContains($0) }
    }
}

struct IssueTitle: Decodable {
    let key: String
    let summary: String
}

enum IssueLoad {
    case refresh(pages: Int)
    case more(Snapshot)
}

struct Snapshot {
    let issues: [Issue]
    let total: Int?
    let time: Date
    var loadedPages = 1
    var hasNext = false
    var searchedCount: Int?
}

// Never forward organization or OAuth headers to another location.
private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

// Keep simultaneous column refreshes and previews within the same request budget.
actor RequestSchedule {
    static let shared = RequestSchedule()
    private let spacing: Duration

    init(spacing: Duration = .milliseconds(1100)) {
        self.spacing = spacing
    }

    private let clock = ContinuousClock()
    private var next = ContinuousClock.now

    func wait() async throws {
        while next > clock.now { try await clock.sleep(until: next) }
        try Task.checkCancellation()
        next = clock.now + spacing
    }

    func pause(seconds: Int) {
        next = max(next, clock.now + .seconds(seconds))
    }
}

enum AccessError: LocalizedError {
    case unauthorized, forbidden

    var errorDescription: String? {
        switch self {
        case .unauthorized: return "Проверьте токен в настройках подключения."
        case .forbidden: return "Нет доступа. Проверьте организацию и права."
        }
    }
}

struct Tracker {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    let connection: Connection
    let schedule: RequestSchedule
    let send: Transport

    init(connection: Connection, schedule: RequestSchedule = .shared,
         send: @escaping Transport = { try await Tracker.session.data(for: $0) }) {
        self.connection = connection
        self.schedule = schedule
        self.send = send
    }

    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 4
        config.timeoutIntervalForResource = 35
        config.httpShouldSetCookies = false
        config.urlCache = nil
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }()

    func request(_ path: String, body: Data? = nil, retry: Bool = true) async throws -> (Data, HTTPURLResponse) {
        try connection.validate()
        var request = URLRequest(url: URL(string: "https://api.tracker.yandex.net/v3/" + path)!)
        request.setValue("OAuth " + connection.token, forHTTPHeaderField: "Authorization")
        request.setValue(connection.org, forHTTPHeaderField: connection.cloud ? "X-Cloud-Org-ID" : "X-Org-ID")
        request.setValue("ru", forHTTPHeaderField: "Accept-Language")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        try await schedule.wait()
        try Task.checkCancellation()
        let (data, response) = try await send(request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw DeskError("Нет ответа от Трекера.") }
        switch http.statusCode {
        case 200: return (data, http)
        case 400, 422: throw DeskError("Трекер отклонил запрос. Проверьте условия и имена полей.", diagnostic: .http(http.statusCode))
        case 401: throw AccessError.unauthorized
        case 403: throw AccessError.forbidden
        case 404: throw DeskError("Фильтр или ресурс не найден.", diagnostic: .http(404))
        case 429:
            let delay = http.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init) ?? 6
            await schedule.pause(seconds: max(2, min(delay, 600)))
            if retry { return try await self.request(path, body: body, retry: false) }
            throw DeskError("Трекер ограничил частоту запросов. Повторим при обновлении.", diagnostic: .http(429))
        default: throw DeskError("Ошибка Трекера (HTTP \(http.statusCode)).", diagnostic: .http(http.statusCode))
        }
    }

    func verify() async throws -> String {
        struct Profile: Decodable {
            let uid: String?
            let trackerUid: String?
            enum CodingKeys: CodingKey { case uid, trackerUid }

            init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                func identifier(_ key: CodingKeys) -> String? {
                    if let id = try? values.decode(Int64.self, forKey: key) { return String(id) }
                    return try? values.decode(String.self, forKey: key)
                }
                uid = identifier(.uid)
                trackerUid = identifier(.trackerUid)
            }
        }
        let (data, _) = try await request("myself")
        let profile = try JSONDecoder().decode(Profile.self, from: data)
        if let id = profile.trackerUid, !id.trimmed.isEmpty { return "tracker-" + id }
        if let id = profile.uid, !id.trimmed.isEmpty { return "uid-" + id }
        throw DeskError("Трекер не вернул профиль.", diagnostic: .missingProfile)
    }

    func queues() async throws -> [TrackerQueue] {
        let pageSize = 50
        var queues = [TrackerQueue]()
        var seen = Set<String>()
        var page = 1
        while true {
            let (data, response) = try await request("queues?includeDeleted=false&perPage=\(pageSize)&page=\(page)")
            guard let batch = try? JSONDecoder().decode([TrackerQueue].self, from: data),
                  batch.allSatisfy({ TrackerQueue.validKey($0.key) && !$0.name.trimmed.isEmpty }) else {
                throw DeskError("Не удалось прочитать список очередей.")
            }
            let previousCount = queues.count
            for queue in batch where seen.insert(queue.key).inserted { queues.append(queue) }
            let totalPages = response.value(forHTTPHeaderField: "X-Total-Pages").flatMap(Int.init)
            let isLastPage = totalPages.map { page >= $0 } ?? (batch.count < pageSize)
            if isLastPage { break }
            guard queues.count > previousCount else { throw DeskError("Трекер повторил страницу очередей.") }
            page += 1
        }
        return queues.sorted { $0.key < $1.key }
    }

    static let limits = 1...200

    private static let cardFields = "summary,status,priority,assignee,deadline,tags,type,createdBy,updatedAt,estimation,queue"

    private func issuePage<Item: Decodable>(_ type: Item.Type, body: Data, fields: String,
                                            size: Int, page: Int) async throws -> (items: [Item], total: Int?, hasNext: Bool) {
        let path = "issues/_search?fields=\(fields)&perPage=\(size)&page=\(page)"
        let (data, response) = try await request(path, body: body)
        guard let items = try? JSONDecoder().decode([Item].self, from: data) else {
            throw DeskError("Не удалось прочитать ответ Трекера.")
        }
        let total = response.value(forHTTPHeaderField: "X-Total-Count").flatMap(Int.init)
        let pages = response.value(forHTTPHeaderField: "X-Total-Pages").flatMap(Int.init)
        guard (total ?? 0) >= 0, (pages ?? 0) >= 0 else {
            throw DeskError("Трекер вернул неверное количество задач или страниц.")
        }
        let hasNext = pages.map { page < $0 } ?? total.map { page * size < $0 } ?? (items.count == size)
        return (items, total, hasNext)
    }

    func load(_ search: Search, limit: Int, request: IssueLoad = .refresh(pages: 1)) async throws -> Snapshot {
        try await cards(limit: limit, request: request) { size, page in
            try await issuePage(Issue.self, body: search.body, fields: Self.cardFields, size: size, page: page)
        }
    }

    private func cards(limit: Int, request: IssueLoad,
                       fetch: (Int, Int) async throws -> (items: [Issue], total: Int?, hasNext: Bool)) async throws -> Snapshot {
        guard Self.limits.contains(limit) else { throw DeskError("Загружайте от 1 до 200 задач за раз.") }
        var issues = [Issue]()
        let pages: Int
        let firstPage: Int
        let size: Int
        switch request {
        case .more(let previous):
            guard previous.hasNext else { return previous }
            issues = previous.issues
            pages = previous.loadedPages + 1
            firstPage = pages
            size = limit
        case .refresh(let depth):
            guard depth > 0, depth <= Int.max / limit else { throw DeskError("Неверное количество страниц.") }
            pages = depth
            firstPage = 1
            // Batch refreshes without changing the offset of the next scroll request.
            size = min(pages * limit, Self.limits.upperBound)
        }

        let target = pages * limit
        var seen = Set(issues.map(\.id))
        var page = firstPage
        while true {
            try Task.checkCancellation()
            let result = try await fetch(size, page)
            let remaining = target - (page - 1) * size
            let previousCount = issues.count
            for issue in result.items.prefix(remaining) where seen.insert(issue.id).inserted {
                issues.append(issue)
            }
            if issues.count == previousCount && (!result.items.isEmpty || result.hasNext) {
                throw DeskError("Трекер не вернул новые задачи. Обновите панель.")
            }
            if remaining <= size || !result.hasNext {
                let hasNext = result.hasNext || result.items.count > remaining
                let depth = hasNext ? pages : max(1, (issues.count - 1) / limit + 1)
                return Snapshot(issues: issues, total: result.total, time: Date(), loadedPages: depth, hasNext: hasNext)
            }
            page += 1
        }
    }

    // Tracker cannot search for arbitrary key fragments. Page through just the keys
    // and summaries so the same substring rules work with every saved query format.
    func searchTitles(_ search: Search) async throws -> [IssueTitle] {
        let size = 500
        var titles = [IssueTitle]()
        var seen = Set<String>()
        var page = 1
        while true {
            let result = try await issuePage(IssueTitle.self, body: search.body, fields: "summary", size: size, page: page)
            let previousCount = titles.count
            for title in result.items where seen.insert(title.key).inserted { titles.append(title) }
            if !result.hasNext {
                if let total = result.total, titles.count < total {
                    throw DeskError("Трекер вернул неполный список задач. Обновите панель.")
                }
                return titles
            }
            guard titles.count > previousCount else {
                throw DeskError("Трекер не вернул следующую страницу. Обновите панель.")
            }
            page += 1
        }
    }

    func matchingCards(_ titles: [IssueTitle], text: String, limit: Int, request: IssueLoad) async throws -> Snapshot {
        let matcher = IssueMatcher(text)
        var keys = [String]()
        for title in titles {
            try Task.checkCancellation()
            if matcher.matches(key: title.key, summary: title.summary) {
                keys.append(title.key)
            }
        }
        var snapshot = try await cards(limit: limit, request: request) { size, page in
            let pageKeys = keys.dropFirst((page - 1) * size).prefix(size)
            guard !pageKeys.isEmpty else { return ([], keys.count, false) }
            let body = try JSONSerialization.data(withJSONObject: ["keys": Array(pageKeys)])
            let result = try await issuePage(Issue.self, body: body, fields: Self.cardFields, size: pageKeys.count, page: 1)
            // A keys request sorts by title. Restore the original column order.
            let byKey = Dictionary(result.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let issues = pageKeys.compactMap { byKey[$0] }
            guard issues.count == pageKeys.count else {
                throw DeskError("Список задач изменился. Обновите панель.")
            }
            return (issues, keys.count, page * size < keys.count)
        }
        snapshot.searchedCount = titles.count
        return snapshot
    }
}
