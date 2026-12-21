import Foundation

struct DeskError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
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
            throw DeskError("Укажите ID организации и токен без префикса OAuth.")
        }
    }
}

struct Search {
    let body: Data
    let label: String

    static func normalizedSource(_ input: String) throws -> String {
        let value = input.trimmed
        guard !value.isEmpty else { throw DeskError("Введите запрос или ссылку на поиск.") }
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

    init(_ input: String) throws {
        let value = try Self.normalizedSource(input)
        if value.hasPrefix("{") {
            try self.init(json: value)
        } else if Self.isLink(value) {
            try self.init(link: value)
        } else if value.range(of: #"^[+-]?[0-9]+$"#, options: .regularExpression) != nil {
            guard let id = Int(value), id > 0 else { throw DeskError("Нужен положительный ID фильтра.") }
            try self.init(["filterId": id], "Фильтр №" + value)
        } else {
            try self.init(["query": value], "Запрос")
        }
    }

    private init(_ object: [String: Any], _ label: String) throws {
        body = try JSONSerialization.data(withJSONObject: object)
        self.label = label
    }

    private init(json: String) throws {
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              !object.isEmpty else { throw DeskError("Ожидается непустой JSON-объект.") }
        let wrappers = Set(object.keys).intersection(["query", "query2", "filterId"])
        if wrappers.isEmpty {
            try self.init(["query2": object], "Запрос 2.0")
            return
        }
        guard object.count == 1 else { throw DeskError("Оставьте один запрос в JSON.") }
        if let inner = object["query2"] as? [String: Any], !inner.isEmpty {
            try self.init(["query2": inner], "Запрос 2.0")
        } else if let query = object["query"] as? String, !query.trimmed.isEmpty {
            try self.init(["query": query], "Запрос")
        } else if let number = object["filterId"] as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(), let id = number as? Int, id > 0 {
            try self.init(["filterId": id], "Фильтр №\(id)")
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
                try self.init(["filterId": id], "Фильтр №\(id)")
            case "query2", "_q2":
                try self.init(json: selector.value)
            default:
                if selector.value.hasPrefix("{") {
                    try self.init(json: selector.value)
                } else {
                    try self.init(["query": selector.value], "Запрос из ссылки")
                }
            }
        } else {
            var object: [String: Any] = ["filter": parameters.fields]
            if let order = parameters.order { object["order"] = order }
            try self.init(object, "Фильтр из ссылки")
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

struct Snapshot: Codable {
    let issues: [Issue]
    let total: Int?
    let time: Date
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

    private func request(_ path: String, body: Data? = nil, retry: Bool = true) async throws -> (Data, HTTPURLResponse) {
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
        case 400, 422: throw DeskError("Трекер отклонил запрос. Проверьте условия и имена полей.")
        case 401: throw AccessError.unauthorized
        case 403: throw AccessError.forbidden
        case 404: throw DeskError("Фильтр или ресурс не найден.")
        case 429:
            let delay = http.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init) ?? 6
            await schedule.pause(seconds: max(2, min(delay, 600)))
            if retry { return try await self.request(path, body: body, retry: false) }
            throw DeskError("Трекер ограничил частоту запросов. Повторим при обновлении.")
        default: throw DeskError("Ошибка Трекера (HTTP \(http.statusCode)).")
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
        throw DeskError("Трекер не вернул профиль.")
    }

    static let limits = 1...200

    func load(_ search: Search, limit: Int) async throws -> Snapshot {
        guard Self.limits.contains(limit) else { throw DeskError("Лимит задач должен быть от 1 до 200.") }
        let fields = "summary,status,priority,assignee,deadline,tags,type,createdBy,updatedAt,estimation,queue"
        let size = min(50, limit)
        var issues = [Issue]()
        var total: Int?
        var seen = Set<String>()
        // Allow two extra pages if tasks move between pages while we load.
        let pageBudget = (limit + size - 1) / size + 2
        for page in 1...pageBudget {
            try Task.checkCancellation()
            let path = "issues/_search?fields=\(fields)&perPage=\(size)&page=\(page)"
            let (data, response) = try await request(path, body: search.body)
            let batch: [Issue]
            do { batch = try JSONDecoder().decode([Issue].self, from: data) }
            catch { throw DeskError("Не удалось прочитать ответ Трекера.") }
            total = response.value(forHTTPHeaderField: "X-Total-Count").flatMap(Int.init) ?? total
            let previousCount = issues.count
            issues += batch.filter { seen.insert($0.id).inserted }
            if issues.count == previousCount || batch.count < size || issues.count >= min(total ?? limit, limit) { break }
        }
        return Snapshot(issues: Array(issues.prefix(limit)), total: total, time: Date())
    }
}
