import AppKit
import SwiftUI

enum Filter: String, CaseIterable, Identifiable {
    case all = "Todas", mac = "Mac", mobile = "iPhone y iPad", tv = "TVs", other = "Otras",
         updates = "Con novedades", missing = "Sin instalar"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .all: "square.grid.2x2"
        case .mac: "desktopcomputer"
        case .mobile: "iphone"
        case .tv: "tv"
        case .other: "gearshape.2"
        case .updates: "arrow.triangle.2.circlepath"
        case .missing: "arrow.down.circle"
        }
    }
    func matches(_ row: Row) -> Bool {
        switch self {
        case .all: true
        case .mac: row.info.kind.isMac
        case .mobile: row.info.kind == .iPhone || row.info.kind == .iPad
        case .tv: row.info.kind == .tv
        case .other: row.info.kind == .other
        case .updates: row.status == .update
        case .missing: row.status.isMissing
        }
    }
}

struct ContentView: View {
    @EnvironmentObject private var store: Store
    @State private var filter: Filter = .all
    @State private var search = ""

    private var visible: [Row] {
        store.rows.filter { filter.matches($0) }.filter {
            search.isEmpty || $0.info.name.localizedCaseInsensitiveContains(search)
                || $0.info.summary.localizedCaseInsensitiveContains(search)
                || $0.info.place.localizedCaseInsensitiveContains(search)
        }
        .sorted { ($0.info.name, $0.info.place).0.localizedStandardCompare($1.info.name) == .orderedAscending
            || ($0.info.name == $1.info.name && $0.info.place.localizedStandardCompare($1.info.place) == .orderedAscending) }
    }

    private var subtitle: String {
        let mac = store.rows.filter { $0.info.kind.isMac }
        return "\(store.rows.count) apps · \(mac.filter { $0.status.isInstalled }.count) de \(mac.count) instaladas en este Mac"
    }

    var body: some View {
        NavigationSplitView {
            List(Filter.allCases, selection: Binding(get: { filter }, set: { filter = $0 ?? .all })) { f in
                Label {
                    HStack {
                        Text(f.rawValue)
                        Spacer()
                        let n = store.rows.filter { f.matches($0) }.count
                        if f == .updates { if n > 0 { Text("\(n)").foregroundStyle(.orange).font(.caption) } }
                        else { Text("\(n)").foregroundStyle(.tertiary).font(.caption) }
                    }
                } icon: { Image(systemName: f.symbol) }
                .tag(f)
            }
            .safeAreaInset(edge: .bottom) {
                Text("Mac con chip Apple\nmacOS 14 o posterior")
                    .font(.caption).foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
            .navigationSplitViewColumnWidth(180)
        } detail: {
            VStack(spacing: 0) {
                if visible.isEmpty {
                    ContentUnavailableView.search(text: search)
                } else {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 12)], spacing: 12) {
                            ForEach(visible) { row in AppCard(row: row) }
                        }
                        .padding(16)
                    }
                }
                Divider()
                footer
            }
            .searchable(text: $search, placement: .toolbar, prompt: "Buscar")
            .navigationTitle("Vitrina")
            .navigationSubtitle(subtitle)
            .toolbar {
                ToolbarItem {
                    if store.checkingDevices {
                        ProgressView().controlSize(.small).help("Revisando iPhone, iPad y TVs…")
                    } else {
                        Button { store.checkDevices() } label: { Image(systemName: "arrow.clockwise") }
                            .help("Revisar de nuevo iPhone, iPad y TVs")
                    }
                }
            }
        }
        .sheet(item: Binding(get: { store.results.map(ResultsBox.init) }, set: { if $0 == nil { store.results = nil } })) { box in
            ResultsView(results: box.results) { store.results = nil }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let name = store.installing {
                ProgressView().controlSize(.small)
                Text("Instalando \(name)…").foregroundStyle(.secondary)
            } else {
                Text(store.selected.isEmpty ? "Marca las apps del Mac que quieras instalar"
                     : store.selected.count == 1 ? "1 seleccionada" : "\(store.selected.count) seleccionadas")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Seleccionar todas") {
                store.selected = Set(visible.filter(\.canInstall).map(\.id))
            }
            .disabled(store.installing != nil)
            Button("Instalar seleccionadas") { store.installSelected() }
                .keyboardShortcut(.defaultAction)
                .disabled(store.selected.isEmpty || store.installing != nil)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }
}

private struct ResultsBox: Identifiable {
    let results: [InstallResult]
    var id: String { results.map(\.id).joined() }
}

struct AppCard: View {
    @EnvironmentObject private var store: Store
    let row: Row
    @State private var hover = false

    private var installedMac: Bool { row.info.kind.isMac && Store.installedURL(row.info) != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                icon
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.info.name).font(.headline).lineLimit(1)
                    Text(row.info.kind.isMac ? row.info.kind.label : "\(row.info.kind.label) · \(row.info.place)")
                        .font(.caption).foregroundStyle(.tertiary).lineLimit(1)
                }
                Spacer(minLength: 0)
                if row.canInstall {
                    Toggle("", isOn: Binding(
                        get: { store.selected.contains(row.id) },
                        set: { on in if on { store.selected.insert(row.id) } else { store.selected.remove(row.id) } }))
                        .labelsHidden().toggleStyle(.checkbox)
                        .disabled(store.installing != nil)
                        .help("Marcar para instalar")
                }
            }
            Text(row.info.summary)
                .font(.callout).foregroundStyle(.secondary)
                .lineLimit(2, reservesSpace: true)
            HStack(spacing: 6) {
                StatusBadge(status: row.status)
                if let expires = row.expires, row.status.isInstalled || row.status == .checking || {
                    if case .unreachable = row.status { return true } else { return false } }() {
                    ExpiryBadge(date: expires)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12)
            .strokeBorder(store.selected.contains(row.id) ? Color.accentColor : Color.primary.opacity(hover ? 0.2 : 0.08),
                          lineWidth: store.selected.contains(row.id) ? 1.5 : 0.5))
        .onHover { hover = $0 }
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onTapGesture(count: 2) {
            if installedMac { store.open(row) } else if let url = row.folderURL { NSWorkspace.shared.open(url) }
        }
        .contextMenu {
            if row.info.kind.isMac {
                Button("Abrir") { store.open(row) }.disabled(!installedMac)
                Button("Mostrar en el Finder") { store.reveal(row) }.disabled(!installedMac)
                Divider()
            }
            Button("Abrir carpeta del proyecto") { if let u = row.folderURL { NSWorkspace.shared.open(u) } }
                .disabled(row.folderURL == nil)
            Button("Leer instrucciones") { if let u = row.readmeURL { NSWorkspace.shared.open(u) } }
                .disabled(row.readmeURL == nil)
        }
    }

    @ViewBuilder private var icon: some View {
        if let img = row.icon {
            Image(nsImage: img).resizable().interpolation(.high)
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: row.info.kind.isMac ? 0 : 9))
        } else {
            RoundedRectangle(cornerRadius: 9).fill(tint.opacity(0.15))
                .frame(width: 40, height: 40)
                .overlay(Image(systemName: row.info.symbol).font(.system(size: 18)).foregroundStyle(tint))
        }
    }

    private var tint: Color {
        switch row.info.kind {
        case .tv: .indigo
        case .other: .orange
        default: .teal
        }
    }
}

struct StatusBadge: View {
    let status: Status
    var body: some View {
        Text(status.label)
            .font(.caption)
            .lineLimit(1)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }
    private var color: Color {
        switch status {
        case .installed, .there: .green
        case .update: .orange
        case .notInstalled, .missing, .unreachable, .checking: .secondary
        case .needsNewerOS: .red
        }
    }
}

/// Cuándo vence la firma gratuita de una app de iPhone o iPad.
struct ExpiryBadge: View {
    let date: Date
    var body: some View {
        let days = Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: .now),
                                                   to: Calendar.current.startOfDay(for: date)).day ?? 0
        let text = days < 0 ? "Venció hace \(-days) d" : days == 0 ? "Vence hoy" : days == 1 ? "Vence mañana" : "Vence en \(days) días"
        let color: Color = days <= 1 ? .red : days <= 3 ? .orange : .secondary
        Text(text)
            .font(.caption).lineLimit(1)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(color.opacity(0.12), in: Capsule())
            .foregroundStyle(color)
            .help("La firma gratuita dura 7 días; después hay que reinstalarla desde el Mac.")
    }
}

/// Se muestra al terminar: qué se instaló y qué falta hacer en cada app.
struct ResultsView: View {
    let results: [InstallResult]
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            let failed = results.filter { $0.error != nil }
            Text(failed.isEmpty ? "Listo" : "Terminado con problemas").font(.title2.bold())
            Text(summary).foregroundStyle(.secondary)

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(failed) { r in
                        Card(title: "No se pudo instalar \(r.info.name)", text: r.error ?? "", tint: .red)
                    }
                    ForEach(results.filter { $0.error == nil && $0.info.setup != nil }) { r in
                        Card(title: r.info.name, text: r.info.setup!.text, tint: .accentColor,
                             button: r.info.setup!.buttonTitle, url: r.info.setup!.settingsURL)
                    }
                }
            }
            .frame(maxHeight: 360)

            HStack {
                Spacer()
                Button("Cerrar", action: close).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    private var summary: String {
        let ok = results.filter { $0.error == nil }.map(\.info.name)
        var s = ok.isEmpty ? "No se instaló ninguna app." : "Instaladas: " + ok.formatted(.list(type: .and)) + "."
        if results.contains(where: { $0.error == nil && $0.info.setup != nil }) {
            s += " Algunas necesitan un paso más:"
        }
        return s
    }
}

private struct Card: View {
    let title: String
    let text: String
    let tint: Color
    var button: String? = nil
    var url: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let button, let url, let link = URL(string: url) {
                Button(button) { NSWorkspace.shared.open(link) }.padding(.top, 2)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(tint.opacity(0.25), lineWidth: 0.5))
    }
}
