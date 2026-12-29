import SwiftUI
import UniformTypeIdentifiers

/// Etiquetas que Vision detectó en la biblioteca, con cuántas fotos tiene cada una.
struct DetectedLabelsView: View {
    let visionRepo: VisionRepository
    let onFilterByLabel: (String) -> Void

    private enum SortMode: String, CaseIterable {
        case count = "Más usadas"
        case name = "A–Z"
    }

    private struct Entry: Identifiable {
        let label: String
        let count: Int
        var id: String { label }
        var name: String { label.replacingOccurrences(of: "_", with: " ") }
    }

    @State private var detected: [Entry] = []
    @State private var isLoading = true
    @State private var searchText = ""
    @State private var sortMode = SortMode.count
    @State private var includeUnused = false
    @State private var exportError: String?

    private let columns = [GridItem(.adaptive(minimum: 190), spacing: 8)]

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            if isLoading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if entries.isEmpty {
                ContentUnavailableView(
                    searchText.isEmpty ? "Todavía no hay etiquetas" : "Sin resultados",
                    systemImage: searchText.isEmpty ? "eye" : "magnifyingglass",
                    description: Text(searchText.isEmpty
                        ? "Analizá las fotos con el ojo de la barra de herramientas."
                        : "Las etiquetas están en inglés: probá con “dog” en vez de “perro”.")
                )
                .frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 8) {
                        ForEach(entries, content: labelButton)
                    }
                    .padding(16)
                }
            }
        }
        .task { await load() }
        .alert("No se pudo exportar", isPresented: Binding(
            get: { exportError != nil }, set: { if !$0 { exportError = nil } }
        )) {
            Button("Aceptar") {}
        } message: {
            Text(exportError ?? "")
        }
    }

    private var controls: some View {
        HStack(spacing: 12) {
            TextField("Buscar etiqueta…", text: $searchText)
                .textFieldStyle(.roundedBorder)
                .frame(width: 200)
            Picker("Orden", selection: $sortMode) {
                ForEach(SortMode.allCases, id: \.self) { Text($0.rawValue) }
            }
            .labelsHidden()
            .fixedSize()
            Toggle("Incluir las que no aparecen", isOn: $includeUnused)
                .help("Muestra todas las etiquetas que Vision puede reconocer")
            Spacer()
            Text("\(entries.count) etiquetas")
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Menu {
                Button("Lista de etiquetas (CSV)…") { Task { await exportLabels() } }
                Button("Detalle por foto (CSV)…") { Task { await exportPhotos() } }
            } label: {
                Label("Exportar", systemImage: "square.and.arrow.up")
            }
            .fixedSize()
            .disabled(isLoading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func labelButton(_ entry: Entry) -> some View {
        Button { onFilterByLabel(entry.label) } label: {
            HStack {
                Text(entry.name).lineLimit(1)
                Spacer()
                Text("\(entry.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(entry.count == 0)
        .opacity(entry.count == 0 ? 0.5 : 1)
        .help(entry.count == 0 ? "Ninguna foto tiene esta etiqueta" : "Ver las \(entry.count) fotos")
    }

    private var entries: [Entry] {
        var result = detected
        if includeUnused {
            let known = Set(detected.map(\.label))
            result += VisionService.supportedLabels.filter { !known.contains($0) }.map { Entry(label: $0, count: 0) }
        }
        let query = searchText.trimmingCharacters(in: .whitespaces)
        if !query.isEmpty {
            result = result.filter {
                $0.name.localizedCaseInsensitiveContains(query) || $0.label.localizedCaseInsensitiveContains(query)
            }
        }
        return result.sorted {
            sortMode == .count && $0.count != $1.count ? $0.count > $1.count : $0.name < $1.name
        }
    }

    private func load() async {
        do {
            detected = try await visionRepo.labelCounts().map { Entry(label: $0.label, count: $0.count) }
        } catch {
            Logger.ui.error("Error cargando etiquetas: \(error)")
        }
        isLoading = false
    }

    /// Exporta lo que se ve: respeta la búsqueda y el orden.
    private func exportLabels() async {
        let rows = entries.map { [$0.label, String($0.count)] }
        save(CSV.data(header: ["Etiqueta", "Fotos"], rows: rows), as: "Etiquetas de Atelier")
    }

    private func exportPhotos() async {
        do {
            let rows = try await visionRepo.analysisExport().map { [$0.path, $0.labels, $0.persons, $0.text] }
            save(
                CSV.data(header: ["Archivo", "Etiquetas", "Personas", "Texto en la foto"], rows: rows),
                as: "Análisis de fotos de Atelier"
            )
        } catch {
            exportError = error.localizedDescription
        }
    }

    private func save(_ data: Data, as name: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = name
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            exportError = error.localizedDescription
        }
    }
}
