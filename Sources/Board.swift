import SwiftUI

struct DragArea: NSViewRepresentable {
    final class Handle: NSView {
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }
    func makeNSView(context: Context) -> NSView { Handle() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct ActionIcon: View {
    let icon: String
    let label: String
    let action: () -> Void
    @LocalState private var hovered = false
    var body: some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 13, weight: .medium))
                .frame(width: 26, height: 26)
                .background(.primary.opacity(hovered ? 0.1 : 0), in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).help(label).accessibilityLabel(label).onHover { hovered = $0 }
    }
}

struct Card: View {
    let issue: Issue
    let column: Column
    let glass: Bool
    @LocalState private var hover = false
    @Environment(\.colorScheme) var scheme
    var priorityColor: Color {
        if glass && !hover { return .white.opacity(0.82) }
        switch issue.priority?.key {
        case "blocker", "critical": return .red
        case "major", "high": return .orange
        case "minor", "trivial", "low": return .green
        default: return .secondary
        }
    }

    private var rowFill: Color {
        if glass { return .white.opacity(hover ? 0.13 : 0) }
        if scheme == .dark { return .white.opacity(hover ? 0.14 : 0.075) }
        return .white.opacity(hover ? 1 : 0.82)
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    var body: some View {
        Button { NSWorkspace.shared.open(issue.url) } label: {
            VStack(alignment: .leading, spacing: glass ? 4 : 6) {
                if column.fields.contains(.key) || column.fields.contains(.priority) {
                    HStack(spacing: 7) {
                        if column.fields.contains(.key) {
                            Text(issue.key).font(.system(size: 11, weight: .semibold, design: glass ? .default : .monospaced))
                        }
                        Spacer(minLength: 0)
                        if column.fields.contains(.priority), let priority = issue.priority?.display {
                            if glass && ["blocker", "critical"].contains(issue.priority?.key ?? "") {
                                Image(systemName: "chevron.up.2").font(.system(size: 10, weight: .bold)).foregroundStyle(priorityColor)
                            } else {
                                Circle().fill(priorityColor).frame(width: 6, height: 6)
                            }
                            Text(priority).lineLimit(1).font(.system(size: 11))
                        }
                    }.foregroundStyle(glass ? Color.white.opacity(0.8) : Color.secondary)
                }
                if column.fields.contains(.title) {
                    Text(issue.summary).font(.system(size: 13, weight: glass ? .semibold : .medium))
                        .multilineTextAlignment(.leading).lineSpacing(1.5).lineLimit(4)
                }
                if column.fields.contains(.status), let status = issue.status?.display {
                    Text(status).font(.system(size: 11, weight: .medium)).lineLimit(1)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(glass ? Color.white.opacity(0.14) : column.tint.color.opacity(0.16), in: Capsule())
                }
                ForEach(Field.allCases.dropFirst(4).filter { column.fields.contains($0) }, id: \.self) { field in
                    if let text = field.value(issue), !text.isEmpty {
                        Text(text).font(.system(size: 11.5)).foregroundStyle(glass ? Color.white.opacity(0.8) : Color.secondary)
                            .lineLimit(2).help(field.rawValue)
                    }
                }
            }
            .padding(.horizontal, glass ? 8 : 12).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(rowFill, in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                if !glass {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(hover ? column.tint.color.opacity(0.65) : .primary.opacity(0.06))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(issue.key + " · " + issue.summary)
        .onHover { hover = $0 }
        .contextMenu {
            Button("Открыть в Трекере") { NSWorkspace.shared.open(issue.url) }
            Divider()
            Button("Скопировать ключ") { copy(issue.key) }
            Button("Скопировать название") { copy(issue.summary) }
            Button("Скопировать ссылку") { copy(issue.url.absoluteString) }
            Button("Скопировать ключ и название") { copy(issue.key + " " + issue.summary) }
        }
    }
}

private struct ColumnHeading: View {
    let column: Column
    let feed: Feed
    let glass: Bool
    var body: some View {
        HStack(spacing: 7) {
            if !glass { Circle().fill(column.tint.color).frame(width: 9, height: 9) }
            Text(column.name).font(.system(size: glass ? 15 : 14, weight: .semibold))
                .lineLimit(1).help(column.name)
            if let snapshot = feed.snapshot {
                Text("\(snapshot.total ?? snapshot.issues.count)").monospacedDigit()
                    .font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(glass ? Color.white.opacity(0.16) : column.tint.color.opacity(0.16), in: Capsule())
                    .fixedSize()
            }
            if feed.loading { ProgressView().controlSize(.small) }
        }
    }
}

private struct Lane: View {
    @ObservedObject var desk: Desk
    let column: Column
    let mergedHeader: Bool
    let showControls: Bool
    var glass: Bool { desk.prefs.useGlass }
    var feed: Feed { desk.feeds[column.id] ?? Feed() }

    var body: some View {
        let issues = feed.snapshot?.issues ?? []
        VStack(spacing: glass ? 2 : 8) {
            if !mergedHeader {
                HStack(spacing: 6) {
                    ColumnHeading(column: column, feed: feed, glass: glass)
                    Spacer(minLength: 1)
                    ActionIcon(icon: "slider.horizontal.3", label: "Настроить колонку") { desk.edit(column) }
                        .opacity(showControls ? 1 : 0).allowsHitTesting(showControls)
                }.padding(.horizontal, glass ? 9 : 5)
            }
            if let error = feed.error {
                Text(error).font(.caption).foregroundStyle(glass ? Color.white : Color.orange)
                    .lineLimit(3).help(error).padding(.horizontal, 8)
            }
            if !issues.isEmpty {
                ScrollView {
                    LazyVStack(spacing: glass ? 0 : 7) {
                        ForEach(issues) { issue in
                            if glass && issue.id != issues.first?.id {
                                Color.white.opacity(0.23).frame(height: 0.5).padding(.horizontal, 8)
                            }
                            Card(issue: issue, column: column, glass: glass)
                        }
                        if let snapshot = feed.snapshot, snapshot.hasNext {
                            if feed.loading {
                                ProgressView().controlSize(.small).padding(.vertical, 8)
                            } else if feed.error != nil {
                                Button("Повторить загрузку") {
                                    desk.loadMore(column.id, after: snapshot.loadedPages)
                                }
                            } else {
                                Color.clear.frame(height: 1)
                                    .onAppear { desk.loadMore(column.id, after: snapshot.loadedPages) }
                            }
                        }
                    }.padding(.horizontal, 2).padding(.bottom, 4)
                }.id(desk.searchTexts[column.group])
                .mask {
                    if glass {
                        VStack(spacing: 0) {
                            Color.black
                            LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 9)
                        }
                    } else { Color.black }
                }
            } else if feed.snapshot?.searchedCount != nil {
                VStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").font(.title2)
                    Text("Совпадений нет")
                }.foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: feed.error != nil ? "wifi.exclamationmark" : "tray").font(.title2)
                    Text(feed.loading ? "Загрузка…" : (feed.error == nil ? "Нет задач" : "Нет данных"))
                }.foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let snapshot = feed.snapshot {
                HStack(spacing: 3) {
                    Image(systemName: "clock")
                    Text(snapshot.time, format: .dateTime.hour().minute())
                        .help(snapshot.time.formatted())
                    Spacer(minLength: 1)
                    if let total = snapshot.total, snapshot.hasNext {
                        Text("\(issues.count) из \(total)")
                    } else if let count = snapshot.searchedCount {
                        Text("\(issues.count) из \(count)")
                    } else {
                        Text("Загружено · \(issues.count)")
                    }
                }
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(glass ? Color.white.opacity(0.78) : Color.secondary)
                .padding(.horizontal, glass ? 10 : 5).frame(height: 26)
            }
        }
    }
}

private struct GlassBackdrop: View {
    let density: Double
    @Environment(\.accessibilityReduceTransparency) var reduceTransparency
    @Environment(\.colorSchemeContrast) var contrast
    private let shape = RoundedRectangle(cornerRadius: 30, style: .continuous)
    var body: some View {
        let shade = Color(red: 0.055, green: 0.15, blue: 0.19)
        let opacity = contrast == .increased ? 0.76 : 0.27 + 0.42 * density
        ZStack {
            if reduceTransparency {
                shape.fill(shade)
            } else {
                if #available(macOS 26, *) {
                    Color.clear.glassEffect(.clear, in: shape)
                } else {
                    shape.fill(.ultraThinMaterial)
                }
                shape.fill(shade.opacity(opacity))
            }
            shape.strokeBorder(.white.opacity(0.26), lineWidth: 0.8)
        }
        .allowsHitTesting(false)
    }
}

struct Board: View {
    @ObservedObject var desk: Desk
    let group: UUID
    let dismiss: () -> Void
    @Environment(\.colorScheme) var scheme
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) var voiceOver
    @LocalState private var hovering = false
    @FocusState private var searchFocused: Bool

    private var searchText: Binding<String> {
        Binding(get: { desk.searchTexts[group] ?? "" }, set: { desk.search($0, in: group) })
    }

    private var columns: [Column] { desk.prefs.columns.filter { $0.group == group && !$0.hidden } }
    private var glass: Bool { desk.prefs.useGlass }
    private var showControls: Bool { !glass || hovering || voiceOver }
    private var single: Column? { glass && columns.count == 1 && desk.canSearch ? columns.first : nil }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").accessibilityHidden(true)
            TextField("Ключ или название", text: searchText)
                .textFieldStyle(.plain)
                .accessibilityLabel("Поиск по всем колонкам панели")
                .focused($searchFocused)
                .onExitCommand {
                    searchText.wrappedValue = ""
                    searchFocused = false
                }
            if !searchText.wrappedValue.isEmpty {
                Button {
                    searchText.wrappedValue = ""
                    searchFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill").frame(width: 20, height: 24)
                }.buttonStyle(.plain).help("Очистить поиск").accessibilityLabel("Очистить поиск")
            }
        }
        .font(.system(size: 12))
        .padding(.leading, 9).padding(.trailing, 4).frame(height: 27)
        .background(.primary.opacity(glass ? 0.12 : 0.07), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(glass ? Color.white.opacity(0.7) : Color.accentColor, lineWidth: searchFocused ? 1 : 0)
                .allowsHitTesting(false)
        }
    }

    private var header: some View {
        HStack(spacing: 2) {
            HStack(spacing: 9) {
                if let single {
                    ColumnHeading(column: single, feed: desk.feeds[single.id] ?? Feed(), glass: true)
                } else {
                    if !glass {
                        Image(systemName: "rectangle.split.3x1.fill").foregroundStyle(.blue)
                            .font(.system(size: 17))
                    }
                    Text("Трекер").font(.system(size: 15, weight: .bold, design: .rounded))
                }
                Spacer(minLength: 2)
            }.frame(height: 34).overlay(DragArea().help("Перетащите панель за заголовок"))
            if showControls {
                HStack(spacing: 1) {
                    if let single {
                        ActionIcon(icon: "slider.horizontal.3", label: "Настроить колонку") { desk.edit(single) }
                    }
                    ActionIcon(icon: "plus", label: "Добавить колонку") {
                        desk.edit(Column(group: group, name: "Новая колонка", source: ""))
                    }
                    ActionIcon(icon: desk.prefs.floating ? "pin.fill" : "pin", label: "Все панели поверх окон") {
                        desk.change { $0.floating.toggle() }
                    }
                    ActionIcon(icon: "gearshape", label: "Настройки") { desk.edit(nil) }
                    ActionIcon(icon: "xmark", label: "Скрыть панель до вызова из строки меню", action: dismiss)
                }.transition(.opacity)
            }
        }.padding(.leading, glass ? 18 : 16).padding(.trailing, glass ? 14 : 10)
            .padding(.top, glass ? 9 : 5).padding(.bottom, glass ? 0 : 5)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if !glass { Divider() }
            if let warning = desk.warning {
                Text(warning).font(.caption).foregroundStyle(.orange).padding(5)
            }
            if desk.cleanupNeeded {
                Text("Старый кэш удалён не полностью. Откройте настройки.").font(.caption).foregroundStyle(.orange)
            }
            if desk.readingCredentials {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Ожидаем ответ Связки ключей…")
                    Text("Если macOS запрашивает доступ, проверьте имя приложения.").font(.caption)
                }.multilineTextAlignment(.center).padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !desk.canSearch {
                VStack(spacing: 12) {
                    Image(systemName: "person.crop.circle.badge.plus").font(.largeTitle)
                    if desk.credentialError != nil {
                        Text("Нет доступа к Связке ключей").font(.headline)
                    } else if desk.recoveryNeeded {
                        Text("Восстановите настройки").font(.headline)
                    } else if desk.accessExpired {
                        Text("Доступ к Трекеру истёк").font(.headline)
                    } else if desk.needsBinding {
                        Text("Подтвердите набор колонок").font(.headline)
                    } else {
                        Text("Подключите Яндекс Трекер").font(.headline)
                    }
                    Button("Настроить доступ") { desk.edit(nil) }.buttonStyle(.borderedProminent)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 6) {
                    searchField
                    ActionIcon(icon: "arrow.clockwise", label: "Обновить все колонки панели") {
                        desk.refresh(group: group)
                    }
                }
                .padding(.horizontal, glass ? 17 : 15)
                .padding(.top, glass ? 3 : 9)
                .padding(.bottom, glass ? 4 : 0)
                GeometryReader { geo in
                    let total = columns.reduce(0.0) { $0 + $1.width }
                    let usable = geo.size.width - CGFloat(max(0, columns.count - 1)) * 14
                    ScrollView(.horizontal) {
                        HStack(spacing: 14) {
                            ForEach(columns) { col in
                                Lane(desk: desk, column: col, mergedHeader: single != nil,
                                     showControls: showControls)
                                    .frame(width: max(230, usable * col.width / max(1, total)))
                            }
                        }.frame(height: geo.size.height)
                    }
                }.padding(.horizontal, glass ? 8 : 10).padding(.top, glass ? 0 : 9).padding(.bottom, glass ? 9 : 7)
            }
        }
        .foregroundStyle(glass ? Color.white : Color.primary)
        .background {
            if glass {
                GlassBackdrop(density: desk.prefs.opacity)
            } else {
                let shape = RoundedRectangle(cornerRadius: 20)
                shape.fill(.ultraThinMaterial)
                    .overlay(shape.fill((scheme == .dark ? Color(white: 0.105) : Color(red: 0.93, green: 0.945, blue: 0.97))
                        .opacity(desk.prefs.opacity)))
                    .overlay(shape.strokeBorder(.primary.opacity(0.12)))
            }
        }
        .contentShape(Rectangle())
        .onHover { inside in
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) { hovering = inside }
        }
    }
}

// Use the property wrapper with Command Line Tools SDKs that omit SwiftUIMacros.
typealias LocalState<Value> = SwiftUI.State<Value>
