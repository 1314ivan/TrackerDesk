import Foundation
import Combine

@MainActor final class EventLog: ObservableObject {
    enum Area: String {
        case app = "Приложение"
        case connection = "Подключение"
        case panels = "Панели"
        case columns = "Колонки"
        case search = "Поиск"
        case boards = "Доски"
    }

    struct Entry: Identifiable {
        let id = UUID()
        let date = Date()
        let area: Area
        let message: String
        let isError: Bool
    }

    static let limit = 50
    @Published private(set) var entries = [Entry]()

    var report: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "dev"
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let header = "TrackerDesk \(version) (\(build)) · macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        let lines = entries.map { entry in
            let level = entry.isError ? "ОШИБКА · " : ""
            return "\(entry.date.formatted(.iso8601))  \(level)\(entry.area.rawValue) · \(entry.message)"
        }
        return ([header] + lines).joined(separator: "\n")
    }

    func clear() { entries.removeAll() }

    // Only fixed messages may be supplied by callers. Never interpolate user input.
    func record(_ area: Area, _ event: StaticString, error: Error? = nil) {
        let detail = error.map { " · " + Self.reason($0) } ?? ""
        append(area, event.description + detail, isError: error != nil)
    }

    func verification(_ input: Connection, current: Connection?) {
        let organization = input.cloud ? "Яндекс Cloud" : "Яндекс 360"
        let organizationID = input.org.isEmpty ? "ID не указан" : "ID указан"
        let token: String
        if input.token.isEmpty { token = "токен не указан" }
        else if input.token == "tracker:read" { token = "вместо токена указано название права" }
        else if input.token.lowercased().hasPrefix("oauth ") { token = "токен с префиксом OAuth" }
        else if input.token == current?.token { token = "текущий токен" }
        else { token = "новый токен" }
        append(.connection, "«Проверить и сохранить» · \(organization) · \(organizationID) · \(token)")
    }

    private func append(_ area: Area, _ message: String, isError: Bool = false) {
        let entry = Entry(area: area, message: message, isError: isError)
        // Periodic refreshes can produce identical results for every column.
        if let last = entries.last, last.area == area, last.message == message, last.isError == isError {
            entries[entries.count - 1] = entry
            return
        }
        if entries.count == Self.limit { entries.removeFirst() }
        entries.append(entry)
    }

    // Error descriptions can contain URLs, server responses or local file paths.
    private static func reason(_ error: Error) -> String {
        switch error {
        case AccessError.unauthorized: return "HTTP 401 — Трекер не принял авторизацию"
        case AccessError.forbidden: return "HTTP 403 — Трекер отказал в доступе"
        case let network as URLError: return "Ошибка сети (\(network.errorCode))"
        case is DecodingError: return "Не удалось прочитать данные"
        default: break
        }
        switch (error as? DeskError)?.diagnostic {
        case .invalidCredentials: return "Проверьте ID и формат токена. Запрос не отправлен"
        case .missingProfile: return "HTTP 200 — в ответе нет идентификатора профиля"
        case .http(let code): return "HTTP \(code)"
        case .keychain(let code): return "Ошибка Связки ключей (\(code))"
        case nil: return "Неизвестная ошибка"
        }
    }
}
