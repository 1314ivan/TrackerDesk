import SwiftUI

struct ActionSettings: View {
    @ObservedObject var desk: Desk
    @LocalState private var project: ActionProject?
    @LocalState private var action: IssueAction?
    @LocalState private var removal: IssueAction?
    @LocalState private var canPaste = false

    var body: some View {
        Form {
            if let warning = desk.warning { Text(warning).foregroundStyle(.red) }
            Section("Проекты") {
                Text("По умолчанию проект доступен для всех задач. Если проектов несколько, выберите нужный в меню карточки.")
                    .foregroundStyle(.secondary)
                ForEach(desk.prefs.projects) { item in
                    HStack {
                        Text(item.queue ?? "Все задачи").fontWeight(.medium)
                        Text(item.path).lineLimit(1).truncationMode(.middle).help(item.path)
                        Spacer()
                        Button("Изменить") { project = item }
                        Button("Убрать", systemImage: "minus.circle") {
                            desk.change { $0.projects.removeAll { $0.id == item.id } }
                        }.labelStyle(.iconOnly).help("Убрать привязку папки")
                    }
                }
                Button("Добавить проект…", systemImage: "plus") {
                    project = ActionProject(path: "")
                }
            }
            Section("Действия в меню задачи") {
                Text("Добавьте команду для Codex или Codex CLI. Она появится при нажатии правой кнопкой мыши на карточку.")
                    .foregroundStyle(.secondary)
                ForEach(desk.prefs.actions) { item in
                    HStack {
                        Toggle(item.name, isOn: Binding(get: { item.enabled }, set: { enabled in
                            desk.change { prefs in
                                if let index = prefs.actions.firstIndex(where: { $0.id == item.id }) {
                                    prefs.actions[index].enabled = enabled
                                }
                            }
                        })).labelsHidden()
                        VStack(alignment: .leading) {
                            Text(item.name).lineLimit(1)
                            Text(item.target.rawValue + " · " + item.project.label)
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                        Button("Изменить") { action = item }
                        Menu {
                            Button("Дублировать") {
                                var copy = item
                                copy.id = UUID()
                                copy.name += " (копия)"
                                action = copy
                            }
                            Button("Удалить…", role: .destructive) { removal = item }
                        } label: { Image(systemName: "ellipsis.circle") }
                            .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Меню действия " + item.name)
                    }
                }
                Button("Добавить действие…", systemImage: "plus") { action = IssueAction() }
            }
            Section("Автовставка в Codex CLI") {
                if canPaste {
                    Label("Разрешена. Для отправки нажмите Enter.", systemImage: "checkmark.circle")
                } else {
                    Text("Пока вставляйте промпт через ⌘V. Для автовставки включите TrackerDesk в настройках доступа. Если его нет в списке, перетащите приложение из Finder.")
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("Настройки доступа…") { TerminalLauncher.openPasteSettings() }
                        Button("Показать в Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                        }
                    }
                }
            }
            Text("При запуске в Codex попадут промпт, подставленные данные задачи и путь к проекту. Не вставляйте секреты.")
                .font(.callout).foregroundStyle(.secondary)
        }
        .disabled(desk.recoveryNeeded || desk.needsBinding || desk.readingCredentials || desk.connecting)
        .onAppear { canPaste = CGPreflightPostEventAccess() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            canPaste = CGPreflightPostEventAccess()
        }
        .sheet(item: $project) { ProjectEditor(desk: desk, project: $0) }
        .sheet(item: $action) { ActionEditor(desk: desk, action: $0) }
        .confirmationDialog("Удалить действие «\(removal?.name ?? "")»?", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), titleVisibility: .visible, presenting: removal) { item in
            Button("Удалить действие", role: .destructive) {
                desk.change { $0.actions.removeAll { $0.id == item.id } }
            }
        }
    }
}

private struct ProjectEditor: View {
    @ObservedObject var desk: Desk
    @LocalState var project: ActionProject
    @LocalState private var checkMessage = ""
    @LocalState private var errorText = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Проект").font(.headline)
            FolderPicker(path: $project.path)
                .onChange(of: project.path) { checkMessage = ""; errorText = "" }
            HStack {
                Button("Проверить Codex CLI") {
                    do {
                        checkMessage = ""
                        checkMessage = try TerminalLauncher.check(project: project.path)
                        errorText = ""
                    } catch { errorText = error.localizedDescription }
                }.disabled(project.path.isEmpty)
                Text("Выберет открытую вкладку проекта или проверит версию в Терминале.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if !checkMessage.isEmpty { Text(checkMessage).foregroundStyle(.secondary) }
            Picker("Доступен для", selection: Binding(
                get: { project.queue != nil },
                set: { project.queue = $0 ? "" : nil }
            )) {
                Text("Все задачи").tag(false)
                Text("Одна очередь").tag(true)
            }.pickerStyle(.segmented)
            if let queue = project.queue {
                if desk.canSearch {
                    QueuePicker(desk: desk, selection: Binding(
                        get: { queue.isEmpty ? nil : queue },
                        set: { project.queue = $0 ?? "" }
                    ), emptyTitle: "Выберите очередь")
                }
                TextField("Ключ очереди", text: Binding(get: { queue }, set: { project.queue = $0 }),
                          prompt: Text("DEMO"))
            }
            if !errorText.isEmpty { Text(errorText).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Сохранить") {
                    project.queue = project.queue?.trimmed.uppercased()
                    var next = desk.prefs
                    if let index = next.projects.firstIndex(where: { $0.id == project.id }) {
                        next.projects[index] = project
                    } else { next.projects.append(project) }
                    do {
                        try desk.commit(next, refreshAfterCommit: false)
                        dismiss()
                    } catch { errorText = error.localizedDescription }
                }.keyboardShortcut(.defaultAction).disabled(project.path.isEmpty || project.queue?.trimmed.isEmpty == true)
            }
        }.padding(20).frame(width: 440)
    }
}

private struct FolderPicker: View {
    @Binding var path: String
    var body: some View {
        HStack {
            Image(systemName: "folder")
            Text(path.isEmpty ? "Папка проекта" : path).lineLimit(1).truncationMode(.middle).help(path)
            Spacer()
            Button("Выбрать…") {
                if let choice = chooseProject() { path = choice.path }
            }
        }
    }
}

private extension IssueAction.Project {
    var label: String {
        switch self {
        case .automatic: return "Автоматически"
        case .ask: return "Спрашивать при запуске"
        case .fixed(let path): return path
        }
    }
}

private struct ActionEditor: View {
    @ObservedObject var desk: Desk
    @LocalState var action: IssueAction
    @LocalState private var errorText = ""
    @LocalState private var textView = NSTextView()
    @Environment(\.dismiss) private var dismiss
    private let example = Issue(key: "DEMO-123", summary: "Добавить поиск по названию",
        priority: nil, status: Ref(key: "open", display: "Открыта"), assignee: nil, createdBy: nil,
        type: nil, queue: nil, deadline: nil, estimation: nil, updatedAt: nil, tags: nil)

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Действие в меню задачи").font(.headline)
            TextField("Название", text: $action.name, prompt: Text("Составить план"))
            Picker("Приложение", selection: $action.target) {
                ForEach(IssueAction.Target.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            Text(action.target == .cli
                 ? "Промпт копируется и вставляется в Codex CLI выбранного проекта. Для отправки нажмите Enter."
                 : "Codex откроет новый чат с черновиком. Отправьте его вручную.")
                .foregroundStyle(.secondary).font(.callout)
            Picker("Проект", selection: $action.project) {
                Text("Автоматически").tag(IssueAction.Project.automatic)
                Text("Спрашивать при запуске").tag(IssueAction.Project.ask)
                if case .fixed = action.project {
                    Text("Конкретная папка").tag(action.project)
                } else {
                    Text("Конкретная папка").tag(IssueAction.Project.fixed(""))
                }
            }
            if action.project == .automatic {
                Text("Если проект один, он откроется сразу. Если их несколько, выберите проект в меню карточки. Папку можно указать и при первом запуске.")
                    .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if case .fixed(let path) = action.project {
                FolderPicker(path: Binding(get: { path }, set: { action.project = .fixed($0) }))
            }
            Text("Промпт").font(.headline)
            PromptEditor(view: textView, prompt: $action.prompt)
                .frame(minHeight: 75, idealHeight: 110, maxHeight: 120)
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(.quaternary))
            Text("Вставить данные задачи в позицию курсора").font(.callout).foregroundStyle(.secondary)
            HStack {
                ForEach(PromptField.allCases, id: \.self) { field in
                    Button(field.label) {
                        textView.window?.makeFirstResponder(textView)
                        textView.insertText(field.rawValue, replacementRange: textView.selectedRange())
                    }.help(field.rawValue)
                }
            }.controlSize(.small)
            Text("Предпросмотр · DEMO-123").font(.headline)
            ScrollView {
                Text(action.prompt.isEmpty ? "Здесь появится готовый промпт" : action.render(for: example))
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 60).foregroundStyle(.secondary)
            if !errorText.isEmpty { Text(errorText).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Сохранить") {
                    action.name = action.name.trimmed
                    var next = desk.prefs
                    if let index = next.actions.firstIndex(where: { $0.id == action.id }) {
                        next.actions[index] = action
                    } else { next.actions.append(action) }
                    do {
                        try desk.commit(next, refreshAfterCommit: false)
                        dismiss()
                    } catch { errorText = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
                .disabled(action.name.trimmed.isEmpty || action.prompt.trimmed.isEmpty || action.project == .fixed(""))
            }
        }.padding(20).frame(width: 490)
    }
}

// NSTextView exposes the cursor and selection on macOS 14.
private struct PromptEditor: NSViewRepresentable {
    let view: NSTextView
    @Binding var prompt: String

    final class Coordinator: NSObject, NSTextViewDelegate {
        var prompt: Binding<String>
        init(_ prompt: Binding<String>) { self.prompt = prompt }
        func textDidChange(_ notification: Notification) {
            if let view = notification.object as? NSTextView { prompt.wrappedValue = view.string }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($prompt) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        view.isRichText = false
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.allowsUndo = true
        view.font = .systemFont(ofSize: 13)
        view.textContainerInset = NSSize(width: 4, height: 6)
        view.autoresizingMask = [.width]
        view.isVerticallyResizable = true
        view.textContainer?.widthTracksTextView = true
        view.string = prompt
        view.delegate = context.coordinator
        view.setAccessibilityLabel("Промпт")
        scroll.documentView = view
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {}
}
