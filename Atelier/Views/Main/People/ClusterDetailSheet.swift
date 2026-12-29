import SwiftUI

struct ClusterDetailSheet: Identifiable {
    let id: Int64
    let count: Int
}

struct ClusterDetailView: View {
    let clusterId: Int64
    let visionRepo: VisionRepository
    let assetRepo: AssetRepository
    let personRepo: PersonRepository
    let thumbnailService: ThumbnailService
    let persons: [Person]
    let onClose: () -> Void
    let onChanged: () async -> Void

    @State private var faces: [FaceObservation] = []
    @State private var availablePersons: [Person] = []
    @State private var showNewPerson = false
    @State private var newPersonName = ""
    @State private var newPersonTarget: NewPersonTarget?
    @State private var lightboxItem: LightboxAsset?

    private let columns = [GridItem(.adaptive(minimum: 110, maximum: 160), spacing: 14)]
    private let tileSize: CGFloat = 110

    private enum NewPersonTarget {
        case cluster
        case face(FaceObservation)
    }

    private struct LightboxAsset: Identifiable {
        let id = UUID()
        let asset: Asset
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "person.3.fill")
                    .font(.title2)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Cluster #\(clusterId)").font(.title3.weight(.semibold))
                    Text("\(faces.count) cara\(faces.count == 1 ? "" : "s") agrupada\(faces.count == 1 ? "" : "s")")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                Spacer()

                Menu {
                    if availablePersons.isEmpty {
                        Text("No hay personas creadas").foregroundStyle(.secondary)
                    } else {
                        ForEach(availablePersons, id: \.id) { person in
                            Button(person.name) {
                                Task { await assignAll(to: person) }
                            }
                        }
                        Divider()
                    }

                    Button("Crear nueva persona…") {
                        newPersonTarget = .cluster
                        newPersonName = ""
                        showNewPerson = true
                    }
                } label: {
                    Label("Asignar todo a…", systemImage: "person.crop.circle.badge.plus")
                }

                Button("Cerrar", action: onClose).keyboardShortcut(.cancelAction)
            }
            .padding(16)

            Divider()

            if faces.isEmpty {
                Spacer()
                ContentUnavailableView("Sin caras", systemImage: "person.crop.rectangle.stack",
                    description: Text("Este cluster ya no tiene caras."))
                Spacer()
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 14) {
                        ForEach(faces, id: \.id) { face in
                            VStack(spacing: 4) {
                                FaceThumbnailView(
                                    face: face,
                                    assetRepo: assetRepo,
                                    thumbnailService: thumbnailService,
                                    size: tileSize
                                )
                                .onTapGesture(count: 2) {
                                    Task { await openImage(for: face) }
                                }
                                .contextMenu {
                                    Button("Abrir foto") {
                                        Task { await openImage(for: face) }
                                    }
                                    Divider()
                                    Button("Sacar del cluster") {
                                        Task { await remove(face: face) }
                                    }
                                }

                                Menu {
                                    if availablePersons.isEmpty {
                                        Text("No hay personas creadas").foregroundStyle(.secondary)
                                    } else {
                                        ForEach(availablePersons, id: \.id) { p in
                                            Button(p.name) {
                                                Task { await assign(face: face, to: p) }
                                            }
                                        }
                                        Divider()
                                    }

                                    Button("Crear nueva persona…") {
                                        newPersonTarget = .face(face)
                                        newPersonName = ""
                                        showNewPerson = true
                                    }
                                } label: {
                                    Label("Asignar a…", systemImage: "person.crop.circle.badge.plus")
                                        .font(.caption2)
                                }
                                .menuStyle(.borderlessButton)
                                .fixedSize()
                            }
                        }
                    }
                    .padding(20)
                }
            }
        }
        .frame(minWidth: 720, idealWidth: 880, minHeight: 480, idealHeight: 600)
        .task {
            availablePersons = persons
            await load()
            await loadPersons()
        }
        .sheet(isPresented: $showNewPerson) { newPersonSheet }
        .sheet(item: $lightboxItem) { item in
            LightboxView(
                assets: [item.asset],
                selectedIndex: 0,
                onClose: { lightboxItem = nil },
                glassTint: .clear
            )
        }
    }

    private var newPersonSheet: some View {
        VStack(spacing: 16) {
            Text(newPersonTargetTitle).font(.headline)
            TextField("Nombre", text: $newPersonName)
                .textFieldStyle(.roundedBorder)
                .onSubmit { Task { await commitNewPersonAssignment() } }
            HStack {
                Button("Cancelar") { showNewPerson = false }
                Spacer()
                Button("Crear y asignar") { Task { await commitNewPersonAssignment() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(newPersonName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 360)
    }

    private var newPersonTargetTitle: String {
        switch newPersonTarget {
        case .cluster:
            "Crear persona y asignar cluster"
        case .face:
            "Crear persona y asignar rostro"
        case nil:
            "Crear persona"
        }
    }

    private func load() async {
        do {
            faces = try await visionRepo.facesInCluster(clusterId)
        } catch {
            Logger.ui.error("Error cargando cluster: \(error)")
        }
    }

    private func loadPersons() async {
        do {
            availablePersons = try await personRepo.findAll()
        } catch {
            Logger.ui.error("Error cargando personas en cluster: \(error)")
        }
    }

    private func assignAll(to person: Person) async {
        guard let pid = person.id else { return }
        do {
            try await visionRepo.assignClusterToPerson(clusterId: clusterId, personId: pid)
            await onChanged()
            onClose()
        } catch {
            Logger.ui.error("Error asignando cluster: \(error)")
        }
    }

    private func assign(face: FaceObservation, to person: Person) async {
        guard let fid = face.id, let pid = person.id else { return }
        do {
            try await visionRepo.confirmFace(id: fid, personId: pid)
            await load()
            await onChanged()
        } catch {
            Logger.ui.error("Error asignando cara: \(error)")
        }
    }

    private func remove(face: FaceObservation) async {
        guard let fid = face.id else { return }
        do {
            try await visionRepo.updateCluster(id: fid, clusterId: nil)
            await load()
            await onChanged()
        } catch {
            Logger.ui.error("Error sacando del cluster: \(error)")
        }
    }

    private func commitNewPersonAssignment() async {
        let trimmed = newPersonName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let target = newPersonTarget else { return }
        do {
            let created = try await personRepo.insert(Person(id: nil, name: trimmed, namespace: nil, notes: nil, createdAt: Date()))
            availablePersons.append(created)
            availablePersons.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

            switch target {
            case .cluster:
                await assignAll(to: created)
            case .face(let face):
                await assign(face: face, to: created)
            }

            newPersonName = ""
            newPersonTarget = nil
            showNewPerson = false
            await onChanged()
        } catch {
            Logger.ui.error("Error creando persona desde cluster: \(error)")
        }
    }

    private func openImage(for face: FaceObservation) async {
        do {
            guard let asset = try await assetRepo.find(id: face.assetId) else { return }
            lightboxItem = LightboxAsset(asset: asset)
        } catch {
            Logger.ui.error("Error abriendo foto del rostro: \(error)")
        }
    }
}
