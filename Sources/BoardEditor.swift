import SwiftUI

struct PlacementPicker: View {
    let prefs: Preferences
    private var rows: [PanelRow] { prefs.orderedRows }
    @Binding var placement: RowPlacement

    var body: some View {
        Section("Расположение группы") {
            Picker("Добавить", selection: $placement.position) {
                ForEach(RowPosition.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden()
            if placement.position != .separate {
                Picker("Группа", selection: $placement.anchor) {
                    ForEach(rows) { row in
                        let windows = prefs.windowOrder
                        let number = (windows.firstIndex(of: row.window) ?? 0) + 1
                        Text(windows.count > 1 ? "Окно \(number) · \(row.name)" : row.name).tag(Optional(row.id))
                    }
                }
            }
        }
        .onAppear { if placement.anchor == nil { placement.anchor = rows.first?.id } }
    }
}

struct BoardEditor: View {
    @ObservedObject var desk: Desk
    let existing: PanelRow?
    let close: () -> Void
    @LocalState var placement: RowPlacement
    @LocalState private var boards = [TrackerBoard]()
    @LocalState private var filter = ""
    @LocalState private var board: TrackerBoard?
    @LocalState private var columns = [BoardColumn]()
    @LocalState private var mode = BoardSyncMode.mirror
    @LocalState private var selected = Set<Int>()
    @LocalState private var message = ""
    @LocalState private var loading = true
    @LocalState private var reload = UUID()

    private var matches: [TrackerBoard] { boards.filter { $0.matches(filter) } }
    private var supported: [BoardColumn] { columns.filter { !$0.statuses.isEmpty } }

    private func select(_ item: TrackerBoard?) {
        guard board != item else { return }
        columns = []
        selected = []
        message = ""
        loading = item != nil
        board = item
    }

    private func loadBoards() async {
        loading = true
        message = ""
        do {
            boards = try await desk.catalog { try await $0.boards() }
            desk.eventLog.record(.boards, boards.isEmpty ? "Список досок пуст" : "Список досок загружен")
            loading = false
            if let id = existing?.boardID {
                guard let found = boards.first(where: { $0.id == id }) else {
                    throw DeskError("Нет доступа к этой доске или она удалена.")
                }
                select(found)
            } else if matches.count == 1 { select(matches[0]) }
        } catch {
            if Task.isCancelled { return }
            desk.eventLog.record(.boards, "Не удалось получить доску", error: error)
            message = error.localizedDescription
            loading = false
        }
    }

    private func loadColumns(_ id: Int) async {
        do {
            let result = try await desk.catalog { try await $0.boardColumns(id) }
            guard board?.id == id else { return }
            columns = result
            desk.eventLog.record(.boards, supported.isEmpty ? "Нет доступных колонок" : "Колонки доски загружены")
            let ids = Set(supported.map(\.id))
            if let existing {
                let current = existing.members(desk.prefs)
                mode = existing.mode(for: current, available: supported)
                selected = ids.intersection(current.compactMap(\.boardColumnID))
            } else {
                mode = .mirror
                selected = ids
            }
            if ids.isEmpty { message = "На доске нет доступных колонок по статусам." }
        } catch {
            if Task.isCancelled || board?.id != id { return }
            desk.eventLog.record(.boards, "Не удалось получить колонки доски", error: error)
            message = error.localizedDescription
        }
        loading = false
    }

    private var boardPicker: some View {
        Section("Доска Трекера") {
            if existing == nil {
                TextField("Название, ID или ссылка на доску", text: $filter)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: filter) { select(matches.count == 1 ? matches.first : nil) }
                if !matches.isEmpty {
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(matches) { item in
                                Button { select(item) } label: {
                                    HStack {
                                        Image(systemName: board == item ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(board == item ? Color.accentColor : .secondary)
                                        Text(item.name).lineLimit(1)
                                        Spacer()
                                        Text("№ \(item.id)").foregroundStyle(.secondary)
                                    }.padding(6).contentShape(Rectangle())
                                    .background(Color.accentColor.opacity(board == item ? 0.1 : 0), in: RoundedRectangle(cornerRadius: 6))
                                }.buttonStyle(.plain)
                            }
                        }
                    }.frame(height: min(120, CGFloat(matches.count) * 32))
                } else if !loading && message.isEmpty {
                    Text("Доски не найдены. Проверьте название или доступ.").foregroundStyle(.secondary)
                }
            } else if let board {
                Text("\(board.name) · № \(board.id)").bold()
            }
            if loading { ProgressView().controlSize(.small) }
        }
    }

    private var selectionSection: some View {
        let custom = mode == .custom
        let available = Set(supported.map(\.id))
        let missing = existing?.members(desk.prefs).filter { !available.contains($0.boardColumnID ?? -1) } ?? []
        return Section("Колонки по статусам · \(custom ? selected.count : available.count) из \(available.count)") {
            Picker("Синхронизация", selection: $mode) {
                ForEach(BoardSyncMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden()
            Text(custom ? "Вы выбираете колонки. Статусы обновляются автоматически, о новых колонках сообщим в группе."
                        : "Состав, названия, порядок и статусы следуют за доской. Для ручного выбора нажмите «Свой набор».")
                .font(.caption).foregroundStyle(.secondary)
            if custom {
                if !missing.isEmpty {
                    Text("Больше недоступны на доске: \(missing.map(\.name).joined(separator: ", ")). При сохранении они исчезнут из группы. Отметьте другие колонки для замены.")
                        .font(.callout).foregroundStyle(.orange)
                }
                HStack {
                    Button("Выбрать все") { selected = available }
                    Button("Снять все") { selected.removeAll() }
                }
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), alignment: .leading)], spacing: 10) {
                ForEach(supported) { item in
                    if custom {
                        let added = existing?.knownColumnIDs?.contains(item.id) == false
                        Toggle(added ? "\(item.name) · новая" : item.name, isOn: Binding(get: { selected.contains(item.id) }, set: { on in
                            if on { selected.insert(item.id) } else { selected.remove(item.id) }
                        })).toggleStyle(.checkbox)
                    } else {
                        Label(item.name, systemImage: "checkmark").foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                boardPicker
                if !columns.isEmpty { selectionSection }
                if existing == nil {
                    PlacementPicker(prefs: desk.prefs, placement: $placement)
                }
            }.formStyle(.grouped)
            Divider()
            if !message.isEmpty {
                HStack {
                    Text(message).foregroundStyle(.red)
                    Button("Повторить") { select(nil); boards = []; reload = UUID() }
                }.padding(.horizontal)
            }
            HStack {
                Button("Отмена", action: close).keyboardShortcut(.cancelAction)
                Spacer()
                Button(existing != nil ? "Сохранить" : placement.position == .separate ? "Создать виджет" : "Добавить группу") {
                    guard let board else { return }
                    do {
                        try desk.saveBoard(board, columns: supported, placement: placement,
                                           editing: existing, selection: mode == .custom ? selected : nil)
                        close()
                    } catch {
                        desk.eventLog.record(.boards, "Группа не сохранена", error: error)
                        message = error.localizedDescription
                    }
                }.keyboardShortcut(.defaultAction).disabled(loading || supported.isEmpty || (mode == .custom && selected.isEmpty) || !desk.canSearch)
            }.padding()
        }
        .task(id: reload) { await loadBoards() }
        .task(id: board?.id) { if let id = board?.id { await loadColumns(id) } }
    }
}
