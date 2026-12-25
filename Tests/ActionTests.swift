import Foundation

extension Tests {
    static func checkActions() throws {
        let issue = Issue(key: "DEMO-1", summary: "👋 {key} + C++ & ? # '%", priority: nil,
                          status: Ref(key: "open", display: "Открыта"), assignee: nil, createdBy: nil,
                          type: nil, queue: nil, deadline: nil, estimation: nil, updatedAt: nil, tags: nil)
        var action = IssueAction(name: "План", prompt: "{key} {title} {queue} {status} {url}\n{key} {unknown}")
        let rendered = action.render(for: issue)
        precondition(rendered == "DEMO-1 \(issue.summary) DEMO Открыта https://tracker.yandex.ru/DEMO-1\nDEMO-1 {unknown}")

        let legacy = try JSONEncoder().encode(Preferences())
        var prefs = try JSONDecoder().decode(Preferences.self, from: legacy)
        precondition(prefs.actions.isEmpty && prefs.projects.isEmpty)
        let first = ActionProject(queue: "DEMO", path: "/tmp/example")
        let second = ActionProject(queue: "DEMO", path: "/tmp/another")
        prefs.projects = [first, ActionProject(queue: "OTHER", path: "/tmp/other")]
        precondition(action.paths(for: issue, in: prefs.projects) == [first.path])
        precondition(action.menuTitle(paths: [first.path]) == "План · Codex · example")
        precondition(action.menuTitle(paths: []) == "План · Codex…")
        prefs.projects.append(second)
        precondition(action.paths(for: issue, in: prefs.projects) == [first.path, second.path])
        let shared = ActionProject(path: "/tmp/shared")
        precondition(action.paths(for: issue, in: [shared]) == [shared.path])
        prefs.projects.append(shared)
        prefs.projects.append(ActionProject(path: first.path))
        precondition(action.paths(for: issue, in: prefs.projects) == [first.path, second.path, shared.path])
        prefs.actions.append(action)
        action.project = .ask
        precondition(action.paths(for: issue, in: prefs.projects).isEmpty)
        action.project = .fixed("/tmp/fixed")
        precondition(action.paths(for: issue, in: prefs.projects) == ["/tmp/fixed"])
        prefs.actions.append(IssueAction(name: "CLI", enabled: false, target: .cli, project: action.project, prompt: "{key}"))
        try prefs.validate()
        let saved = try JSONEncoder().encode(prefs)
        let restored = try JSONDecoder().decode(Preferences.self, from: saved)
        precondition(restored.actions == prefs.actions && restored.projects == prefs.projects)
        prefs.projects.append(ActionProject(queue: first.queue, path: first.path))
        precondition((try? prefs.validate()) == nil)
        prefs.projects.removeLast()
        prefs.actions[0].prompt = "  "
        precondition((try? prefs.validate()) == nil)

        let files = FileManager.default
        let folder = files.temporaryDirectory.appending(path: "Demo's C++ & \(UUID())")
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        let prompt = "--help \(rendered) ' \" \n$HOME $(echo bad) `echo bad` ; & |\n"
        let request = try CodexRequest(path: folder.path, prompt: prompt)
        let url = try request.desktopURL()
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        precondition(components.scheme == "codex" && components.host == "new")
        precondition(!url.absoluteString.contains("+"))
        precondition(components.queryItems == [URLQueryItem(name: "path", value: folder.path),
                                               URLQueryItem(name: "prompt", value: prompt)])
        precondition((try? CodexRequest(path: folder.path, prompt: " ")) == nil)
        precondition((try? CodexRequest(path: folder.path, prompt: "first\u{1B}[201~\nsecond")) == nil)
        precondition((try? CodexRequest(path: folder.path, prompt: "a\u{9B}201~")) == nil)
        precondition((try? CodexRequest(path: folder.path, prompt: "план\r\n\tпроверки")) != nil)
        precondition((try? CodexRequest(path: folder.path + "/missing", prompt: prompt)) == nil)

        // Exercise the real shell with an isolated stand-in. Never start a Codex session in tests.
        let stub = folder.appending(path: "codex")
        let script = folder.appending(path: "start.sh")
        try "#!/bin/sh\nprintf '%s\\0' \"$@\"".write(to: stub, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)
        func runCLI(_ command: CodexRequest.CLICommand) throws -> String {
            let text = CodexRequest.cliScript(project: request.path, command: command)
            precondition(!text.contains(request.prompt))
            try text.write(to: script, atomically: true, encoding: .utf8)
            let shell = Process()
            shell.executableURL = URL(fileURLWithPath: "/bin/zsh")
            shell.arguments = ["-f", script.path]
            shell.environment = ["PATH": folder.path + ":/usr/bin:/bin"]
            let output = Pipe()
            shell.standardOutput = output
            try shell.run()
            shell.waitUntilExit()
            let bytes = output.fileHandleForReading.readDataToEndOfFile()
            precondition(shell.terminationStatus == 0 && !files.fileExists(atPath: script.path))
            return String(decoding: bytes, as: UTF8.self)
        }
        let check = try runCLI(.checkVersion)
        precondition(check == "\(folder.path)\n--version\0")
        let command = try runCLI(.start)
        precondition(command == "-C\0\(folder.path)\0")

        let other = CodexSession(tty: "/dev/ttys001", pid: 1, project: "/tmp/other")
        let current = CodexSession(tty: "/dev/ttys002", pid: 2, project: folder.path)
        let alternate = CodexSession(tty: "/dev/ttys003", pid: 3, project: folder.path)
        let alias = folder.appending(path: "alias")
        try files.createSymbolicLink(at: alias, withDestinationURL: folder)
        precondition(CodexSession.find(project: folder.path, among: []) == nil)
        precondition(CodexSession.find(project: folder.path, among: [other]) == nil)
        precondition(CodexSession.find(project: folder.path, among: [other, current]) == current)
        precondition(CodexSession.find(project: alias.path, among: [alternate, current]) == alternate)
        precondition(CodexSession.find(project: folder.path, among: [alternate, current]) == alternate)
        print("Action settings, project routing, placeholders, Codex link, CLI reuse and launch without submitting OK")
    }
}
