import Foundation

@MainActor private final class TestVault: CredentialStore {
    var account: Connection?
    var denyRead = false
    var denyRemoval = false
    func read() throws -> Connection? {
        if denyRead { throw DeskError("Test read failure") }
        return account
    }
    func save(_ connection: Connection) { account = connection }
    func clear() throws {
        if denyRemoval { throw DeskError("Test erase failure") }
        account = nil
    }
}

// The transport can deliberately finish a cancelled request to exercise stale responses.
@MainActor private final class Server {
    enum Pages { case normal, overlap, repeated }
    var pages = Pages.normal
    var status = 200
    var user = 1
    var hold = false
    var waiting: CheckedContinuation<Void, Never>?
    var requests = [URLRequest]()
    var searches: [URLRequest] { requests.filter { $0.httpMethod == "POST" } }
    private let schedule = RequestSchedule(spacing: .zero)

    func client(_ account: Connection) -> Tracker {
        Tracker(connection: account, schedule: schedule) { request in
            try await self.respond(to: request)
        }
    }

    func release() {
        hold = false
        waiting?.resume()
        waiting = nil
    }

    private func respond(to request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let url = request.url!
        precondition(url.host == "api.tracker.yandex.net" && url.scheme == "https")
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                       headerFields: ["X-Total-Count": "250"])!
        let body: Data
        if url.lastPathComponent == "myself" {
            body = try JSONSerialization.data(withJSONObject: ["trackerUid": user])
        } else {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
            let page = Int(items.first { $0.name == "page" }!.value!)!
            let size = Int(items.first { $0.name == "perPage" }!.value!)!
            let start = pages == .repeated ? 0 : (page - 1) * size - (pages == .overlap && page > 1 ? 1 : 0)
            let issues = (1...size).map { ["key": "DEMO-\(start + $0)", "summary": "Example"] }
            body = try JSONSerialization.data(withJSONObject: issues)
        }
        if hold {
            precondition(waiting == nil)
            await withCheckedContinuation { waiting = $0 }
        }
        return (body, response)
    }
}

@MainActor enum Regression {
    private static let account = Connection(org: "DEMO", token: "dummy", userID: "tracker-1")

    private static func until(_ ready: () -> Bool) async throws {
        for _ in 0..<500 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw DeskError("Test timed out")
    }

    static func run() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "TrackerDesk-tests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try await eraseAndRetry(root.appending(path: "erase"))
        try await pagination()
        try await storage(root.appending(path: "storage"))
        try await editing(root.appending(path: "editing"))
        try await access(root.appending(path: "access"))
        try await unboundDefaults(root.appending(path: "unbound-defaults"))
        try await profiles(root.appending(path: "profiles"))
        try await cancellation(root.appending(path: "cancellation"))
        print("Storage, access, account changes, cancellation, editor and pagination OK")
    }

    private static func eraseAndRetry(_ folder: URL) async throws {
        let files = FileManager.default
        let vault = TestVault()
        let server = Server()
        vault.account = account
        vault.denyRead = true
        let desk = Desk(folder: folder, vault: vault, client: server.client)
        await desk.restoreConnection()
        precondition(desk.credentialError != nil && !desk.canSearch && !desk.readingCredentials)
        desk.refresh()
        precondition(server.requests.isEmpty && vault.account != nil)
        vault.denyRead = false
        await desk.restoreConnection()
        precondition(desk.credentialError == nil && desk.canSearch)
        let store = SettingsStore(folder: folder)
        try store.backupIfPresent()
        let snapshot = folder.appending(path: "\(UUID())-\(UUID()).json")
        let unrelated = folder.appending(path: "settings-work.backup")
        let note = folder.appending(path: "notes.json")
        for file in [snapshot, unrelated, note] { try Data("test".utf8).write(to: file) }
        let settings = folder.appending(path: "settings.json")
        vault.denyRemoval = true
        precondition((try? desk.eraseLocalData()) == nil)
        precondition(desk.canSearch && files.fileExists(atPath: settings.path))
        vault.denyRemoval = false
        server.hold = true
        desk.refresh(desk.prefs.columns[0].id)
        try await until { server.waiting != nil }
        try desk.eraseLocalData()
        server.release()
        await Task.yield()
        precondition(!desk.canSearch && desk.feeds.isEmpty && vault.account == nil)
        let remaining = try files.contentsOfDirectory(atPath: folder.path)
        precondition(Set(remaining) == [unrelated.lastPathComponent, note.lastPathComponent])
        try files.removeItem(at: unrelated)
        try files.removeItem(at: note)
        try store.removeAppData()
        precondition(!files.fileExists(atPath: folder.path))
        try store.removeAppData()

        let fresh = Desk(folder: folder, vault: vault, client: server.client)
        await fresh.restoreConnection()
        precondition(fresh.connection == nil && fresh.prefs.owner == nil && !fresh.recoveryNeeded)
        var message = ""
        fresh.connect(account) { message = $0 }
        try await until { !fresh.connecting && fresh.feeds.count == 3 && fresh.feeds.values.allSatisfy { $0.snapshot != nil } }
        precondition(fresh.canSearch && message == "Подключено.")
        let obstacle = folder.appending(path: "settings-\(UUID()).backup")
        try files.createDirectory(at: obstacle, withIntermediateDirectories: false)
        precondition((try? fresh.eraseLocalData()) == nil)
        precondition(!fresh.canSearch && vault.account == nil && files.fileExists(atPath: obstacle.path))
        try files.removeItem(at: obstacle)
        try fresh.eraseLocalData()
        precondition(!files.fileExists(atPath: folder.path))
        let external = folder.appendingPathExtension("external")
        try files.createDirectory(at: external, withIntermediateDirectories: true)
        let saved = external.appending(path: "settings.json")
        try Data("unchanged".utf8).write(to: saved)
        try files.createSymbolicLink(at: folder, withDestinationURL: external)
        precondition((try? store.removeAppData()) == nil && files.fileExists(atPath: saved.path))
        print("Keychain retry, binding, cleanup, partial failure and clean reinstall OK")
    }

    private static func pagination() async throws {
        let server = Server()
        let api = server.client(account)
        let query = try Search("Queue: DEMO")
        for limit in [Int.min, -1, 0, 201, Int.max] {
            do {
                _ = try await api.load(query, limit: limit)
                preconditionFailure("Accepted invalid limit")
            } catch is DeskError {}
        }
        precondition(server.requests.isEmpty)
        for limit in [1, 50, 51, 100, 200] {
            let start = server.requests.count
            let snapshot = try await api.load(query, limit: limit)
            precondition(snapshot.issues.count == limit)
            precondition(server.requests.count - start == (limit + 49) / 50)
        }
        server.pages = .overlap
        let full = try await api.load(query, limit: 100)
        precondition(Set(full.issues.map(\.key)).count == 100)
        server.pages = .repeated
        let start = server.requests.count
        let partial = try await api.load(query, limit: 100)
        precondition(partial.issues.count == 50 && server.requests.count - start == 2)
    }

    private static func storage(_ folder: URL) async throws {
        let store = SettingsStore(folder: folder)
        try store.prepare()
        let files = FileManager.default
        let vault = TestVault()
        vault.account = account
        let settings = folder.appending(path: "settings.json")
        let legacy = folder.appending(path: "\(account.scope)-\(UUID()).json")
        let other = folder.appending(path: "other.json")
        let bad = Data("invalid".utf8)
        for url in [legacy, other, settings] { try bad.write(to: url) }
        let desk = Desk(folder: folder, vault: vault, client: Server().client)
        await desk.restoreConnection()
        precondition(desk.connection != nil && desk.recoveryNeeded && !desk.canSearch)
        precondition(!files.fileExists(atPath: legacy.path) && files.fileExists(atPath: other.path))
        desk.change { $0.interval = 300 }
        let contents = try Data(contentsOf: settings)
        precondition(contents == bad)
        desk.restoreDefaults()
        let backup = try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first { $0.pathExtension == "backup" }
        let saved = try Data(contentsOf: backup!)
        precondition(saved == bad && !desk.recoveryNeeded)
        var invalid = Preferences()
        invalid.columns[0].limit = 0
        try store.write(invalid)
        precondition((try? store.read()) == nil)
        invalid.columns[0].limit = 50
        invalid.columns[0].id = invalid.columns[1].id
        precondition((try? invalid.validate()) == nil)
        let moved = folder.appendingPathExtension("moved")
        try files.moveItem(at: folder, to: moved)
        try desk.disconnect()
        precondition(desk.cleanupNeeded && vault.account == nil)
        try files.moveItem(at: moved, to: folder)
        desk.retryCleanup()
        precondition(!desk.cleanupNeeded)
    }

    private static func editing(_ folder: URL) async throws {
        let desk = Desk(folder: folder, vault: TestVault(), client: Server().client)
        await desk.restoreConnection()
        desk.change { $0.columns.removeLast(); $0.columns[1].hidden = true }
        var draft = desk.prefs.columns[1]
        desk.change { $0.columns[1].hidden = false; $0.columns[0].hidden = true }
        draft.source = "?q=C%2B%2B%23test#extra"
        try desk.save(draft, creating: false)
        precondition(!desk.prefs.columns[1].hidden)
        let stored = try SettingsStore(folder: folder).read()!
        precondition(stored.columns[1].source == "?q=C%2B%2B%23test")
        desk.change { $0.columns[1].hidden = true }
        precondition(!desk.prefs.columns[1].hidden && desk.warning != nil)
        try desk.delete(draft.id)
        precondition((try? desk.save(draft, creating: false)) == nil)
        try desk.save(draft, creating: true)
        let before = desk.prefs.columns
        try FileManager.default.moveItem(at: folder, to: folder.appendingPathExtension("moved"))
        draft.name = "Changed"
        precondition((try? desk.save(draft, creating: false)) == nil)
        precondition((try? desk.delete(draft.id)) == nil)
        precondition(desk.prefs.columns == before)
    }

    private static func access(_ folder: URL) async throws {
        let server = Server()
        let vault = TestVault()
        vault.account = account
        let desk = Desk(folder: folder, vault: vault, client: server.client)
        await desk.restoreConnection()
        desk.change { $0.columns = Array($0.columns.prefix(1)) }
        let id = desk.prefs.columns[0].id
        try await until { desk.feeds[id]?.snapshot != nil }
        desk.refresh(dueOnly: true)
        precondition(desk.feeds[id]?.loading == false)
        for code in [500, 403, 200, 401] {
            server.status = code
            desk.refresh()
            try await until { desk.feeds[id]?.loading != true }
            precondition((desk.feeds[id]?.snapshot != nil) == (code == 200 || code == 500))
        }
        precondition(desk.accessExpired && !desk.canSearch && desk.feeds.isEmpty)
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        precondition(files == ["settings.json"])
        let restarted = Desk(folder: folder, vault: vault, client: server.client)
        await restarted.restoreConnection()
        precondition(restarted.feeds.isEmpty)
    }

    private static func unboundDefaults(_ folder: URL) async throws {
        let store = SettingsStore(folder: folder)
        try store.prepare()
        var saved = Preferences()
        saved.columns[0].width = 340
        saved.columns[1].hidden = true
        try store.write(saved)

        let server = Server()
        let vault = TestVault()
        vault.account = account
        let desk = Desk(folder: folder, vault: vault, client: server.client)
        await desk.restoreConnection()
        desk.refresh()
        try await until { desk.feeds.count == 2 && desk.feeds.values.allSatisfy { $0.snapshot != nil } }
        let bound = try store.read()
        precondition(desk.canSearch && bound?.owner == account.scope && bound?.columns == saved.columns)

        var differentAccount = account
        differentAccount.scope = UUID()
        vault.account = differentAccount
        let restart = Desk(folder: folder, vault: vault, client: server.client)
        await restart.restoreConnection()
        restart.refresh()
        precondition(restart.needsBinding && restart.feeds.isEmpty)
    }

    private static func profiles(_ folder: URL) async throws {
        let server = Server()
        let vault = TestVault()
        vault.account = account
        let store = SettingsStore(folder: folder)
        try store.prepare()
        var legacy = Preferences()
        legacy.columns = [Column(group: UUID(), name: "Test", source: "Queue: DEMO")]
        try store.write(legacy)
        let desk = Desk(folder: folder, vault: vault, client: server.client)
        await desk.restoreConnection()
        desk.refresh()
        precondition(desk.needsBinding && server.requests.isEmpty && desk.feeds.isEmpty)
        desk.bindColumns(useDefaults: false)
        try await until { desk.feeds.values.first?.snapshot != nil }
        desk.connect(account) { _ in }
        try await until { !desk.connecting && desk.feeds.values.first?.snapshot != nil }
        precondition(desk.connection?.scope == account.scope)
        let count = server.searches.count
        server.user = 2
        desk.connect(account) { _ in }
        try await until { !desk.connecting }
        precondition(desk.needsBinding && desk.feeds.isEmpty)
        var other = account
        other.org = "OTHER"
        other.cloud = true
        desk.connect(other) { _ in }
        try await until { !desk.connecting }
        desk.refresh()
        desk.checkQuery(legacy.columns[0])
        precondition(!desk.testing && desk.needsBinding && server.searches.count == count)
        let restart = Desk(folder: folder, vault: vault, client: server.client)
        await restart.restoreConnection()
        precondition(restart.needsBinding)
        restart.bindColumns(useDefaults: true)
        try await until { restart.feeds.count == 3 && restart.feeds.values.allSatisfy { $0.snapshot != nil } }
        for request in server.searches.dropFirst(count) {
            precondition(request.value(forHTTPHeaderField: "X-Cloud-Org-ID") == "OTHER")
            precondition(!String(decoding: request.httpBody!, as: UTF8.self).contains("DEMO"))
        }
    }

    private static func cancellation(_ folder: URL) async throws {
        let server = Server()
        let vault = TestVault()
        vault.account = account
        let desk = Desk(folder: folder, vault: vault, client: server.client)
        await desk.restoreConnection()
        let col = desk.prefs.columns[0]
        desk.refresh()
        try await until { desk.feeds.values.allSatisfy { $0.snapshot != nil } }
        server.hold = true
        desk.refresh(col.id)
        try await until { server.waiting != nil }
        desk.change { $0.columns[0].hidden = true }
        server.release()
        precondition(desk.feeds[col.id] == nil)
        server.hold = true
        desk.checkQuery(desk.prefs.columns[1])
        try await until { server.waiting != nil }
        try desk.disconnect()
        server.release()
        server.hold = true
        desk.connect(account) { _ in preconditionFailure("Cancelled connection completed") }
        try await until { server.waiting != nil }
        desk.cancelVerification()
        server.release()
        try await Task.sleep(for: .milliseconds(50))
        precondition(vault.account == nil && desk.feeds.isEmpty && desk.previewMessage.isEmpty && !desk.testing)
    }
}
