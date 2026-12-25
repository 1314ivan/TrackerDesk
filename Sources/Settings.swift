import SwiftUI
import ServiceManagement

struct IntervalPicker: View {
    @Binding var seconds: Int
    var individual = false
    var body: some View {
        Picker("Обновлять", selection: $seconds) {
            if individual { Text("Как в общих настройках").tag(0) }
            ForEach(Preferences.intervals, id: \.self) { value in
                Text(value < 60 ? "Каждые \(value) сек." : "Раз в \(value / 60) мин.").tag(value)
            }
        }
    }
}

private struct QueuePicker: View {
    @ObservedObject var desk: Desk
    @Binding var selection: String?
    @LocalState private var queues = [TrackerQueue]()
    @LocalState private var loading = false
    @LocalState private var errorMessage = ""
    @LocalState private var reload = UUID()

    var body: some View {
        HStack {
            Picker("Очередь", selection: $selection) {
                Text("Все очереди").tag(String?.none)
                if let selection, !queues.contains(where: { $0.key == selection }) {
                    Text(selection).tag(Optional(selection))
                }
                ForEach(queues, id: \.key) { queue in
                    Text("\(queue.key) · \(queue.name)").tag(Optional(queue.key))
                }
            }.pickerStyle(.menu)
            if loading {
                ProgressView().controlSize(.small)
            } else {
                Button("Обновить список очередей", systemImage: "arrow.clockwise") {
                    reload = UUID()
                }.labelStyle(.iconOnly).buttonStyle(.borderless).help("Обновить список очередей")
            }
        }
        .task(id: reload) {
            loading = true
            errorMessage = ""
            defer { if !Task.isCancelled { loading = false } }
            do {
                let result = try await desk.availableQueues()
                try Task.checkCancellation()
                queues = result
                if queues.isEmpty { errorMessage = "Нет доступных очередей." }
            } catch {
                if !Task.isCancelled { errorMessage = error.localizedDescription }
            }
        }
        if !errorMessage.isEmpty {
            Text(errorMessage).font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct Editor: View {
    @ObservedObject var desk: Desk
    @LocalState var col: Column
    let creating: Bool
    let close: () -> Void
    @LocalState private var message = ""
    @LocalState private var deleting = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Колонка") {
                    TextField("Название", text: $col.name)
                    HStack {
                        Text("Цвет")
                        Spacer()
                        ForEach(Tint.allCases, id: \.self) { tint in
                            Button { col.tint = tint } label: {
                                Circle().fill(tint.color).frame(width: 21, height: 21)
                                    .overlay { if col.tint == tint { Image(systemName: "checkmark").bold().foregroundStyle(.white) } }
                            }.buttonStyle(.plain)
                        }
                    }
                    Picker("Панель", selection: $col.group) {
                        ForEach(desk.prefs.columns.filter { item in
                            desk.prefs.columns.first(where: { $0.group == item.group })?.id == item.id
                        }) { first in
                            Text("С «\(first.name)»").tag(first.group)
                        }
                        if !desk.prefs.columns.contains(where: { $0.group == col.group }) {
                            Text("Отдельное окно").tag(col.group)
                        }
                    }
                    if desk.prefs.columns.contains(where: { $0.group == col.group && $0.id != col.id }) {
                        Button("Вынести в отдельное окно") { col.group = UUID() }
                    }
                    HStack {
                        Text("Ширина")
                        Slider(value: $col.width, in: 250...600, step: 10)
                        Text("\(Int(col.width)) пт").monospacedDigit()
                    }
                }
                Section("Ссылка на поиск, запрос, ID фильтра или JSON 2.0") {
                    QueuePicker(desk: desk, selection: $col.queueKey)
                        .onChange(of: col.queueKey) { desk.cancelPreview(); message = "" }
                    Text("Чтобы показать всю очередь, выберите её и оставьте запрос пустым.")
                        .font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $col.source).font(.system(size: 12, design: .monospaced))
                        .frame(height: 60).onChange(of: col.source) { desk.cancelPreview(); message = "" }
                    HStack {
                        Button("Проверить запрос") { message = ""; desk.checkQuery(col) }.disabled(desk.testing)
                        if desk.testing { ProgressView().controlSize(.small) }
                        Text(desk.previewMessage).font(.caption).textSelection(.enabled).lineLimit(3)
                    }
                    Stepper("Загружать за раз · \(col.limit)", value: $col.limit, in: Tracker.limits)
                    IntervalPicker(seconds: $col.interval, individual: true)
                }
                Section("Поля карточки") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 3), spacing: 9) {
                        ForEach(Field.allCases, id: \.self) { field in
                            Toggle(field.rawValue, isOn: Binding(get: { col.fields.contains(field) }, set: { on in
                                if on { col.fields.insert(field) } else { col.fields.remove(field) }
                            })).toggleStyle(.checkbox)
                        }
                    }
                }
            }.formStyle(.grouped)
            Divider()
            if !message.isEmpty {
                Text(message).font(.callout).foregroundStyle(.red).padding(.horizontal)
            }
            HStack {
                if !creating && desk.prefs.columns.count > 1 {
                    Button("Удалить…", role: .destructive) { deleting = true }
                        .confirmationDialog("Удалить колонку «\(col.name)»? Задачи останутся в Трекере.", isPresented: $deleting) {
                            Button("Удалить колонку", role: .destructive) {
                                do {
                                    try desk.delete(col.id)
                                    close()
                                } catch { message = error.localizedDescription }
                            }
                        }
                }
                Spacer()
                Button("Отмена", action: close).keyboardShortcut(.cancelAction)
                Button("Сохранить") {
                    do {
                        try desk.save(col, creating: creating)
                        close()
                    } catch { message = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
                .disabled(col.name.trimmed.isEmpty || (!col.fields.contains(.title) && !col.fields.contains(.key)))
            }.padding()
        }
    }
}

struct SettingsView: View {
    @ObservedObject var desk: Desk
    let eraseAndQuit: () throws -> Void
    @LocalState private var erase = false
    @LocalState private var eraseError = ""
    @LocalState private var account = Connection()
    @LocalState private var message = ""
    @LocalState private var restore = false
    @LocalState private var transfer = false
    @LocalState private var disconnect = false
    @LocalState private var startup = SMAppService.mainApp.status == .enabled
    @LocalState private var loginError = ""
    @LocalState private var tab = 0

    private func pref<T>(_ key: WritableKeyPath<Preferences, T>) -> Binding<T> {
        Binding(get: { desk.prefs[keyPath: key] }, set: { value in desk.change { $0[keyPath: key] = value } })
    }

    private func connect() {
        var candidate = account
        candidate.org = candidate.org.trimmed
        candidate.token = candidate.token.trimmed
        if candidate.token.isEmpty { candidate.token = desk.connection?.token ?? "" }
        message = ""
        desk.connect(candidate) { result in
            account.token = ""
            message = result
        }
    }

    @ViewBuilder private var notices: some View {
        if desk.readingCredentials {
            ProgressView("Ожидаем ответ Связки ключей…").controlSize(.small)
        } else if let reason = desk.credentialError {
            Text(reason)
            Button("Повторить чтение Связки ключей") {
                Task {
                    await desk.restoreConnection()
                    desk.refresh()
                }
            }
        }
        if let warning = desk.warning {
            Text(warning).font(.callout).foregroundStyle(.red)
        }
        if desk.cleanupNeeded {
            Text("Не удалось удалить старый кэш задач. Проверьте права на папку TrackerDesk.")
            Button("Повторить очистку") { desk.retryCleanup() }
        }
        if desk.recoveryNeeded && !desk.readingCredentials && desk.credentialError == nil {
            Text("Не удалось прочитать настройки. Обновление приостановлено. Можно исправить файл и перезапустить приложение.")
            Button("Восстановить стандартные настройки…") { restore = true }
                .confirmationDialog("Сохранить резервную копию файла и восстановить стандартные настройки?", isPresented: $restore) {
                    Button("Создать копию и восстановить") { desk.restoreDefaults() }
                }
        } else if desk.accessExpired {
            Text("Задачи скрыты. Проверьте подключение на вкладке «Подключение».")
        } else if desk.needsBinding {
            Section("Выбор колонок") {
                Text("Поиск приостановлен. Использовать сохранённые запросы с текущим подключением или начать со стандартных колонок?")
                if let connection = desk.connection {
                    Text("Организация · " + connection.org).font(.caption)
                }
                Text(desk.prefs.columns.map(\.name).joined(separator: " · ")).font(.caption)
                Button("Использовать сохранённые запросы…") { transfer = true }
                    .confirmationDialog("Отправлять эти запросы в Трекер от имени текущего аккаунта?", isPresented: $transfer) {
                        Button("Подтвердить и загрузить задачи") { desk.bindColumns(useDefaults: false) }
                    }
                Button("Сохранить копию и начать со стандартных") { desk.bindColumns(useDefaults: true) }
            }.disabled(desk.connecting)
        }
    }

    var body: some View {
        TabView(selection: $tab) {
            Form {
                notices
                Section("Виджеты и группы") {
                    ForEach(Array(desk.prefs.columns.enumerated()), id: \.element.id) { index, col in
                        HStack {
                            Circle().fill(col.tint.color).frame(width: 9)
                            VStack(alignment: .leading) {
                                Text(col.name).fontWeight(.medium)
                                let members = desk.prefs.columns.filter { $0.group == col.group }
                                Text(members.count == 1 ? "Отдельное окно" : "Панель · " + members.map(\.name).joined(separator: " / "))
                                    .lineLimit(1).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            ActionIcon(icon: "chevron.up", label: "Выше") {
                                desk.change { $0.columns.swapAt(index, index - 1) }
                            }.disabled(index == 0)
                            ActionIcon(icon: "chevron.down", label: "Ниже") {
                                desk.change { $0.columns.swapAt(index, index + 1) }
                            }.disabled(index == desk.prefs.columns.count - 1)
                            ActionIcon(icon: col.hidden ? "eye.slash" : "eye", label: col.hidden ? "Показать" : "Скрыть") {
                                desk.change { $0.columns[index].hidden.toggle() }
                            }.disabled(!col.hidden && desk.prefs.columns.filter { !$0.hidden }.count == 1)
                            Button("Изменить") { desk.edit(col) }
                        }
                    }
                    Button("＋ Новый виджет") { desk.edit(Column(group: UUID(), name: "Новая колонка", source: "")) }
                }.disabled(desk.recoveryNeeded || desk.needsBinding)
                Section("Оформление") {
                    Picker("Стиль", selection: pref(\.useGlass)) {
                        Text("Стекло").tag(true)
                        Text("Карточки").tag(false)
                    }.pickerStyle(.segmented)
                    if !desk.prefs.useGlass {
                        Picker("Тема", selection: pref(\.theme)) {
                            ForEach(["Системная", "Светлая", "Тёмная"], id: \.self) { Text($0) }
                        }
                    }
                    HStack {
                        Text("Плотность фона")
                        Slider(value: pref(\.opacity), in: 0.1...1, step: 0.02)
                        Text(desk.prefs.opacity.formatted(.percent)).monospacedDigit()
                    }
                    Toggle("Поверх других окон", isOn: pref(\.floating))
                    Toggle("На всех рабочих столах", isOn: pref(\.spaces))
                }
                Section("Работа приложения") {
                    IntervalPicker(seconds: pref(\.interval))
                    Toggle("Открывать при входе в macOS", isOn: Binding(get: { startup }, set: { enabled in
                        do {
                            if enabled { try SMAppService.mainApp.register() }
                            else { try SMAppService.mainApp.unregister() }
                            loginError = SMAppService.mainApp.status == .requiresApproval ? "Разрешите автозапуск в настройках macOS." : ""
                        } catch { loginError = error.localizedDescription }
                        startup = SMAppService.mainApp.status == .enabled
                    }))
                    if !loginError.isEmpty { Text(loginError).font(.caption) }
                }
            }.tabItem { Text("Панели") }.tag(0)
            Form {
                notices
                Section("Доступ к Яндекс Трекеру") {
                    Picker("Организация", selection: $account.cloud) {
                        Text("Яндекс 360").tag(false)
                        Text("Яндекс Cloud").tag(true)
                    }
                    TextField("ID организации", text: $account.org)
                    SecureField("OAuth-токен", text: $account.token, prompt: Text(desk.connection == nil ? "tracker:read" : "Оставьте пустым, чтобы сохранить текущий"))
                    HStack {
                        Button("Проверить и сохранить", action: connect).buttonStyle(.borderedProminent)
                        if desk.connecting { ProgressView().controlSize(.small) }
                        Spacer()
                        if desk.connection != nil {
                            Button("Отключить…") { disconnect = true }
                                .confirmationDialog("Удалить токен из Связки ключей и очистить кэш?", isPresented: $disconnect) {
                                    Button("Отключить", role: .destructive) {
                                        do {
                                            try desk.disconnect()
                                            account = Connection()
                                            message = "Токен удалён."
                                        } catch { message = error.localizedDescription }
                                    }
                                }
                        }
                    }
                    if !message.isEmpty && !desk.accessExpired { Text(message).font(.callout) }
                }.disabled(desk.connecting || desk.readingCredentials || desk.credentialError != nil)
                Text("Токен хранится в Связке ключей, запросы — в настройках на Mac. Карточки задач хранятся только в памяти.")
                Link("Как получить доступ к API", destination: URL(string: "https://yandex.ru/support/tracker/ru/api/access")!)
                Section("Данные на этом Mac") {
                    Button("Удалить все локальные данные…", role: .destructive) { erase = true }
                        .disabled(desk.readingCredentials || desk.connecting)
                        .confirmationDialog("Удалить данные TrackerDesk и завершить приложение?",
                                            isPresented: $erase, titleVisibility: .visible) {
                            Button("Удалить данные и выйти", role: .destructive) {
                                do { try eraseAndQuit() }
                                catch {
                                    startup = SMAppService.mainApp.status == .enabled
                                    eraseError = error.localizedDescription
                                    message = ""
                                    if desk.connection == nil { account = Connection() }
                                }
                            }
                            Button("Отмена", role: .cancel) {}
                        } message: {
                            Text("Будут удалены подключение из Связки ключей, колонки, запросы, настройки окон, резервные копии и старый кэш. Автозапуск отключится. Задачи в Трекере останутся. Отменить удаление нельзя.")
                        }
                    if !eraseError.isEmpty { Text(eraseError).foregroundStyle(.red) }
                }
            }.tabItem { Text("Подключение") }.tag(1)
        }.formStyle(.grouped).padding(10)
        .onChange(of: desk.connection?.scope, initial: true) {
            account.org = desk.connection?.org ?? ""
            account.cloud = desk.connection?.cloud ?? false
        }
        .onAppear { if !desk.canSearch { tab = 1 } }
    }
}
