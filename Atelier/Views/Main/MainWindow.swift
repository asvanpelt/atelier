import SwiftUI
import AppKit

/// Selección del sidebar: evita los centinelas numéricos (-1, -2, offsets)
/// que podían colisionar con ids reales de roots/tags/personas.
enum SidebarItem: Hashable {
    case all
    case faces
    case root(Int64)
    case tag(Int64)
    case person(Int64)
}

struct MainWindow: View {
    let profileStore: ProfileStore
    let libraryService: LibraryService
    let indexingService: IndexingService
    let thumbnailService: ThumbnailService
    let assetRepo: AssetRepository
    let rootRepo: LibraryRootRepository
    let tagRepo: TagRepository
    let personRepo: PersonRepository
    let visionRepo: VisionRepository
    let clusteringService: FaceClusteringService
    let fileWatcher: FileWatcher
    let volumeMonitor: VolumeMonitor
    let glassTheme: GlassTheme

    @State private var gridVM: GridViewModel
    private var libraryRoots: [LibraryRoot] { libraryService.roots }
    @State private var isScanning = false
    @State private var scanTotal = 0
    @State private var scanCurrent = 0
    @State private var selectedAsset: Asset?
    struct LightboxItem: Identifiable {
        let index: Int
        var id: Int { index }
    }

    @State private var lightboxItem: LightboxItem?
    @State private var selectedItem: SidebarItem?
    @State private var searchText = ""
    @State private var searchTask: Task<Void, Never>?
    @AppStorage("gridCellSize") private var cellSize: Double = 200
    @AppStorage("assetSortMode") private var assetSortModeRaw = AssetSortMode.importedNewest.rawValue
    @AppStorage("assetTypeFilter") private var assetTypeFilterRaw = AssetTypeFilter.all.rawValue
    @State private var showInspector = false
    @State private var inspectedAsset: Asset?
    @State private var faceTarget: FaceTarget?
    // Dos contadores: así el inspector y "Administrar caras" se avisan entre
    // sí sin entrar en un ciclo de recargas.
    @State private var inspectorFacesVersion = 0
    @State private var managerFacesVersion = 0
    @State private var showWelcome = false
    @State private var allTags: [Tag] = []
    @State private var allPersons: [Person] = []
    @State private var showNewTagSheet = false
    @State private var showNewPersonSheet = false
    @State private var newTagNamespace = ""
    @State private var newTagValue = ""
    @State private var newPersonName = ""
    @State private var isAnalyzing = false
    @State private var analyzeProgress = ""
    @State private var analysisTask: Task<(done: Int, failed: Int), Never>?
    @State private var pendingAnalysis = 0
    @State private var failedAnalyses = 0
    @State private var isGeneratingVideoThumbnails = false
    @State private var videoThumbnailProgress = ""
    @State private var thumbnailsBlurred = true
    @State private var showTagsManager = false
    @Environment(\.openWindow) private var openWindow
    @State private var isDetectingSources = false
    @State private var sourceDetectProgress = ""
    @State private var isClustering = false
    @State private var clusterProgress = ""
    @State private var sourceSummary: [(source: String, count: Int)] = []
    @State private var accountsCache: [String: [(account: String, count: Int)]] = [:]
    @State private var expandedSources: Set<String> = []

    init(
        profileStore: ProfileStore,
        libraryService: LibraryService,
        indexingService: IndexingService,
        thumbnailService: ThumbnailService,
        assetRepo: AssetRepository,
        rootRepo: LibraryRootRepository,
        tagRepo: TagRepository,
        personRepo: PersonRepository,
        visionRepo: VisionRepository,
        clusteringService: FaceClusteringService,
        fileWatcher: FileWatcher,
        volumeMonitor: VolumeMonitor,
        glassTheme: GlassTheme
    ) {
        self.profileStore = profileStore
        self.libraryService = libraryService
        self.indexingService = indexingService
        self.thumbnailService = thumbnailService
        self.assetRepo = assetRepo
        self.rootRepo = rootRepo
        self.tagRepo = tagRepo
        self.personRepo = personRepo
        self.visionRepo = visionRepo
        self.clusteringService = clusteringService
        self.fileWatcher = fileWatcher
        self.volumeMonitor = volumeMonitor
        self.glassTheme = glassTheme
        self._gridVM = State(initialValue: GridViewModel(assetRepo: assetRepo, thumbnailService: thumbnailService))
    }

    var body: some View {
        ZStack {
            Rectangle()
                .fill(glassTheme.tintColor)
                .allowsHitTesting(false)
                .ignoresSafeArea()

            NavigationSplitView {
                sidebar
            } detail: {
                HStack(spacing: 0) {
                    content
                    if showInspector, let asset = inspectedAsset {
                        Divider()
                        InspectorPanel(
                            asset: asset,
                            tagRepo: tagRepo,
                            visionRepo: visionRepo,
                            personRepo: personRepo,
                            assetRepo: assetRepo,
                            thumbnailService: thumbnailService,
                            facesVersion: inspectorFacesVersion,
                            onTagsChanged: { await loadTagsAndPersons() },
                            onFacesChanged: { managerFacesVersion += 1 },
                            onOpenFace: { target in
                                faceTarget = target
                                selectedItem = .faces
                            },
                            canAnalyze: !isAnalyzing && !isClustering,
                            onAnalyze: { await analyzeSingle($0) }
                        )
                    }
                }
            }
            // sheet(item:) en vez de sheet(isPresented:): con isPresented el
            // contenido se evalúa con el estado inicial y el @State interno
            // del lightbox quedaba congelado en el índice 0 la primera vez.
            .sheet(item: $lightboxItem) { item in
                LightboxView(
                    assets: gridVM.assets,
                    selectedIndex: item.index,
                    onClose: { lightboxItem = nil },
                    glassTint: glassTheme.tintColor
                )
            }
            .sheet(isPresented: $showNewTagSheet) {
                VStack(spacing: 16) {
                    Text("Nuevo Tag").font(.headline)
                    TextField("Namespace (opcional)", text: $newTagNamespace)
                        .textFieldStyle(.roundedBorder)
                    TextField("Valor", text: $newTagValue)
                        .textFieldStyle(.roundedBorder)
                    HStack {
                        Button("Cancelar") { showNewTagSheet = false }
                        Spacer()
                        Button("Crear") {
                            Task {
                                let ns = newTagNamespace.isEmpty ? nil : newTagNamespace
                                _ = try? await tagRepo.findOrCreate(namespace: ns, value: newTagValue)
                                newTagNamespace = ""
                                newTagValue = ""
                                showNewTagSheet = false
                                await loadTagsAndPersons()
                            }
                        }
                        .disabled(newTagValue.isEmpty)
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(24)
                .frame(width: 320)
            }
            .sheet(isPresented: $showNewPersonSheet) {
                VStack(spacing: 16) {
                    Text("Nueva Persona").font(.headline)
                    TextField("Nombre", text: $newPersonName)
                        .textFieldStyle(.roundedBorder)
                    HStack {
                        Button("Cancelar") { showNewPersonSheet = false }
                        Spacer()
                        Button("Crear") {
                            Task {
                                let person = Person(id: nil, name: newPersonName, namespace: nil, notes: nil, createdAt: Date())
                                _ = try? await personRepo.insert(person)
                                newPersonName = ""
                                showNewPersonSheet = false
                                await loadTagsAndPersons()
                            }
                        }
                        .disabled(newPersonName.isEmpty)
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(24)
                .frame(width: 320)
            }
            .sheet(isPresented: $showTagsManager) {
                TagsManagerSheet(
                    tagRepo: tagRepo,
                    visionRepo: visionRepo,
                    onClose: {
                        showTagsManager = false
                        Task { await loadTagsAndPersons() }
                    },
                    onFilterByTag: { tag in
                        Task { await filterByTag(tag) }
                    },
                    onFilterByLabel: { label in
                        selectedItem = nil
                        Task { await gridVM.apply(.label(label)) }
                    }
                )
            }
            .sheet(isPresented: $showWelcome) {
                WelcomeView(
                    onAddFolder: {
                        showWelcome = false
                        addFolder()
                    },
                    onSkip: { showWelcome = false }
                )
            }
            .searchable(text: $searchText, placement: .sidebar, prompt: "Nombre, texto, tag, persona…")
            .onChange(of: searchText) { _, newValue in
                searchTask?.cancel()
                searchTask = Task {
                    try? await Task.sleep(for: .milliseconds(250))
                    guard !Task.isCancelled else { return }
                    await gridVM.search(newValue)
                }
            }
            .onChange(of: libraryRoots.map(\.path)) { _, _ in
                startFileWatcher()
                Task { await reloadLibrary() }
            }
            .onChange(of: libraryService.contentVersion) { _, _ in
                Task { await reloadLibrary() }
            }
            .onChange(of: assetSortModeRaw) { _, _ in
                Task { await applyGridDisplayOptions() }
            }
            .onChange(of: assetTypeFilterRaw) { _, _ in
                Task { await applyGridDisplayOptions() }
            }
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button(action: addFolder) {
                        Label("Agregar carpeta", systemImage: "folder.badge.plus")
                    }
                    .disabled(isScanning)

                    Button(action: { Task { await scanAll() } }) {
                        Label("Escanear", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .disabled(isScanning || libraryRoots.isEmpty)

                    Button(action: { Task { await generateVideoThumbnails() } }) {
                        Label("Thumbnails de video", systemImage: "film.stack")
                    }
                    .disabled(isScanning || isGeneratingVideoThumbnails || gridVM.assets.isEmpty)
                    .help("Generar thumbnails de videos para la vista actual")

                    if let analysisTask {
                        Button(action: { analysisTask.cancel() }) {
                            Label("Detener análisis", systemImage: "stop.circle")
                        }
                        .help("Detener el análisis. Lo ya analizado se conserva")
                    } else {
                        Button(action: { Task { await analyzePending() } }) {
                            Label("Analizar fotos", systemImage: "eye")
                        }
                        .disabled(isScanning || isAnalyzing || isClustering || pendingAnalysis == 0)
                        .help(pendingAnalysis == 0
                            ? "Todas las fotos están analizadas"
                            : "Buscar rostros, texto y contenido en las \(pendingAnalysis) fotos sin analizar")
                    }

                    Button(action: { showTagsManager = true }) {
                        Label("Tags", systemImage: "tag")
                    }
                    .help("Administrar tags y ver las etiquetas detectadas")

                    Button(action: { Task { await detectSources() } }) {
                        Label("Detectar origen", systemImage: "scope")
                    }
                    .disabled(isDetectingSources || gridVM.assets.isEmpty)
                    .help("Detectar origen y cuenta a partir del nombre de archivo")

                    Button(action: { Task { await reclusterFaces() } }) {
                        Label("Reagrupar caras", systemImage: "person.3.sequence.fill")
                    }
                    .disabled(isClustering || isAnalyzing)
                    .help("Calcular embeddings pendientes y agrupar rostros sin asignar")

                    Button(action: { openWindow(id: "organize") }) {
                        Label("Organizar", systemImage: "folder.badge.gearshape")
                    }
                    .help("Reorganizar físicamente los archivos en carpetas")

                    Button(action: { showInspector.toggle() }) {
                        Label("Inspector", systemImage: "sidebar.right")
                    }
                    .keyboardShortcut("i", modifiers: .command)
                    .help("Mostrar/ocultar inspector (⌘I)")

                    Button(action: { thumbnailsBlurred.toggle() }) {
                        Label("Blur", systemImage: thumbnailsBlurred ? "eye.slash.fill" : "eye.fill")
                    }
                    .help(thumbnailsBlurred ? "Mostrar miniaturas" : "Ocultar miniaturas")
                }

                ToolbarItem(placement: .automatic) {
                    Menu {
                        Picker("Orden", selection: $assetSortModeRaw) {
                            ForEach(AssetSortMode.allCases) { mode in
                                Text(mode.label).tag(mode.rawValue)
                            }
                        }
                    } label: {
                        Label("Orden", systemImage: "arrow.up.arrow.down")
                    }
                    .help("Ordenar por fecha")
                }

                ToolbarItem(placement: .automatic) {
                    Menu {
                        Picker("Tipo", selection: $assetTypeFilterRaw) {
                            ForEach(AssetTypeFilter.allCases) { filter in
                                Label(filter.label, systemImage: filter.systemImage)
                                    .tag(filter.rawValue)
                            }
                        }
                    } label: {
                        Label(currentTypeFilter.label, systemImage: currentTypeFilter.systemImage)
                    }
                    .help("Filtrar por tipo de archivo")
                }

                ToolbarItem(placement: .automatic) {
                    HStack(spacing: 8) {
                        Image(systemName: "square.grid.3x3")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Slider(value: $cellSize, in: 80...400, step: 10)
                            .frame(width: 100)
                        Image(systemName: "square.grid.2x2")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                ToolbarItem(placement: .navigation) {
                    if isScanning {
                        HStack(spacing: 6) {
                            if scanTotal > 0 {
                                ProgressView(value: Double(scanCurrent), total: Double(scanTotal))
                                    .frame(width: 80)
                            } else {
                                ProgressView()
                                    .controlSize(.small)
                            }
                            Text(scanTotal > 0 ? "\(scanCurrent)/\(scanTotal)" : "\(scanCurrent) encontrados")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if isAnalyzing {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text(analyzeProgress)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if isGeneratingVideoThumbnails {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text(videoThumbnailProgress)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if isDetectingSources {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text(sourceDetectProgress)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if isClustering {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text(clusterProgress)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text(statusText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .alert("Hay fotos que no se pudieron analizar", isPresented: Binding(
                get: { failedAnalyses > 0 },
                set: { if !$0 { failedAnalyses = 0 } }
            )) {
                Button("Aceptar") {}
            } message: {
                Text("Fueron \(failedAnalyses). Quedan pendientes: comprobá que la carpeta esté conectada y volvé a pulsar el ojo.")
            }
            .task {
                await libraryService.loadRoots()
                await applyGridDisplayOptions(reload: false)
                await gridVM.load()
                await loadPendingAnalysis()
                await loadTagsAndPersons()
                await loadSourceSummary()
                if libraryRoots.isEmpty {
                    let hasShownWelcome = UserDefaults.standard.bool(forKey: "hasShownWelcome")
                    if !hasShownWelcome {
                        showWelcome = true
                        UserDefaults.standard.set(true, forKey: "hasShownWelcome")
                    }
                }
                startFileWatcher()
                startVolumeMonitor()
            }
            .focusable()
            .toolbarBackground(.hidden, for: .windowToolbar)
        }
    }

    // MARK: - Sidebar

    @ViewBuilder
    private var sidebar: some View {
        List(selection: $selectedItem) {
            LogoImage(size: nil)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)

            ProfileSwitcher(store: profileStore)
                .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 8, trailing: 8))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)

            Section("Biblioteca") {
                Label("Todos los archivos", systemImage: "photo.on.rectangle")
                    .badge(gridVM.totalCount)
                    .tag(SidebarItem.all)
                Label("Administrar caras", systemImage: "person.2.crop.square.stack")
                    .tag(SidebarItem.faces)
            }

            Section("Carpetas") {
                ForEach(libraryRoots, id: \.id) { root in
                    Label(root.label ?? root.url.lastPathComponent, systemImage: iconName(for: root))
                        .tag(SidebarItem.root(root.id ?? 0))
                        .contextMenu {
                            Button("Mostrar en Finder") {
                                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: root.path)
                            }
                            Button("Escanear esta carpeta") {
                                Task { await scanSingle(root) }
                            }
                            Divider()
                            Button("Eliminar de la biblioteca", role: .destructive) {
                                Task { await removeRoot(root) }
                            }
                        }
                }
                Button(action: addFolder) {
                    Label("Agregar carpeta...", systemImage: "plus")
                }
            }

            Section("Tags") {
                ForEach(allTags, id: \.id) { tag in
                    Label(tag.displayName, systemImage: "tag")
                        .tag(SidebarItem.tag(tag.id ?? 0))
                        .contextMenu {
                            Button("Eliminar tag", role: .destructive) {
                                Task {
                                    guard let id = tag.id else { return }
                                    try? await tagRepo.delete(id: id)
                                    if selectedItem == .tag(id) { selectedItem = .all }
                                    await loadTagsAndPersons()
                                }
                            }
                        }
                }
                Button(action: { showNewTagSheet = true }) {
                    Label("Nuevo tag...", systemImage: "plus")
                }
            }

            Section("Orígenes") {
                ForEach(sourceSummary, id: \.source) { entry in
                    sourceDisclosureRow(source: entry.source, count: entry.count)
                }
                if sourceSummary.isEmpty {
                    Text("Aún no hay orígenes detectados")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Personas") {
                ForEach(allPersons, id: \.id) { person in
                    Label(person.name, systemImage: "person.crop.circle")
                        .tag(SidebarItem.person(person.id ?? 0))
                        .contextMenu {
                            Button("Eliminar persona", role: .destructive) {
                                Task {
                                    guard let id = person.id else { return }
                                    try? await personRepo.delete(id: id)
                                    if selectedItem == .person(id) { selectedItem = .all }
                                    await loadTagsAndPersons()
                                }
                            }
                        }
                }
                Button(action: { showNewPersonSheet = true }) {
                    Label("Nueva persona...", systemImage: "plus")
                }
            }
        }
        .listStyle(.sidebar)
        .frame(minWidth: 200)
        .onChange(of: selectedItem) { _, newValue in
            Task {
                switch newValue {
                case nil:
                    // Deselección programática (filtros por origen/tag):
                    // no pisar el filtro recién aplicado.
                    break
                case .all:
                    await gridVM.apply(.all)
                case .faces:
                    // El contenido cambia a PeopleManagerView; el grid no se toca.
                    break
                case .root(let rootId):
                    if let root = libraryRoots.first(where: { $0.id == rootId }) {
                        await gridVM.apply(.root(root.path))
                    }
                case .tag(let tagId):
                    await gridVM.apply(.tag(tagId))
                case .person(let personId):
                    await gridVM.apply(.person(personId))
                }
            }
        }
    }

    @ViewBuilder
    private func sourceDisclosureRow(source: String, count: Int) -> some View {
        let kind = AssetSource(rawValue: source) ?? .unknown
        let isExpanded = expandedSources.contains(source)
        let accounts = accountsCache[source] ?? []

        DisclosureGroup(
            isExpanded: Binding(
                get: { isExpanded },
                set: { newVal in
                    if newVal {
                        expandedSources.insert(source)
                        Task { await loadAccounts(for: source) }
                    } else {
                        expandedSources.remove(source)
                    }
                }
            )
        ) {
            ForEach(accounts, id: \.account) { entry in
                Label("@\(entry.account)", systemImage: "person.crop.circle")
                    .badge(entry.count)
                    .onTapGesture {
                        Task { await filterBySource(source, account: entry.account) }
                    }
            }
            if accounts.isEmpty && isExpanded {
                Text("Sin cuentas")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } label: {
            Label(kind.label, systemImage: kind.symbol)
                .badge(count)
                .contentShape(Rectangle())
                .onTapGesture {
                    Task { await filterBySource(source, account: nil) }
                }
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if selectedItem == .faces {
            PeopleManagerView(
                personRepo: personRepo,
                visionRepo: visionRepo,
                assetRepo: assetRepo,
                thumbnailService: thumbnailService,
                target: $faceTarget,
                facesVersion: managerFacesVersion,
                onPersonsChanged: {
                    inspectorFacesVersion += 1
                    await loadTagsAndPersons()
                }
            )
        } else if libraryRoots.isEmpty && !showWelcome {
            emptyState
        } else if gridVM.assets.isEmpty && !gridVM.isLoading && !searchText.isEmpty {
            noSearchResults
        } else if gridVM.assets.isEmpty && !gridVM.isLoading && gridVM.totalCount > 0 {
            noMatchesState
        } else if gridVM.assets.isEmpty && !gridVM.isLoading {
            noResultsState
        } else {
            AssetGridView(
                assets: $gridVM.assets,
                cellSize: CGFloat(cellSize),
                isBlurred: thumbnailsBlurred,
                reloadToken: gridVM.reloadToken,
                onSelect: { asset in
                    if thumbnailsBlurred || showInspector {
                        showInfo(for: asset)
                    }
                },
                onShowInfo: { asset in
                    showInfo(for: asset)
                },
                onDoubleClick: { asset in
                    if let idx = gridVM.assets.firstIndex(where: { $0.id == asset.id }) {
                        lightboxItem = LightboxItem(index: idx)
                    }
                }
            )
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            VStack(spacing: 12) {
                LogoImage(size: 64)
                Text("Atelier").font(.title).foregroundStyle(.secondary)
            }
        } description: {
            Text("Agregá una carpeta para empezar a indexar")
        } actions: {
            Button("Agregar carpeta...", systemImage: "folder.badge.plus", action: addFolder)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
        }
    }

    private var noResultsState: some View {
        ContentUnavailableView {
            VStack(spacing: 12) {
                LogoImage(size: 48)
                Text("Carpeta agregada").font(.title2).foregroundStyle(.secondary)
            }
        } description: {
            Text("Hacé clic en Escanear para indexar los archivos")
        } actions: {
            Button("Escanear ahora", systemImage: "arrow.triangle.2.circlepath") {
                Task { await scanAll() }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
    }

    private var noMatchesState: some View {
        ContentUnavailableView(
            "Sin archivos en esta vista",
            systemImage: "line.3.horizontal.decrease.circle",
            description: Text("Ningún archivo coincide con el filtro actual. Si la carpeta es nueva, escaneala para indexarla.")
        )
    }

    private var noSearchResults: some View {
        ContentUnavailableView.search
    }

    // MARK: - Actions

    private var currentSortMode: AssetSortMode {
        AssetSortMode(rawValue: assetSortModeRaw) ?? .importedNewest
    }

    private var currentTypeFilter: AssetTypeFilter {
        AssetTypeFilter(rawValue: assetTypeFilterRaw) ?? .all
    }

    private func applyGridDisplayOptions(reload: Bool = true) async {
        if reload {
            await gridVM.setDisplayOptions(sortMode: currentSortMode, typeFilter: currentTypeFilter)
        } else {
            gridVM.sortMode = currentSortMode
            gridVM.typeFilter = currentTypeFilter
        }
    }

    private func showInfo(for asset: Asset) {
        inspectedAsset = asset
        showInspector = true
    }

    private func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.message = "Seleccioná las carpetas que querés indexar en Atelier"
        panel.prompt = "Agregar"

        if panel.runModal() == .OK {
            for url in panel.urls {
                Task {
                    do {
                        _ = try await libraryService.addRoot(url: url)
                    } catch {
                        Logger.ui.error("Error agregando root: \(error)")
                    }
                }
            }
        }
    }

    private func reloadLibrary() async {
        await gridVM.refresh()
        await loadPendingAnalysis()
        await loadTagsAndPersons()
        await loadSourceSummary()
    }

    private func scanAll() async {
        await scan(libraryRoots, prune: true)
    }

    private func scanSingle(_ root: LibraryRoot) async {
        await scan([root], prune: false)
    }

    private func scan(_ roots: [LibraryRoot], prune: Bool) async {
        guard !isScanning else { return }
        isScanning = true
        scanCurrent = 0
        scanTotal = 0

        indexingService.onProgress = { current, total in
            Task { @MainActor in
                scanCurrent = current
                scanTotal = total
            }
        }

        for root in roots {
            await indexingService.scanRoot(root)
        }
        // El escaneo puede haber cambiado la ruta o la fecha de una carpeta.
        await libraryService.loadRoots()
        if prune {
            await libraryService.pruneUnavailableAssets()
        }

        indexingService.onProgress = nil
        isScanning = false
        await reloadLibrary()
    }

    private func removeRoot(_ root: LibraryRoot) async {
        guard let id = root.id else { return }
        do {
            try await libraryService.removeRoot(id: id)
            if selectedItem == .root(id) {
                selectedItem = .all
            }
            await gridVM.refresh()
        } catch {
            Logger.ui.error("Error eliminando root: \(error)")
        }
    }

    /// Analiza las fotos pendientes de toda la biblioteca y agrupa las caras.
    private func analyzePending() async {
        guard !isAnalyzing, !isClustering else { return }
        isAnalyzing = true
        analyzeProgress = "Preparando análisis…"

        // La tarea que se cancela es solo la del recorrido: al detenerla, lo
        // que ya se analizó igual se agrupa.
        let worker = Task { () -> (done: Int, failed: Int) in
            let pending = (try? await visionRepo.assetsPendingAnalysis()) ?? []
            let start = Date()
            var done = 0, failed = 0
            for (index, asset) in pending.enumerated() {
                guard !Task.isCancelled else { break }
                guard let id = asset.id else { continue }
                analyzeProgress = "Analizando \(index + 1)/\(pending.count)"
                    + remainingTime(since: start, completed: index, total: pending.count)
                if await indexingService.runVisionPipeline(asset: asset, id: id) {
                    done += 1
                    pendingAnalysis = max(0, pendingAnalysis - 1)
                    if inspectedAsset?.id == id { inspectorFacesVersion += 1 }
                } else if !Task.isCancelled {
                    failed += 1
                }
            }
            return (done, failed)
        }
        analysisTask = worker
        let result = await worker.value
        analysisTask = nil

        analyzeProgress = ""
        isAnalyzing = false
        resetCursor()
        failedAnalyses = result.failed
        await loadPendingAnalysis()
        if result.done > 0 { await reclusterFaces() }
    }

    private func analyzeSingle(_ asset: Asset) async -> Bool {
        guard let id = asset.id, !isAnalyzing, !isClustering else { return false }
        isAnalyzing = true
        analyzeProgress = "Analizando foto…"
        let succeeded = await indexingService.runVisionPipeline(asset: asset, id: id)
        analyzeProgress = ""
        isAnalyzing = false
        await loadPendingAnalysis()
        if succeeded { await reclusterFaces() }
        return succeeded
    }

    private func loadPendingAnalysis() async {
        do {
            pendingAnalysis = try await visionRepo.pendingAnalysisCount()
        } catch {
            Logger.ui.error("Error contando fotos sin analizar: \(error)")
        }
    }

    /// Estimación a partir de lo que ya se procesó.
    private func remainingTime(since start: Date, completed: Int, total: Int) -> String {
        guard completed >= 10 else { return "" }
        let seconds = Date().timeIntervalSince(start) / Double(completed) * Double(total - completed)
        return seconds < 60 ? " · menos de 1 min" : " · ~\(Int((seconds / 60).rounded(.up))) min"
    }

    private var statusText: String {
        let files = "\(gridVM.assets.count) de \(gridVM.totalCount) archivos"
        return pendingAnalysis > 0 ? "\(files) · \(pendingAnalysis) sin analizar" : files
    }

    private func generateVideoThumbnails() async {
        guard !isGeneratingVideoThumbnails else { return }
        let videos = gridVM.assets.filter { $0.mediaType == .video && $0.exists }
        guard !videos.isEmpty else { return }

        isGeneratingVideoThumbnails = true
        defer {
            isGeneratingVideoThumbnails = false
            videoThumbnailProgress = ""
            resetCursor()
        }

        var generated = 0
        var skipped = 0
        let total = videos.count

        for (index, asset) in videos.enumerated() {
            videoThumbnailProgress = "Videos \(index + 1)/\(total)…"

            if await thumbnailService.hasThumbnail(for: asset) {
                skipped += 1
                continue
            }

            do {
                try await thumbnailService.generate(for: asset)
                generated += 1
            } catch {
                Logger.ui.error("Error generando thumbnail de video \(asset.filePath): \(error)")
            }
        }

        Logger.ui.info("Thumbnails de video completados: \(generated) generados, \(skipped) ya existían")
        await gridVM.refresh()
    }

    private func reclusterFaces() async {
        guard !isClustering else { return }
        isClustering = true
        clusterProgress = "Preparando caras..."
        defer {
            isClustering = false
            clusterProgress = ""
            resetCursor()
        }

        await clusteringService.backfillEmbeddings { progress in
            Task { @MainActor in
                clusterProgress = "\(progress.stage) \(progress.current)/\(progress.total)"
            }
        }

        let result = await clusteringService.reclusterAll { progress in
            Task { @MainActor in
                clusterProgress = "\(progress.stage) \(progress.current)/\(progress.total)"
            }
        }

        Logger.ui.info("Reagrupación de caras completada: \(result.clusters) clusters, \(result.autoAssigned) autoasignadas")
        inspectorFacesVersion += 1
        managerFacesVersion += 1
        await loadTagsAndPersons()
    }

    private func resetCursor() {
        NSCursor.arrow.set()
    }

    private func detectSources() async {
        isDetectingSources = true
        defer {
            isDetectingSources = false
            resetCursor()
        }
        do {
            let pending = try await assetRepo.allWithoutSource()
            let total = pending.count
            for (idx, asset) in pending.enumerated() {
                guard let id = asset.id else { continue }
                let result = SourceDetector.detect(filename: (asset.filePath as NSString).lastPathComponent)
                if result.source != .unknown {
                    try await assetRepo.updateSource(id: id, source: result.source.rawValue, account: result.account)
                }
                sourceDetectProgress = "Detectando \(idx + 1)/\(total)…"
            }
            sourceDetectProgress = ""
            await loadSourceSummary()
        } catch {
            Logger.ui.error("Error detectando origen: \(error)")
        }
    }

    private func loadSourceSummary() async {
        do {
            sourceSummary = try await assetRepo.sourceSummary()
            accountsCache.removeAll()
        } catch {
            Logger.ui.error("Error cargando orígenes: \(error)")
        }
    }

    private func loadAccounts(for source: String) async {
        guard accountsCache[source] == nil else { return }
        do {
            accountsCache[source] = try await assetRepo.accountsForSource(source)
        } catch {
            Logger.ui.error("Error cargando cuentas: \(error)")
        }
    }

    private func filterBySource(_ source: String, account: String?) async {
        selectedItem = nil
        await gridVM.apply(.source(source, account: account))
    }

    private func filterByTag(_ tag: Tag) async {
        guard let tagId = tag.id else { return }
        if selectedItem == .tag(tagId) {
            // Ya estaba seleccionado: onChange no dispara, refrescar a mano.
            await gridVM.apply(.tag(tagId))
        } else {
            selectedItem = .tag(tagId)
        }
    }

    private func loadTagsAndPersons() async {
        do {
            allTags = try await tagRepo.findAll()
            allPersons = try await personRepo.findAll()
        } catch {
            Logger.ui.error("Error cargando tags/personas: \(error)")
        }
    }

    // MARK: - FileWatcher

    private func startFileWatcher() {
        fileWatcher.onChange = { changedRoots in
            Task { await rescan(changedRoots) }
        }
        fileWatcher.watch(roots: libraryRoots)
    }

    private func startVolumeMonitor() {
        // Recargar las carpetas actualiza sus iconos y su tipo de volumen.
        volumeMonitor.onMount = { volume in
            Task {
                await libraryService.loadRoots()
                await rescan(libraryRoots.filter { $0.url.isDescendant(of: volume) || $0.path == volume.path })
            }
        }
        volumeMonitor.onUnmount = { _ in
            Task { await libraryService.loadRoots() }
        }
        volumeMonitor.start()
    }

    /// Escaneo en segundo plano, sin barra de progreso.
    private func rescan(_ roots: [LibraryRoot]) async {
        var scanned = false
        for root in roots {
            if await indexingService.scanRoot(root) { scanned = true }
        }
        guard scanned else { return }
        await libraryService.loadRoots()
        await reloadLibrary()
    }

    private func iconName(for root: LibraryRoot) -> String {
        guard root.exists else { return "folder.badge.questionmark" }
        switch root.storageKind {
        case .networkMounted:
            return "network"
        case .external:
            return "externaldrive"
        case .local:
            return "folder"
        }
    }
}
