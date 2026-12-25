import SwiftUI

struct EventLogView: View {
    @ObservedObject var log: EventLog
    @LocalState private var errorsOnly = false
    @LocalState private var copyStatus = ""
    @LocalState private var confirmClear = false

    private var visible: [EventLog.Entry] {
        log.entries.reversed().filter { !errorsOnly || $0.isError }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Показать", selection: $errorsOnly) {
                    Text("Все события").tag(false)
                    Text("Только ошибки").tag(true)
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer()
                Button("Очистить…") { confirmClear = true }
                    .disabled(log.entries.isEmpty)
                    .confirmationDialog("Очистить весь журнал событий?", isPresented: $confirmClear, titleVisibility: .visible) {
                        Button("Очистить журнал", role: .destructive) { log.clear() }
                    }
            }.padding()
            Divider()
            List(visible) { entry in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(entry.date, format: .dateTime.hour().minute().second())
                        .monospacedDigit().foregroundStyle(.secondary)
                    Image(systemName: entry.isError ? "exclamationmark.triangle.fill" : "info.circle")
                        .foregroundStyle(entry.isError ? Color.orange : .secondary)
                        .accessibilityLabel(entry.isError ? "Ошибка" : "Событие")
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.area.rawValue).font(.caption).foregroundStyle(.secondary)
                        Text(entry.message).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                }.padding(.vertical, 4)
            }
            .listStyle(.plain)
            .overlay {
                if visible.isEmpty {
                    Text(errorsOnly ? "Ошибок нет" : "Журнал пуст").foregroundStyle(.secondary)
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                Text("До \(EventLog.limit) последних событий в памяти до выхода. Без токенов, ID, запросов и текстов задач.")
                    .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Text(copyStatus).font(.callout)
                    Spacer()
                    Button("Скопировать весь журнал", systemImage: "doc.on.doc") {
                        let clipboard = NSPasteboard.general
                        clipboard.clearContents()
                        copyStatus = clipboard.setString(log.report, forType: .string)
                            ? "Скопировано" : "Не удалось скопировать"
                    }.buttonStyle(.borderedProminent).disabled(log.entries.isEmpty)
                }
            }.padding()
        }
        .onChange(of: log.entries.last?.id) { copyStatus = "" }
    }
}
