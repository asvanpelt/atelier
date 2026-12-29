import SwiftUI

struct InspectorPanel: View {
    let asset: Asset
    let tagRepo: TagRepository
    let visionRepo: VisionRepository
    let personRepo: PersonRepository
    let assetRepo: AssetRepository
    let thumbnailService: ThumbnailService
    /// Cambia cuando las caras se editan en otra vista.
    var facesVersion = 0
    var onTagsChanged: () async -> Void = {}
    var onFacesChanged: () -> Void = {}
    var onOpenFace: (FaceTarget) -> Void = { _ in }
    /// Falso mientras hay otro análisis o agrupación en marcha.
    var canAnalyze = true
    /// Analiza solo esta foto; devuelve si se pudo.
    var onAnalyze: (Asset) async -> Bool = { _ in false }

    @State private var previewImage: NSImage?
    @State private var assetTags: [(tag: Tag, source: String, confidence: Double?)] = []
    @State private var classifications: [VisionClassification] = []
    @State private var ocrText: String?
    @State private var faceObservations: [FaceObservation] = []
    @State private var relatedCounts: [FaceTarget: Int] = [:]
    @State private var allPersons: [Person] = []
    /// `nil` hasta que se consulta.
    @State private var isAnalyzed: Bool?
    @State private var analyzingId: Int64?
    @State private var failedId: Int64?
    @State private var showAddTag = false
    @State private var newTagText = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                preview
                fileInfo
                sourceSection
                pendingAnalysisSection
                facesSection
                tagsSection
                visionSection
                metadataSection
                actionsSection
            }
            .padding()
        }
        .frame(width: 260)
        .background(.ultraThinMaterial)
        .task(id: asset.id) {
            await loadPreviewImage()
            await loadVisionData()
        }
        .onChange(of: facesVersion) { _, _ in
            Task { await loadVisionData() }
        }
    }

    @ViewBuilder
    private var preview: some View {
        if let image = previewImage {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .clipShape(.rect(cornerRadius: 8))
                .contextMenu {
                    if asset.mediaType == .image {
                        Button("Copiar imagen") {
                            guard let fullImage = NSImage(contentsOf: asset.fileURL) else { return }
                            let pb = NSPasteboard.general
                            pb.clearContents()
                            pb.writeObjects([fullImage])
                        }
                    }
                    Button("Mostrar en Finder") {
                        showInFinder()
                    }
                }
        }
    }

    @ViewBuilder
    private var fileInfo: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(URL(fileURLWithPath: asset.filePath).lastPathComponent)
                .font(.headline)
                .lineLimit(2)

            Text(URL(fileURLWithPath: asset.filePath).deletingLastPathComponent().path)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(3)
        }
    }

    @ViewBuilder
    private var sourceSection: some View {
        if let sourceRaw = asset.source {
            let kind = AssetSource(rawValue: sourceRaw) ?? .unknown
            HStack(spacing: 10) {
                Image(systemName: kind.symbol)
                    .font(.title3)
                    .foregroundStyle(.tint)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 1) {
                    Text(kind.label)
                        .font(.subheadline.weight(.medium))
                    if let account = asset.sourceAccount {
                        Text("@\(account)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                Spacer()
            }
            .padding(10)
            .background(.tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    @ViewBuilder
    private var metadataSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Información")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)

            Grid(alignment: .leading, verticalSpacing: 4) {
                GridRow {
                    Text("Tipo").foregroundStyle(.secondary)
                    Text(asset.mimeType)
                }
                GridRow {
                    Text("Tamaño").foregroundStyle(.secondary)
                    Text(ByteCountFormatter.string(fromByteCount: asset.fileSize, countStyle: .file))
                }
                if let w = asset.width, let h = asset.height {
                    GridRow {
                        Text("Dimensiones").foregroundStyle(.secondary)
                        Text("\(w) × \(h)")
                    }
                }
                if let ms = asset.durationMs {
                    GridRow {
                        Text("Duración").foregroundStyle(.secondary)
                        Text(formatDuration(ms))
                    }
                }
                GridRow {
                    Text("Creado").foregroundStyle(.secondary)
                    Text(asset.createdAt.formatted(date: .abbreviated, time: .shortened))
                }
                GridRow {
                    Text("Modificado").foregroundStyle(.secondary)
                    Text(asset.modifiedAt.formatted(date: .abbreviated, time: .shortened))
                }
                if let indexedAt = asset.indexedAt {
                    GridRow {
                        Text("Indexado").foregroundStyle(.secondary)
                        Text(indexedAt.formatted(date: .abbreviated, time: .shortened))
                    }
                }
                GridRow {
                    Text("Hash").foregroundStyle(.secondary)
                    Text(String(asset.fileHash.prefix(16)) + "...")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
            }
            .font(.caption)
        }
    }

    @ViewBuilder
    private var tagsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Tags")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Agregar tag", systemImage: "plus.circle", action: { showAddTag.toggle() })
                    .labelStyle(.iconOnly)
                    .font(.caption)
                    .buttonStyle(.borderless)
            }

            FlowLayout(spacing: 4) {
                ForEach(assetTags, id: \.tag.id) { item in
                    TagChip(
                        tag: item.tag,
                        source: item.source,
                        confidence: item.confidence,
                        onRemove: {
                            Task {
                                guard let assetId = asset.id, let tagId = item.tag.id else { return }
                                try? await tagRepo.removeTag(assetId: assetId, tagId: tagId)
                                await loadVisionData()
                            }
                        }
                    )
                }
            }

            if showAddTag {
                HStack {
                    TextField("namespace:valor", text: $newTagText)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                        .onSubmit { Task { await addTag() } }
                    Button("Agregar") { Task { await addTag() } }
                        .font(.caption)
                        .disabled(newTagText.isEmpty)
                }
            }
        }
    }

    @ViewBuilder
    private var visionSection: some View {
        let hasData = !classifications.isEmpty || ocrText != nil

        if hasData {
            VStack(alignment: .leading, spacing: 8) {
                Text("Vision")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)

                if !classifications.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Clasificaciones")
                            .font(.caption.weight(.medium))
                        FlowLayout(spacing: 4) {
                            ForEach(classifications.prefix(10), id: \.label) { c in
                                Text(c.label)
                                    .font(.caption)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(.blue.tertiary)
                                    .clipShape(.rect(cornerRadius: 4))
                            }
                        }
                    }
                }

                if let text = ocrText, !text.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Texto detectado (OCR)")
                            .font(.caption.weight(.medium))
                        Text(text)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(8)
                            .textSelection(.enabled)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var pendingAnalysisSection: some View {
        if asset.mediaType == .image, isAnalyzed == false {
            VStack(alignment: .leading, spacing: 8) {
                Label("Foto sin analizar", systemImage: "eye.trianglebadge.exclamationmark")
                    .font(.subheadline.weight(.medium))
                Text(failedId == asset.id
                    ? "No se pudo analizar. Comprobá que el archivo se pueda abrir."
                    : "Todavía no se buscaron rostros, texto ni contenido.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                analyzeButton("Analizar foto")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    private func analyzeButton(_ title: String) -> some View {
        Button {
            Task { await analyze() }
        } label: {
            if analyzingId == asset.id {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Analizando…")
                }
            } else {
                Label(title, systemImage: "eye")
            }
        }
        .disabled(!canAnalyze || analyzingId != nil)
    }

    private func analyze() async {
        let target = asset
        analyzingId = target.id
        failedId = nil
        let succeeded = await onAnalyze(target)
        analyzingId = nil
        if !succeeded { failedId = target.id }
        await loadVisionData()
    }

    @ViewBuilder
    private var facesSection: some View {
        if !faceObservations.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Rostros")
                    Spacer()
                    Text("\(faceObservations.count)")
                        .monospacedDigit()
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)

                VStack(spacing: 2) {
                    ForEach(faceObservations, id: \.id) { face in
                        let target = FaceTarget(face)
                        InspectorFaceRow(
                            face: face,
                            person: person(for: target),
                            relatedCount: relatedCounts[target] ?? 1,
                            persons: allPersons,
                            assetRepo: assetRepo,
                            thumbnailService: thumbnailService,
                            onOpen: { onOpenFace(target) },
                            onAssign: { person in Task { await confirmFace(face, person: person) } },
                            onUnassign: { Task { await rejectFace(face) } }
                        )
                    }
                }
                .padding(.horizontal, -6)
            }
        }
    }

    private func person(for target: FaceTarget) -> Person? {
        guard case .person(let id) = target else { return nil }
        return allPersons.first { $0.id == id }
    }

    @ViewBuilder
    private var actionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Acciones")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)

            Button(action: showInFinder) {
                Label("Mostrar en Finder", systemImage: "folder")
            }
            .buttonStyle(.borderless)

            Button(action: openWithDefault) {
                Label("Abrir con app predeterminada", systemImage: "arrow.up.forward.app")
            }
            .buttonStyle(.borderless)

            Button(action: copyPath) {
                Label("Copiar ruta completa", systemImage: "doc.on.doc")
            }
            .buttonStyle(.borderless)

            if asset.mediaType == .image, isAnalyzed == true {
                analyzeButton("Volver a analizar")
                    .buttonStyle(.borderless)
            }
        }
    }

    private func showInFinder() {
        NSWorkspace.shared.selectFile(asset.filePath, inFileViewerRootedAtPath: "")
    }

    private func openWithDefault() {
        NSWorkspace.shared.open(asset.fileURL)
    }

    private func copyPath() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(asset.filePath, forType: .string)
    }

    private func loadPreviewImage() async {
        let hashPrefix = String(asset.fileHash.prefix(8))
        let thumbURL = AppConstants.thumbnailsDir
            .appendingPathComponent("\(ThumbnailService.gridSize)")
            .appendingPathComponent(hashPrefix)
            .appendingPathComponent("\(asset.id ?? 0).jpg")

        // Cargar en background para no bloquear el hilo principal.
        let image = await Task.detached(priority: .userInitiated) {
            NSImage(contentsOf: thumbURL)
        }.value
        // La selección pudo cambiar mientras se cargaba.
        guard !Task.isCancelled else { return }
        previewImage = image
    }

    private func loadVisionData() async {
        guard let assetId = asset.id else { return }
        do {
            let tags = try await tagRepo.tagsFor(assetId: assetId)
            let labels = try await visionRepo.classificationsFor(assetId: assetId)
            let text = try await visionRepo.ocrTextFor(assetId: assetId)
            let faces = try await visionRepo.facesFor(assetId: assetId)
            let analyzed = try await visionRepo.isAnalyzed(assetId: assetId)
            let persons = try await personRepo.findAll()
            var counts: [FaceTarget: Int] = [:]
            for target in Set(faces.map(FaceTarget.init)) {
                switch target {
                case .person(let id): counts[target] = try await visionRepo.faceCountFor(personId: id)
                case .cluster(let id): counts[target] = try await visionRepo.faceCountFor(clusterId: id)
                case .ungrouped: break
                }
            }
            guard !Task.isCancelled, assetId == asset.id else { return }
            assetTags = tags
            classifications = labels
            ocrText = text
            // De izquierda a derecha, como se ven en la foto.
            faceObservations = faces.sorted { $0.bboxX < $1.bboxX }
            relatedCounts = counts
            isAnalyzed = analyzed
            allPersons = persons
        } catch is CancellationError {
            return
        } catch {
            Logger.ui.error("Error cargando datos de Vision: \(error)")
        }
    }

    private func confirmFace(_ face: FaceObservation, person: Person) async {
        guard let faceId = face.id, let personId = person.id else { return }
        do {
            try await visionRepo.confirmFace(id: faceId, personId: personId)
            await loadVisionData()
            onFacesChanged()
        } catch {
            Logger.ui.error("Error asignando cara a persona: \(error)")
        }
    }

    private func rejectFace(_ face: FaceObservation) async {
        guard let faceId = face.id else { return }
        do {
            try await visionRepo.rejectFace(id: faceId)
            await loadVisionData()
            onFacesChanged()
        } catch {
            Logger.ui.error("Error desasignando cara: \(error)")
        }
    }

    private func addTag() async {
        guard let assetId = asset.id, !newTagText.isEmpty else { return }
        let parts = newTagText.split(separator: ":", maxSplits: 1)
        let namespace: String?
        let value: String
        if parts.count == 2 {
            namespace = String(parts[0])
            value = String(parts[1])
        } else {
            namespace = nil
            value = newTagText
        }

        do {
            let tag = try await tagRepo.findOrCreate(namespace: namespace, value: value)
            if let tagId = tag.id {
                try await tagRepo.assignTag(assetId: assetId, tagId: tagId, source: .manual)
            }
            newTagText = ""
            showAddTag = false
            await loadVisionData()
            await onTagsChanged()
        } catch {
            Logger.ui.error("Error agregando tag: \(error)")
        }
    }

    private func formatDuration(_ ms: Int) -> String {
        let totalSeconds = ms / 1000
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return "\(minutes):\(seconds < 10 ? "0" : "")\(seconds)"
    }
}
