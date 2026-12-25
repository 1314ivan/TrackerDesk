import SwiftUI
import AppKit
import ServiceManagement

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let desk = Desk()
    private var panels = [UUID: Panel]()
    private var status: NSStatusItem!
    private var settings: NSWindow?
    private var editor: NSWindow?
    private var logWindow: NSWindow?
    private var timer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        let main = NSMenu()
        let edit = NSMenu()
        for (name, action, key) in [("Отменить","undo:","z"),("Вырезать","cut:","x"),("Скопировать","copy:","c"),
                                    ("Вставить","paste:","v"),("Выбрать всё","selectAll:","a")] {
            edit.addItem(withTitle: name, action: NSSelectorFromString(action), keyEquivalent: key)
        }
        main.addItem(withTitle: "Правка", action: nil, keyEquivalent: "").submenu = edit
        NSApp.mainMenu = main
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        status.button?.image = NSImage(systemSymbolName: "rectangle.split.3x1", accessibilityDescription: "TrackerDesk")
        status.button?.toolTip = "TrackerDesk · задачи Яндекс Трекера"
        let menu = NSMenu()
        func add(_ name: String, _ action: Selector, _ key: String = "") {
            menu.addItem(withTitle: name, action: action, keyEquivalent: key).target = self
        }
        add("Показать панели", #selector(show))
        add("Скрыть панели", #selector(hide))
        add("Обновить всё", #selector(refresh), "r")
        menu.addItem(.separator())
        add("Добавить доску…", #selector(newBoard))
        add("Новый виджет…", #selector(newPanel))
        add("Настройки…", #selector(configure), ",")
        add("Журнал событий…", #selector(showEventLog), "l")
        menu.addItem(.separator())
        add("Завершить TrackerDesk", #selector(quit), "q")
        status.menu = menu
        desk.showLog = { [weak self] in self?.showEventLog() }
        desk.editBoard = { [weak self] anchor, existing in self?.editBoard(anchor, existing: existing) }
        desk.createRow = { [weak self] anchor in
            self?.edit(Column(group: UUID(), name: "Новая колонка", source: ""), placement: RowPlacement(anchor: anchor))
        }
        desk.layout = { [weak self] in self?.layout() }
        desk.closeEditor = { [weak self] in self?.editor?.close() }
        desk.edit = { [weak self] column in
            if let column { self?.edit(column) } else { self?.configure() }
        }
        layout()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.desk.refresh(dueOnly: true) }
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(refresh),
            name: NSWorkspace.didWakeNotification, object: nil)
        Task {
            await desk.restoreConnection()
            refresh()
            if !desk.canSearch || desk.cleanupNeeded { configure() }
        }
    }

    private func create(group: UUID, size: NSSize, sizing: String) -> Panel {
        let panel = Panel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .resizable],
                          backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.acceptsMouseMovedEvents = true
        panel.minSize = NSSize(width: 266, height: 245)
        panel.title = "TrackerDesk"
        let board = Board(desk: desk, group: group) { [weak panel] in panel?.orderOut(nil) }
        let host = NSHostingView(rootView: board)
        host.sizingOptions = []
        panel.contentView = host
        panel.center()
        if let screen = panel.screen {
            let frame = screen.visibleFrame
            let offset = CGFloat(panels.count % 5) * 32
            panel.setFrameTopLeftPoint(NSPoint(x: frame.minX + 28 + offset, y: frame.maxY - 30 - offset))
        }
        panel.setFrameAutosaveName("TrackerDesk-\(group)")
        panel.sizing = sizing
        return panel
    }

    private func layout() {
        let groups = Dictionary(grouping: desk.prefs.columns.filter { !$0.hidden }) { desk.prefs.window(for: $0.group) }
        for id in Array(panels.keys) where groups[id] == nil { panels.removeValue(forKey: id)?.close() }
        for (id, members) in groups {
            let bounds = panels[id]?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
            let widths = Dictionary(grouping: members, by: \.group).values.map { row in
                row.reduce(20.0) { $0 + $1.width } + Double(row.count - 1) * 14
            }
            let width = widths.max() ?? 320
            let size = NSSize(width: min(width, bounds.width - 50), height: min(590, bounds.height - 70))
            let fresh = panels[id] == nil
            let sizing = members.map(\.sizingKey).joined()
            let panel = panels[id] ?? create(group: id, size: size, sizing: sizing)
            panels[id] = panel
            if sizing != panel.sizing {
                panel.sizing = sizing
                var frame = panel.frame
                frame.size.width = size.width
                frame.origin.x = max(bounds.minX, min(frame.minX, bounds.maxX - size.width))
                panel.setFrame(frame, display: true)
            }
            panel.pinned = desk.prefs.floating
            panel.level = panel.pinned ? .floating : (panel.isKeyWindow ? .normal : panel.desktop)
            panel.collectionBehavior = Panel.behavior(allSpaces: desk.prefs.spaces)
            panel.hasShadow = !desk.prefs.useGlass
            switch desk.prefs.useGlass ? "Тёмная" : desk.prefs.theme {
            case "Светлая": panel.appearance = NSAppearance(named: .aqua)
            case "Тёмная": panel.appearance = NSAppearance(named: .darkAqua)
            default: panel.appearance = nil
            }
            if fresh { panel.orderFrontRegardless() }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show()
        return true
    }

    @objc func show() {
        // The key window can still be on the previous display when the menu is clicked.
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(pointer, $0.frame, false) } ?? NSScreen.main
        let primary = panels.values.first(where: { $0.isKeyWindow }) ?? panels.values.first
        for panel in panels.values { panel.reveal(on: screen) }
        NSApp.activate()
        primary?.makeKeyAndOrderFront(nil)
        desk.eventLog.record(.panels, primary == nil ? "Нет панелей для показа" : "Панели показаны на текущем экране")
    }
    func applicationDidResignActive(_ notification: Notification) {
        for panel in panels.values where !panel.pinned { panel.level = panel.desktop }
    }
    @objc func hide() {
        panels.values.forEach { $0.orderOut(nil) }
        desk.eventLog.record(.panels, "Панели скрыты")
    }
    @objc func refresh() { desk.refresh() }
    @objc func quit() { NSApp.terminate(nil) }
    @objc func newPanel() { edit(Column(group: UUID(), name: "Новая колонка", source: "")) }

    private func window<V: View>(_ title: String, height: CGFloat, _ view: V) -> NSWindow {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: min(height, (NSScreen.main?.visibleFrame.height ?? 800) - 60)),
                           styleMask: [.titled,.closable,.resizable], backing: .buffered, defer: false)
        win.delegate = self
        win.title = title
        win.minSize = NSSize(width: 465, height: 380)
        win.isReleasedWhenClosed = false
        win.level = .floating
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        win.contentView = host
        win.center()
        return win
    }
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === settings {
            desk.settingsClosed()
            settings = nil
        } else if window === logWindow {
            logWindow = nil
        } else if window === editor {
            desk.cancelPreview()
            editor = nil
        }
    }

    private func eraseAndQuit() throws {
        guard let id = Bundle.main.bundleIdentifier else { throw DeskError("Не удалось определить приложение.") }
        guard NSRunningApplication.runningApplications(withBundleIdentifier: id).count <= 1 else {
            throw DeskError("Сначала завершите другие запущенные копии TrackerDesk.")
        }
        let login = SMAppService.mainApp
        if login.status == .enabled || login.status == .requiresApproval {
            try login.unregister()
        }
        try desk.eraseLocalData()
        timer?.invalidate()
        for panel in panels.values {
            panel.setFrameAutosaveName("")
            panel.close()
        }
        panels.removeAll()
        UserDefaults.standard.removePersistentDomain(forName: id)
        quit()
    }

    @objc func showEventLog() {
        if logWindow == nil {
            logWindow = window("TrackerDesk · Журнал событий", height: 560, EventLogView(log: desk.eventLog))
        }
        NSApp.activate()
        logWindow?.makeKeyAndOrderFront(nil)
    }

    @objc func configure() {
        if settings?.isVisible != true {
            let view = SettingsView(desk: desk) { [weak self] in try self?.eraseAndQuit() }
            settings = window("TrackerDesk · Настройки", height: 620, view)
        }
        NSApp.activate()
        settings?.makeKeyAndOrderFront(nil)
    }
    @objc func newBoard() { editBoard(nil, existing: nil) }

    private func editBoard(_ anchor: UUID?, existing: PanelRow?) {
        guard desk.canSearch else { configure(); return }
        if editor?.isVisible != true {
            let view = BoardEditor(desk: desk, existing: existing, close: { [weak self] in self?.editor?.close() },
                                   placement: RowPlacement(anchor: anchor))
            editor = window(existing == nil ? "Добавить доску" : "Выбрать колонки", height: 680, view)
        }
        NSApp.activate()
        editor?.makeKeyAndOrderFront(nil)
    }

    private func edit(_ column: Column, placement: RowPlacement? = nil) {
        guard !desk.readingCredentials, desk.credentialError == nil, !desk.recoveryNeeded, !desk.needsBinding else {
            configure()
            return
        }
        if editor?.isVisible != true {
            let view = Editor(desk: desk, col: column, creating: !desk.prefs.columns.contains { $0.id == column.id },
                              close: { [weak self] in self?.editor?.close() },
                              placement: placement ?? RowPlacement(anchor: nil), rowName: placement == nil ? nil : "")

            editor = window("TrackerDesk · Колонка", height: 735, view)
        }
        NSApp.activate()
        editor?.makeKeyAndOrderFront(nil)
    }
}

@main struct TrackerDesk {
    @MainActor static func main() {
        if CommandLine.arguments.contains("--import-env") {
            Task { await importConnection() }
            dispatchMain()
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        // Start AppKit outside an async main-actor job so it can run startup tasks.
        withExtendedLifetime(delegate) { app.run() }
    }

    @MainActor private static func importConnection() async -> Never {
        do {
            let vault = Vault()
            guard try await vault.read() == nil else { throw DeskError("Подключение уже сохранено.") }
            let env = ProcessInfo.processInfo.environment
            var connection = Connection(org: env["TRACKER_ORG_ID"] ?? env["TRACKER_CLOUD_ORG_ID"] ?? "",
                                        cloud: env["TRACKER_ORG_ID"] == nil, token: env["TRACKER_TOKEN"] ?? "")
            connection.userID = try await Tracker(connection: connection).verify()
            try vault.insert(connection)
            print("Подключение проверено и сохранено в Связке ключей.")
            exit(0)
        } catch {
            print(error.localizedDescription)
            exit(1)
        }
    }
}
