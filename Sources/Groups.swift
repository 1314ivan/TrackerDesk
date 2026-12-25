import Foundation

struct TrackerBoard: Decodable, Identifiable, Equatable {
    let id: Int
    let name: String

    func matches(_ input: String) -> Bool {
        let term = input.trimmed
        if term.isEmpty { return true }
        if let number = Int(term) { return number == id }
        if let url = URLComponents(string: term), url.scheme == "https",
           ["tracker.yandex.ru", "tracker.yandex.com", "tracker.yandex.kz"].contains(url.host ?? "") {
            let path = url.path.split(separator: "/")
            return path.count >= 3 && path[0] == "agile" && path[1] == "board" && Int(path[2]) == id
        }
        return name.localizedCaseInsensitiveContains(term)
    }
}

struct BoardColumn: Decodable, Identifiable {
    let id: Int
    let name: String
    let statuses: [Ref]

    func source(boardID: Int) throws -> String {
        guard boardID > 0, !statuses.isEmpty else { throw DeskError("У колонки нет статусов.") }
        var conditions = ["boards=\(boardID)"]
        for status in statuses {
            guard let key = status.key, !key.trimmed.isEmpty, key != "any()",
                  let encoded = key.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else {
                throw DeskError("У колонки нет корректного статуса.")
            }
            conditions.append("status=" + encoded)
        }
        return conditions.joined(separator: "&")
    }
}

extension Tracker {
    func boards() async throws -> [TrackerBoard] {
        let size = 100
        var result = [TrackerBoard]()
        var cursor = 0
        while true {
            let page = "boards/_paginate?perPage=\(size)" + (cursor == 0 ? "" : "&id=\(cursor)")
            let (data, _) = try await request(page)
            guard let batch = try? JSONDecoder().decode([TrackerBoard].self, from: data) else {
                throw DeskError("Не удалось прочитать список досок.")
            }
            for board in batch {
                guard board.id > cursor, !board.name.trimmed.isEmpty else {
                    throw DeskError("Неверный порядок или название досок.")
                }
                result.append(board)
                cursor = board.id
            }
            if batch.count < size { break }
        }
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func boardColumns(_ boardID: Int) async throws -> [BoardColumn] {
        let (data, _) = try await request("boards/\(boardID)/columns")
        guard let columns = try? JSONDecoder().decode([BoardColumn].self, from: data),
              Set(columns.map(\.id)).count == columns.count,
              columns.allSatisfy({ $0.id > 0 && !$0.name.trimmed.isEmpty }) else {
            throw DeskError("Не удалось прочитать колонки доски.")
        }
        return columns
    }
}

enum BoardSyncMode: String, Codable, CaseIterable {
    case mirror = "Как на доске"
    case custom = "Свой набор"
}

struct PanelRow: Codable, Identifiable, Equatable {
    var id = UUID()
    var window: UUID
    var name: String
    var boardID: Int?
    var syncMode: BoardSyncMode?
    var knownColumnIDs: [Int]?
    var collapsed = false
    var height: Double?

    func mode(for current: [Column], available: [BoardColumn]) -> BoardSyncMode {
        if let syncMode { return syncMode }
        let matches = current.elementsEqual(available) { local, remote in
            local.boardColumnID == remote.id && local.name == remote.name
        }
        return matches ? .mirror : .custom
    }

    func members(_ prefs: Preferences) -> [Column] {
        prefs.columns.filter { $0.group == id }
    }
}

enum RowPosition: String, CaseIterable {
    case below = "Ниже"
    case above = "Выше"
    case separate = "В отдельном окне"
}

struct RowPlacement {
    var anchor: UUID?
    var position: RowPosition

    init(anchor: UUID?) {
        self.anchor = anchor
        position = anchor == nil ? .separate : .below
    }
}

extension Preferences {
    // Older files used the same ID for the column group and its window.
    var orderedRows: [PanelRow] {
        let ids = Set(columns.map(\.group))
        var result = (rows ?? []).filter { ids.contains($0.id) }
        var seen = Set(result.map(\.id))
        for col in columns where seen.insert(col.group).inserted {
            let title = col.name == "В работе" && columns.contains(where: {
                $0.group == col.group && $0.name == "Требуют внимания"
            }) ? "Мои задачи" : col.name
            result.append(PanelRow(id: col.group, window: col.group, name: title))
        }
        return result
    }

    var windowOrder: [UUID] {
        var seen = Set<UUID>()
        return orderedRows.map(\.window).filter { seen.insert($0).inserted }
    }

    func boardID(for group: UUID) -> Int? {
        rows?.first { $0.id == group }?.boardID
    }

    func mirrorsBoard(_ group: UUID) -> Bool {
        rows?.first { $0.id == group }?.syncMode == .mirror
    }

    func window(for group: UUID) -> UUID {
        rows?.first { $0.id == group }?.window ?? group
    }

    func visibleRows(in window: UUID) -> [PanelRow] {
        let visible = Set(columns.lazy.filter { !$0.hidden }.map(\.group))
        return orderedRows.filter { $0.window == window && visible.contains($0.id) }
    }

    mutating func insert(_ row: PanelRow, at placement: RowPlacement) throws {
        var ordered = orderedRows
        var newRow = row
        if placement.position == .separate {
            newRow.window = newRow.id
            ordered.append(newRow)
        } else {
            guard let index = ordered.firstIndex(where: { $0.id == placement.anchor }) else {
                throw DeskError("Выберите группу для размещения.")
            }
            newRow.window = ordered[index].window
            ordered.insert(newRow, at: placement.position == .above ? index : index + 1)
        }
        rows = ordered
    }
}

enum BoardUpdate {
    case synchronize
    case mirror
    case selected(Set<Int>)
}

extension Preferences {
    // Match by board column ID so a renamed column retains its local settings and feed.
    mutating func applyBoard(_ available: [BoardColumn], to rowID: UUID, update: BoardUpdate = .synchronize) throws {
        guard var ordered = rows, let index = ordered.firstIndex(where: { $0.id == rowID }),
              let boardID = ordered[index].boardID else { throw DeskError("Группа была удалена.") }
        var row = ordered[index]
        let current = row.members(self)
        let ids = available.map(\.id)
        guard Set(ids).count == ids.count else { throw DeskError("Повторяющиеся ID колонок.") }
        let remote = Dictionary(uniqueKeysWithValues: available.map { ($0.id, $0) })
        let localIDs = current.compactMap(\.boardColumnID)
        var desired: [Int]
        switch update {
        case .synchronize:
            row.syncMode = row.mode(for: current, available: available)
            if row.syncMode == .custom && row.knownColumnIDs == nil { row.knownColumnIDs = ids }
            desired = row.syncMode == .mirror ? ids : localIDs
        case .mirror:
            row.syncMode = .mirror
            row.knownColumnIDs = nil
            desired = ids
        case .selected(let selection):
            guard !selection.isEmpty, selection.isSubset(of: ids) else {
                throw DeskError("Выберите доступные колонки.")
            }
            row.syncMode = .custom
            row.knownColumnIDs = ids
            desired = localIDs.filter(selection.contains) + ids.filter { selection.contains($0) && !localIDs.contains($0) }
        }
        // Keep a recoverable row if the board temporarily has no status columns.
        if desired.isEmpty { desired = localIDs }
        var updated = try desired.enumerated().map { position, id in
            let previous = current.first { $0.boardColumnID == id }
            guard let item = remote[id] else {
                guard var missing = previous else { throw DeskError("Не найдена колонка доски.") }
                missing.unavailable = true
                return missing
            }
            var column = previous ?? Column(group: rowID, name: item.name, source: "",
                                             tint: Tint.allCases[position % Tint.allCases.count])
            column.boardColumnID = id
            column.unavailable = nil
            column.source = try item.source(boardID: boardID)
            if row.syncMode == .mirror { column.name = item.name }
            return column
        }
        if updated.allSatisfy(\.hidden), !updated.isEmpty, current.contains(where: { !$0.hidden }) {
            updated[0].hidden = false
        }
        ordered[index] = row
        rows = ordered
        if updated != current {
            let start = columns.firstIndex { $0.group == rowID } ?? columns.endIndex
            columns.removeAll { $0.group == rowID }
            columns.insert(contentsOf: updated, at: start)
        }
    }
}

extension Desk {
    func saveBoard(_ board: TrackerBoard, columns: [BoardColumn], placement: RowPlacement,
                   editing: PanelRow? = nil, selection: Set<Int>? = nil) throws {
        let supported = columns.filter { !$0.statuses.isEmpty }
        guard canSearch, !supported.isEmpty else {
            throw DeskError("Выберите колонки доступной доски.")
        }
        var next = prefs
        let id = editing?.id ?? UUID()
        if let editing {
            guard next.orderedRows.contains(where: { $0.id == editing.id && $0.boardID == board.id })
            else { throw DeskError("Группа была удалена.") }
        } else {
            let row = PanelRow(id: id, window: id, name: board.name, boardID: board.id)
            try next.insert(row, at: placement)
        }
        try next.applyBoard(supported, to: id, update: selection.map(BoardUpdate.selected) ?? .mirror)
        try commit(next, refreshAfterCommit: false)
        boardSaved(board.id, rowID: id)
    }

    func updateRow(_ id: UUID, _ update: (inout PanelRow) -> Void) {
        change { prefs in
            var rows = prefs.orderedRows
            guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
            update(&rows[index])
            prefs.rows = rows
        }
    }

    func moveRow(_ row: PanelRow, to target: UUID) {
        change { prefs in
            var rows = prefs.orderedRows
            guard let from = rows.firstIndex(where: { $0.id == row.id }),
                  let to = rows.firstIndex(where: { $0.id == target && $0.window == row.window }) else { return }
            rows.insert(rows.remove(at: from), at: to)
            prefs.rows = rows
        }
    }

    func join(_ row: PanelRow, below target: PanelRow) {
        var next = prefs
        var rows = next.orderedRows
        guard let from = rows.firstIndex(where: { $0.id == row.id }) else { return }
        var moved = rows.remove(at: from)
        guard let to = rows.firstIndex(where: { $0.id == target.id }) else { return }
        moved.window = rows[to].window
        moved.height = nil
        rows.insert(moved, at: to + 1)
        next.rows = rows
        do { try commit(next) }
        catch { warning = error.localizedDescription }
    }

    func deleteRow(_ id: UUID) {
        change { prefs in prefs.columns.removeAll { $0.group == id } }
    }
}
