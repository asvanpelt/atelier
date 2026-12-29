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
    @State private var libraryRoots: [LibraryRoot] = []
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
    @AppStorage("gridCellSize") private var cellSize: Double = 200
    @AppStorage("assetSortMode") private var assetSortModeRaw = AssetSortMode.importedNewest.rawValue
    @AppStorage("assetTypeFilter") private var assetTypeFilterRaw = AssetTypeFilter.all.rawValue
    @State private var showInspector = false
    @State private var inspectedAsset: Asset?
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
                            personRepo: personRepo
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
                    onClose: { showTagsManager = false },
                    onFilterByTag: { tag in
                        Task { await filterByTag(tag) }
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
            .searchable(text: $searchText, placement: .sidebar, prompt: "Buscar por nombre...")
            .onChange(of: searchText) { _, newValue in
                Task {
                    await gridVM.search(newValue)
                }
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

                    Button(action: { Task { await analyzeWithVision() } }) {
                        Label("Analizar Vision", systemImage: "eye")
                    }
                    .disabled(isScanning || isAnalyzing || gridVM.assets.isEmpty)
                    .help("Ejecutar OCR, clasificación y detección de rostros")

                    Button(action: { showTagsManager = true }) {
                        Label("Tags", systemImage: "tag")
                    }
                    .help("Administrar tags")

                    Button(action: { Task { await detectSources() } }) {
                        Label("Detectar origen", systemImage: "scope")
                    }
                    .disabled(isDetectingSources || gridVM.assets.isEmpty)
                    .help("Detectar origen y cuenta a partir del nombre de archivo")

                    Button(action: { Task { await reclusterFaces() } }) {
                        Label("Reagrupar caras", systemImage: "person.3.sequence.fill")
                    }
                    .disabled(isClustering)
                    .help("Calcular embeddings pendientes y agrupar rostros sin asignar")

                    Button(action: { openWindow(id: "organize") }) {
                        Label("Organizar", systemImage: "folder.badge.gearshape")
                    }
                    .help("Reorganizar físicamente los archivos en carpetas")

                    Button(action: { showInspector.toggle() }) {
                        Label("Inspector", systemImage: "sidebar.right")
                    }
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
                        Text("\(gridVM.assets.count) de \(gridVM.totalCount) archivos")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .task {
                await loadRoots()
                await applyGridDisplayOptions(reload: false)
                await gridVM.load()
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
                    await gridVM.filterByRoot(nil)
                case .faces:
                    // El contenido cambia a PeopleManagerView; el grid no se toca.
                    break
                case .root(let rootId):
                    if let root = libraryRoots.first(where: { $0.id == rootId }) {
                        await gridVM.filterByRoot(root.path)
                    }
                case .tag(let tagId):
                    await applyTagFilter(tagId)
                case .person(let personId):
                    await applyPersonFilter(personId)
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
                thumbnailService: thumbnailService
            )
        } else if libraryRoots.isEmpty && !showWelcome {
            emptyState
        } else if gridVM.assets.isEmpty && !gridVM.isLoading && !searchText.isEmpty {
            noSearchResults
        } else if gridVM.assets.isEmpty && !gridVM.isLoading {
            noResultsState
        } else {
            AssetGridView(
                assets: $gridVM.assets,
                cellSize: CGFloat(cellSize),
                isBlurred: thumbnailsBlurred,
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
                        let root = try await libraryService.addRoot(url: url)
                        libraryRoots.append(root)
                    } catch {
                        Logger.ui.error("Error agregando root: \(error)")
                    }
                }
            }
        }
    }

    private func loadRoots() async {
        await libraryService.loadRoots()
        let roots = libraryService.roots
        libraryRoots = roots
    }

    private func scanAll() async {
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

        for root in libraryRoots {
            await indexingService.scanRoot(root)
        }
        await libraryService.pruneUnavailableAssets()

        indexingService.onProgress = nil
        isScanning = false
        await gridVM.refresh()
    }

    private func scanSingle(_ root: LibraryRoot) async {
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

        await indexingService.scanRoot(root)

        indexingService.onProgress = nil
        isScanning = false
        await gridVM.refresh()
    }

    private func removeRoot(_ root: LibraryRoot) async {
        guard let id = root.id else { return }
        do {
            try await libraryService.removeRoot(id: id)
            libraryRoots.removeAll { $0.id == id }
            if selectedItem == .root(id) {
                selectedItem = .all
            }
            await gridVM.refresh()
        } catch {
            Logger.ui.error("Error eliminando root: \(error)")
        }
    }

    private func analyzeWithVision() async {
        isAnalyzing = true
        let assets = gridVM.assets.filter { $0.mediaType == .image }
        let total = assets.count

        for (index, asset) in assets.enumerated() {
            guard let id = asset.id else { continue }
            analyzeProgress = "Analizando \(index + 1)/\(total)..."
            await indexingService.runVisionPipeline(asset: asset, id: id)
        }

        analyzeProgress = ""
        isAnalyzing = false
        resetCursor()
        await loadTagsAndPersons()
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
        do {
            let assets = try await assetRepo.findBySource(source, account: account)
            await gridVM.filterByAssetIds(assets.compactMap(\.id))
            selectedItem = nil
        } catch {
            Logger.ui.error("Error filtrando por origen: \(error)")
        }
    }

    private func filterByTag(_ tag: Tag) async {
        guard let tagId = tag.id else { return }
        if selectedItem == .tag(tagId) {
            // Ya estaba seleccionado: onChange no dispara, refrescar a mano.
            await applyTagFilter(tagId)
        } else {
            selectedItem = .tag(tagId)
        }
    }

    private func applyTagFilter(_ tagId: Int64) async {
        do {
            let ids = try await tagRepo.assetsFor(tagId: tagId)
            await gridVM.filterByAssetIds(ids)
        } catch {
            Logger.ui.error("Error filtrando por tag: \(error)")
        }
    }

    private func applyPersonFilter(_ personId: Int64) async {
        do {
            let ids = try await personRepo.assetIdsFor(personId: personId)
            await gridVM.filterByAssetIds(ids)
        } catch {
            Logger.ui.error("Error filtrando por persona: \(error)")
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
        guard !libraryRoots.isEmpty else { return }

        fileWatcher.onChange = { [indexingService, gridVM] changedRoots in
            Task {
                for root in changedRoots {
                    await indexingService.scanRoot(root)
                }
                await gridVM.refresh()
            }
        }
        fileWatcher.watch(roots: libraryRoots)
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
