import Foundation

struct ActionProject: Codable, Identifiable, Equatable {
    var id = UUID()
    var queue: String?
    var path: String
}

struct IssueAction: Codable, Identifiable, Equatable {
    enum Target: String, Codable, CaseIterable {
        case desktop = "Codex"
        case cli = "Codex CLI"
    }

    enum Project: Codable, Hashable {
        case automatic
        case fixed(String)
        case ask
    }

    var id = UUID()
    var name = ""
    var enabled = true
    var target = Target.desktop
    var project = Project.automatic
    var prompt = ""

    func paths(for issue: Issue, in projects: [ActionProject]) -> [String] {
        switch project {
        case .automatic:
            let queue = issue.queueCode
            var seen = Set<String>()
            return projects.compactMap { project in
                guard project.queue == nil || project.queue == queue,
                      seen.insert(project.path).inserted else { return nil }
                return project.path
            }
        case .fixed(let path): return [path]
        case .ask: return []
        }
    }

    func menuTitle(paths: [String]) -> String {
        let title = name + " · " + target.rawValue
        if let path = paths.first, paths.count == 1 {
            return title + " · " + URL(fileURLWithPath: path).lastPathComponent
        }
        return paths.isEmpty ? title + "…" : title
    }

    func render(for issue: Issue) -> String {
        // Replace only tokens in the template. A title can itself contain "{key}".
        prompt.replacing(#/\{[a-z]+\}/#) { match in
            let token = String(match.output)
            return PromptField(rawValue: token)?.value(in: issue) ?? token
        }
    }
}

enum PromptField: String, CaseIterable {
    case key = "{key}", title = "{title}", url = "{url}", queue = "{queue}", status = "{status}"

    var label: String {
        switch self {
        case .key: return "Ключ задачи"
        case .title: return "Название"
        case .url: return "Ссылка"
        case .queue: return "Очередь"
        case .status: return "Статус"
        }
    }

    func value(in issue: Issue) -> String {
        switch self {
        case .key: return issue.key
        case .title: return issue.summary
        case .url: return issue.url.absoluteString
        case .queue: return issue.queueCode
        case .status: return issue.status?.display ?? ""
        }
    }
}

extension Issue {
    var queueCode: String {
        if let code = queue?.key, !code.isEmpty { return code.uppercased() }
        return String(key.prefix { $0 != "-" }).uppercased()
    }
}

extension Preferences {
    var actions: [IssueAction] {
        get { issueActions ?? [] }
        set { issueActions = newValue.isEmpty ? nil : newValue }
    }

    var projects: [ActionProject] {
        get { actionProjects ?? [] }
        set { actionProjects = newValue.isEmpty ? nil : newValue }
    }

    func validateActions() throws {
        guard Set(actions.map(\.id)).count == actions.count,
              Set(projects.map(\.id)).count == projects.count else {
            throw DeskError("Повторяются идентификаторы действий или проектов.")
        }
        var paths = [String?: Set<String>]()
        for project in projects {
            if let queue = project.queue, !TrackerQueue.validKey(queue) {
                throw DeskError("Укажите корректный ключ очереди.")
            }
            guard project.path.hasPrefix("/") else {
                throw DeskError("Выберите папку проекта.")
            }
            guard paths[project.queue, default: []].insert(project.path).inserted else {
                throw DeskError("Эта папка уже добавлена для выбранных задач.")
            }
        }
        var names = Set<String>()
        for action in actions {
            guard !action.name.trimmed.isEmpty, !action.prompt.trimmed.isEmpty else {
                throw DeskError("Заполните название и промпт.")
            }
            guard names.insert(action.name.trimmed.lowercased()).inserted else {
                throw DeskError("Действие с таким названием уже есть.")
            }
            if case .fixed(let path) = action.project, !path.hasPrefix("/") {
                throw DeskError("Выберите папку проекта.")
            }
        }
    }
}

struct CodexRequest {
    let path: String
    let prompt: String

    init(path: String, prompt: String) throws {
        guard path.hasPrefix("/"), !path.contains("\0"), !prompt.contains("\0"), !prompt.trimmed.isEmpty else {
            throw DeskError("Проверьте папку проекта и текст промпта после подстановки.")
        }
        guard !prompt.unicodeScalars.contains(where: {
            ($0.value < 32 || (127...159).contains($0.value)) && !["\n", "\r", "\t"].contains($0)
        }) else { throw DeskError("Уберите из промпта управляющие символы.") }
        try Self.validateDirectory(path)
        self.path = path
        self.prompt = prompt
    }

    static func validateDirectory(_ path: String) throws {
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &directory), directory.boolValue,
              FileManager.default.isExecutableFile(atPath: path) else {
            throw DeskError("Папка проекта недоступна. Выберите другую папку в настройках действий.")
        }
    }

    func desktopURL() throws -> URL {
        var components = URLComponents()
        components.scheme = "codex"
        components.host = "new"
        components.queryItems = [URLQueryItem(name: "path", value: path), URLQueryItem(name: "prompt", value: prompt)]
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw DeskError("Не удалось создать ссылку для Codex.") }
        return url
    }

    static func quoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // Only the path of a temporary script goes through the interactive shell.
    enum CLICommand {
        case start, checkVersion
    }

    // Never pass a prompt as a positional argument. Codex would submit it immediately.
    static func cliScript(project: String, command: CLICommand) -> String {
        let run = command == .start ? "exec codex -C " + quoted(project) : "pwd && exec codex --version"
        return """
        /bin/rm -f -- "$0" || exit 1
        export PATH="$PATH:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin"
        command -v codex >/dev/null || { echo 'Не найден Codex CLI. Проверьте установку и PATH.' >&2; exit 1; }
        cd -- \(quoted(project)) || exit 1
        \(run)
        """
    }
}
