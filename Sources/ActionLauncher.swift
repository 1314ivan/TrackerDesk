import AppKit

@MainActor
func chooseProject(allowRemembering: Bool = false) -> (path: String, remember: Bool)? {
    let panel = NSOpenPanel()
    panel.title = "Папка проекта"
    panel.prompt = "Выбрать"
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    let remember = NSButton(checkboxWithTitle: "Запомнить для всех задач", target: nil, action: nil)
    if allowRemembering {
        panel.accessoryView = remember
        panel.isAccessoryViewDisclosed = true
    }
    NSApp.activate()
    guard panel.runModal() == .OK, let url = panel.url else { return nil }
    return (url.path, remember.state == .on)
}

extension Desk {
    func launch(_ action: IssueAction, issue: Issue, path: String?) {
        do {
            let scope = connection?.scope
            let folder: String
            if let path {
                folder = path
            } else {
                guard let choice = chooseProject(allowRemembering: action.project == .automatic) else { return }
                folder = choice.path
                if choice.remember, scope == connection?.scope, canSearch {
                    var next = prefs
                    next.projects.append(ActionProject(path: folder))
                    try commit(next, refreshAfterCommit: false)
                }
            }
            guard canSearch, scope == connection?.scope else { throw DeskError("Проверьте подключение к Трекеру.") }
            let request = try CodexRequest(path: folder, prompt: action.render(for: issue))
            switch action.target {
            case .desktop:
                guard NSWorkspace.shared.open(try request.desktopURL()) else {
                    throw DeskError("Не удалось открыть Codex. Проверьте установку приложения.")
                }
            case .cli:
                try TerminalLauncher.prepareDraft(request)
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Действие не выполнено"
            alert.informativeText = error.localizedDescription
            NSApp.activate()
            alert.runModal()
        }
    }
}

@MainActor
enum TerminalLauncher {
    private static let terminalID = "com.apple.Terminal"

    private static func run(_ body: String) throws -> NSAppleEventDescriptor {
        let source = """
        tell application id "com.apple.Terminal"
            \(body)
        end tell
        """
        guard let script = NSAppleScript(source: source) else { throw DeskError("Не удалось подготовить команду Терминала.") }
        var error: NSDictionary?
        let result = script.executeAndReturnError(&error)
        if let error {
            if error[NSAppleScript.errorNumber] as? Int == -1743 {
                throw DeskError("Разрешите TrackerDesk управлять Терминалом в разделе «Конфиденциальность и безопасность → Автоматизация» настроек macOS.")
            }
            let code = error[NSAppleScript.errorNumber] as? Int ?? 0
            throw DeskError("Не удалось выполнить команду в новой вкладке Терминала (ошибка macOS \(code)).")
        }
        return result
    }

    private static var preparing = false

    static func prepareDraft(_ request: CodexRequest) throws {
        guard !preparing else { throw DeskError("Дождитесь открытия Codex CLI.") }
        preparing = true
        Task { @MainActor in
            defer { preparing = false }
            do {
                let devices = try tabs()
                let session: CodexSession
                if let existing = try matchingSession(project: request.path, devices: devices) {
                    session = existing
                } else {
                    let tty = try start(project: request.path, command: .start, devices: devices)
                    session = try await waitForCodex(project: request.path, tty: tty)
                }
                try select(session)
                // Switching tabs and bringing another application forward are asynchronous.
                for _ in 0..<20 {
                    try await Task.sleep(for: .milliseconds(100))
                    if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == terminalID,
                       try run("return tty of selected tab of front window").stringValue == session.tty,
                       session.readyForPaste { break }
                }
                try pasteDraft(request.prompt, in: session)
            } catch {
                let alert = NSAlert()
                alert.messageText = "Промпт не отправлен"
                alert.informativeText = error.localizedDescription
                NSApp.activate()
                alert.runModal()
            }
        }
    }

    static func check(project: String) throws -> String {
        guard !preparing else { throw DeskError("Дождитесь открытия Codex CLI.") }
        try CodexRequest.validateDirectory(project)
        let devices = try tabs()
        if let session = try matchingSession(project: project, devices: devices) {
            try select(session)
            let paste = CGPreflightPostEventAccess() ? "Автовставка разрешена." : "Автовставку можно включить на вкладке «Действия». Пока используйте ⌘V."
            return "Codex CLI уже открыт в этой папке. Выбрана его вкладка. " + paste
        }
        _ = try start(project: project, command: .checkVersion, devices: devices)
        return "Проверьте путь и версию в Терминале."
    }

    private static func tabs() throws -> [String] {
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: terminalID).isEmpty else { return [] }
        let result = try run("""
            set deviceList to {}
            repeat with win in windows
                set deviceList to deviceList & (tty of selected tab of win) & (tty of tabs of win)
            end repeat
            return deviceList
            """)
        guard result.descriptorType == typeAEList else {
            throw DeskError("Не удалось проверить открытые вкладки Терминала.")
        }
        var devices = [String]()
        for index in 0..<result.numberOfItems {
            guard let tty = result.atIndex(index + 1)?.stringValue, tty.hasPrefix("/dev/tty") else {
                throw DeskError("Не удалось определить открытую вкладку Терминала.")
            }
            if !devices.contains(tty) { devices.append(tty) }
        }
        return devices
    }

    private static func matchingSession(project: String, devices: [String]) throws -> CodexSession? {
        let sessions = try devices.compactMap(CodexSession.foreground)
        return CodexSession.find(project: project, among: sessions)
    }

    private static func waitForCodex(project: String, tty: String) async throws -> CodexSession {
        for _ in 0..<80 {
            if let session = try matchingSession(project: project, devices: [tty]), session.readyForPaste {
                return session
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw DeskError("Codex CLI не готов к вводу. Проверьте запуск и вход в Терминале, затем повторите действие.")
    }

    private static func select(_ session: CodexSession) throws {
        let selected = try run("""
            set targetDevice to \(appleString(session.tty))
            repeat with win in windows
                if targetDevice is in (tty of tabs of win) then
                    set targetTab to first tab of win whose tty is targetDevice
                    set selected of targetTab to true
                    set miniaturized of win to false
                    set index of win to 1
                    activate
                    return true
                end if
            end repeat
            return false
            """)
        guard selected.booleanValue else { throw DeskError("Вкладка Codex CLI закрыта. Повторите действие.") }
    }

    static func openPasteSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }

    private static func pasteDraft(_ prompt: String, in session: CodexSession) throws {
        guard let terminal = NSWorkspace.shared.frontmostApplication, terminal.bundleIdentifier == terminalID,
              try run("return tty of selected tab of front window").stringValue == session.tty,
              try CodexSession.foreground(on: session.tty) == session, session.readyForPaste else {
            throw DeskError("Вкладка или процесс Codex CLI изменились. Повторите действие.")
        }
        let clipboard = NSPasteboard.general
        clipboard.clearContents()
        guard clipboard.setString(prompt, forType: .string) else {
            throw DeskError("Не удалось скопировать промпт.")
        }
        let revision = clipboard.changeCount
        guard CGPreflightPostEventAccess(),
              let down = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: false) else {
            let alert = NSAlert()
            alert.messageText = "Промпт скопирован"
            alert.informativeText = "Вставьте его в Codex CLI с помощью ⌘V. Для автовставки нажмите «Настройки доступа…» и включите TrackerDesk."
            alert.addButton(withTitle: "Перейти в Терминал")
            alert.addButton(withTitle: "Настройки доступа…")
            NSApp.activate()
            if alert.runModal() == .alertSecondButtonReturn {
                openPasteSettings()
            } else {
                try select(session)
            }
            return
        }
        // Paste through Terminal so multi-line text is handled as one bracketed paste. Never press Return.
        guard terminal.isActive, revision == clipboard.changeCount else {
            throw DeskError("Активное приложение или буфер обмена изменились. Повторите действие.")
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.postToPid(terminal.processIdentifier)
        up.postToPid(terminal.processIdentifier)
    }

    private static func start(project: String, command mode: CodexRequest.CLICommand, devices: [String]) throws -> String {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: terminalID),
              let bundle = Bundle(url: app) else { throw DeskError("Не найден Терминал macOS.") }
        if !devices.isEmpty { try openTab(in: project, terminal: bundle) }
        let script = FileManager.default.temporaryDirectory.appending(path: "trackerdesk-\(UUID()).sh")
        let contents = CodexRequest.cliScript(project: project, command: mode)
        guard FileManager.default.createFile(atPath: script.path, contents: Data(contents.utf8),
                                             attributes: [.posixPermissions: 0o600]) else {
            throw DeskError("Не удалось подготовить запуск Codex CLI.")
        }
        let command = "/bin/zsh -f " + CodexRequest.quoted(script.path)
        let oldDevices = devices.map(appleString).joined(separator: ", ")
        do {
            // Only a new shell may receive a command. Existing sessions are selected for pasting only.
            let started = try run("""
                set oldDevices to {\(oldDevices)}
                if oldDevices is {} and (count windows) is 0 then
                    set newTab to do script \(appleString(command))
                    activate
                    return tty of newTab
                end if
                repeat 60 times
                    if (count windows) > 0 then
                        set device to tty of selected tab of front window
                        if device starts with "/dev/" and device is not in oldDevices then
                            set newTab to first tab of front window whose tty is device
                            if not (busy of newTab) then
                                do script \(appleString(command)) in newTab
                                activate
                                return device
                            end if
                        end if
                    end if
                    delay 0.05
                end repeat
                return ""
                """)
            guard let tty = started.stringValue, tty.hasPrefix("/dev/tty") else {
                throw DeskError("Не удалось определить новую свободную вкладку Терминала. Команда не отправлена.")
            }
            Task {
                try? await Task.sleep(for: .seconds(30))
                try? FileManager.default.removeItem(at: script)
            }
            return tty
        } catch {
            try? FileManager.default.removeItem(at: script)
            throw error
        }
    }

    private static func openTab(in project: String, terminal: Bundle) throws {
        // Terminal's service accepts a plain path. A file URL alone can be rejected by AppKit.
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString(project, forType: .string)
        let service = "New Terminal Tab at Folder"
        let localized = terminal.localizedString(forKey: service, value: nil, table: "ServicesMenu")
        if NSApp.servicesMenu == nil { NSApp.servicesMenu = NSMenu() }
        if NSPerformService(service, pasteboard) { return }
        if localized != service, NSPerformService(localized, pasteboard) { return }
        throw DeskError("Терминал не создал вкладку. Проверьте службу «\(localized)» в настройках клавиатуры macOS.")
    }

    private static func appleString(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}
