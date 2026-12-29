import CoreGraphics
import Foundation
import ImageIO
import GRDB
import Testing
@testable import Atelier

@Suite struct MigrationTests {
    @Test func freshDatabaseMigrates() throws {
        _ = try TestLibrary()
    }

    @Test func upgradesFromM005WithBackup() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("old.db")
        do {
            let pool = try DatabasePool(path: url.path)
            try Database.makeMigrator().migrate(pool, upTo: "M005_FaceClustering")
            try pool.write { db in
                try db.execute(sql: """
                    INSERT INTO assets (id, file_path, file_hash, file_size, mime_type, media_type, created_at, modified_at, imported_at)
                    VALUES (1, '/a.jpg', 'h', 1, 'image/jpeg', 'image', 0, 0, 0),
                           (2, '/b.jpg', 'i', 1, 'image/jpeg', 'image', 0, 0, 0);
                    UPDATE assets SET deleted_at = 1 WHERE id = 2;
                    INSERT INTO persons (id, name, created_at) VALUES (1, 'Ana', 0);
                    INSERT INTO face_observations (id, asset_id, bbox_x, bbox_y, bbox_w, bbox_h, person_id, is_confirmed, embedding)
                    VALUES (1, 1, 0, 0, 1, 1, 1, 1, x'00'), (2, 1, 0, 0, 1, 1, NULL, 1, x'00'),
                           (3, 2, 0, 0, 1, 1, 1, 1, x'00');
                    """)
            }
            try pool.close()
        }
        let database = Database()
        let backups = dir.appendingPathComponent("backups")
        try database.setup(at: url, backupsDir: backups)
        try database.pool.read { db in
            let columns = try db.columns(in: "library_roots").map(\.name)
            #expect(columns.contains("storage_kind"))
            // Solo se conserva el del archivo eliminado, que no se puede recalcular.
            #expect(try Int64.fetchAll(db, sql: "SELECT id FROM face_observations WHERE embedding IS NOT NULL") == [3])
            #expect(try Bool.fetchOne(db, sql: "SELECT is_confirmed FROM face_observations WHERE id = 1") == true)
            #expect(try Bool.fetchOne(db, sql: "SELECT is_confirmed FROM face_observations WHERE id = 2") == false)
        }
        let copies = try FileManager.default.contentsOfDirectory(atPath: backups.path)
        #expect(copies.count == 1)
    }
}

@Suite struct ScanTests {
    @Test func deletedFileComesBackWithItsTags() async throws {
        let lib = try TestLibrary()
        try lib.write("a.mov", "uno")
        try lib.write("b.mov", "dos")
        let root = try await lib.addRoot()
        await lib.indexing.scanRoot(root)
        let asset = try #require(try await lib.assets.findByPath(lib.file("a.mov").path))
        let tag = try await lib.tags.findOrCreate(namespace: nil, value: "x")
        try await lib.tags.assignTag(assetId: asset.id!, tagId: tag.id!, source: .manual)

        let aside = lib.base.appendingPathComponent("a.mov")
        try FileManager.default.moveItem(at: lib.file("a.mov"), to: aside)
        await lib.indexing.scanRoot(root)
        #expect(try await lib.assets.find(id: asset.id!)?.deletedAt != nil)

        try FileManager.default.moveItem(at: aside, to: lib.file("a.mov"))
        await lib.indexing.scanRoot(root)
        #expect(try await lib.assets.find(filter: .tag(tag.id!)).map(\.id) == [asset.id])
    }

    @Test func movedDuplicateKeepsIdentity() async throws {
        let lib = try TestLibrary()
        try lib.write("a.mov", "igual")
        try lib.write("b.mov", "igual")
        let root = try await lib.addRoot()
        await lib.indexing.scanRoot(root)
        let a = try #require(try await lib.assets.findByPath(lib.file("a.mov").path))
        let b = try #require(try await lib.assets.findByPath(lib.file("b.mov").path))

        try FileManager.default.moveItem(at: lib.file("b.mov"), to: lib.file("c.mov"))
        await lib.indexing.scanRoot(root)
        #expect(try await lib.assets.findByPath(lib.file("c.mov").path)?.id == b.id)
        #expect(try await lib.assets.findByPath(lib.file("a.mov").path)?.id == a.id)
        #expect(try await lib.assets.totalCount() == 2)
    }

    @Test func deletingOneCopyKeepsTheOther() async throws {
        let lib = try TestLibrary()
        try lib.write("a.mov", "igual")
        try lib.write("b.mov", "igual")
        let root = try await lib.addRoot()
        await lib.indexing.scanRoot(root)
        let b = try #require(try await lib.assets.findByPath(lib.file("b.mov").path))
        try FileManager.default.removeItem(at: lib.file("a.mov"))
        await lib.indexing.scanRoot(root)
        #expect(try await lib.assets.find(filter: .all).map(\.id) == [b.id])
    }

    @Test func caseOnlyRenameDoesNotDuplicate() async throws {
        let lib = try TestLibrary()
        try lib.write("a.mov", "uno")
        let root = try await lib.addRoot()
        await lib.indexing.scanRoot(root)
        try FileManager.default.moveItem(at: lib.file("a.mov"), to: lib.file("tmp.mov"))
        try FileManager.default.moveItem(at: lib.file("tmp.mov"), to: lib.file("A.mov"))
        await lib.indexing.scanRoot(root)
        #expect(try await lib.assets.totalCount() == 1)
    }

    @Test func emptyExternalVolumeDoesNotDelete() async throws {
        let lib = try TestLibrary()
        try lib.write("a.mov", "uno")
        let root = try await lib.addRoot(kind: .external)
        await lib.indexing.scanRoot(root)
        try FileManager.default.removeItem(at: lib.file("a.mov"))
        await lib.indexing.scanRoot(root)
        #expect(try await lib.assets.totalCount() == 1)
    }

    @MainActor @Test func pruneSkipsMissingRootsAndNestedRemovalKeepsFiles() async throws {
        let lib = try TestLibrary()
        let service = LibraryService(
            rootRepo: lib.roots, assetRepo: lib.assets,
            bookmarkManager: BookmarkManager(), thumbnailService: lib.thumbnails
        )
        let nested = lib.folder.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let parent = try await lib.addRoot()
        _ = try await lib.addRoot(nested)
        _ = try await lib.addRoot(URL(fileURLWithPath: "/Volumes/NoMontado-\(UUID())/Fotos"), kind: .external)
        await service.loadRoots()
        let unmounted = try #require(service.roots.last)

        let offline = try await lib.insertAsset(unmounted.path + "/x.jpg")
        let gone = try await lib.insertAsset(lib.file("gone.jpg").path)
        await service.pruneUnavailableAssets()
        #expect(try await lib.assets.find(id: offline)?.deletedAt == nil)
        #expect(try await lib.assets.find(id: gone)?.deletedAt != nil)

        let inner = try await lib.insertAsset(nested.path + "/y.jpg")
        let outer = try await lib.insertAsset(lib.file("z.jpg").path)
        try await service.removeRoot(id: parent.id!)
        #expect(try await lib.assets.find(id: inner)?.deletedAt == nil)
        #expect(try await lib.assets.find(id: outer)?.deletedAt != nil)
    }

    @Test func relocateMovesAssetPaths() async throws {
        let lib = try TestLibrary()
        let old = URL(fileURLWithPath: "/Fotos ñandú").path
        let root = try await lib.addRoot(URL(fileURLWithPath: old))
        let inside = try await lib.insertAsset(old + "/a.jpg")
        let sibling = try await lib.insertAsset(old + "2/a.jpg")
        try await lib.roots.relocate(id: root.id!, from: root.path, to: "/Nueva")
        #expect(try await lib.assets.find(id: inside)?.filePath == "/Nueva/a.jpg")
        #expect(try await lib.assets.find(id: sibling)?.filePath == old + "2/a.jpg")
    }

    @Test func accentedFolderIsRecognizedAsKnown() async throws {
        let lib = try TestLibrary()
        let dir = lib.folder.appendingPathComponent("Añoranza")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("uno".utf8).write(to: dir.appendingPathComponent("canción.mov"))
        let root = try await lib.addRoot(dir)
        await lib.indexing.scanRoot(root)
        await lib.indexing.scanRoot(root)
        #expect(try await lib.assets.totalCount() == 1)
        #expect(try await lib.assets.find(filter: .root(root.path)).count == 1)
    }

    @Test func updatePathReplacesDeletedRow() async throws {
        let lib = try TestLibrary()
        let live = try await lib.insertAsset("/a.jpg")
        _ = try await lib.insertAsset("/b.jpg", deleted: true)
        try await lib.assets.updatePath(id: live, newPath: "/b.jpg")
        #expect(try await lib.assets.findByPath("/b.jpg")?.id == live)
    }
}

@Suite struct WatcherTests {
    @Test func reportsDeletions() async throws {
        let lib = try TestLibrary()
        try lib.write("a.mov", "uno")
        let root = try await lib.addRoot()
        let watcher = FileWatcher(scanInterval: 0)
        #expect(watcher.scanInterval == 5)
        await confirmation { notified in
            watcher.onChange = { roots in
                #expect(roots.map(\.path) == [root.path])
                notified()
            }
            watcher.watch(roots: [root])
            try? await Task.sleep(for: .seconds(1))
            try? FileManager.default.removeItem(at: lib.file("a.mov"))
            try? await Task.sleep(for: .seconds(6))
            watcher.stop()
        }
    }
}

@Suite struct SearchTests {
    @Test func findsByEverySource() async throws {
        let lib = try TestLibrary()
        let byName = try await lib.insertAsset("/f/playa_100%.jpg")
        let byText = try await lib.insertAsset("/f/1.jpg")
        let byLabel = try await lib.insertAsset("/f/2.jpg")
        let byTag = try await lib.insertAsset("/f/3.jpg")
        let byPerson = try await lib.insertAsset("/f/4.jpg")
        let deleted = try await lib.insertAsset("/f/playa.jpg", deleted: true)

        try await lib.vision.saveOCR(assetId: byText, text: "Próxima reunión el martes", language: nil)
        try await lib.vision.saveClassifications(assetId: byLabel, [
            VisionClassification(assetId: byLabel, label: "blue_sky", confidence: 0.9)
        ])
        let tag = try await lib.tags.findOrCreate(namespace: "tema", value: "memes")
        try await lib.tags.assignTag(assetId: byTag, tagId: tag.id!, source: .manual)
        try await lib.tags.assignTag(assetId: deleted, tagId: tag.id!, source: .manual)
        let ana = try await lib.person("Ana")
        try await lib.saveFaces([lib.face(byPerson)])
        let face = try #require(try await lib.vision.facesFor(assetId: byPerson).first)
        try await lib.vision.confirmFace(id: face.id!, personId: ana)

        func ids(_ query: String, _ filter: AssetFilter = .all) async throws -> [Int64?] {
            try await lib.assets.find(filter: filter, query: query).map(\.id)
        }
        #expect(try await ids("playa") == [byName])
        #expect(try await ids("100%") == [byName])
        #expect(try await ids("reunion mart") == [byText])
        #expect(try await ids("sky") == [byLabel])
        #expect(try await ids("tema:memes") == [byTag])
        #expect(try await ids("ana") == [byPerson])
        #expect(try await ids("memes ana").isEmpty)
        #expect(try await ids("memes", .person(ana)).isEmpty)
        #expect(try await ids("jpg", .tag(tag.id!)) == [byTag])
        #expect(try await lib.tags.assetCounts() == [tag.id!: 1])
        // Entradas que podrían romper la sintaxis de FTS5 o LIKE.
        for odd in ["\"", "-", "*", "a\"b", "NOT", "(", "'", "\\", "日本"] {
            _ = try await ids(odd)
        }
    }

    @MainActor @Test func filterSurvivesSortingAndRefresh() async throws {
        let lib = try TestLibrary()
        let old = try await lib.insertAsset("/f/1.jpg", created: Date(timeIntervalSince1970: 1))
        let new = try await lib.insertAsset("/f/2.jpg", created: Date(timeIntervalSince1970: 2))
        _ = try await lib.insertAsset("/f/3.jpg")
        let tag = try await lib.tags.findOrCreate(namespace: nil, value: "x")
        for id in [old, new] { try await lib.tags.assignTag(assetId: id, tagId: tag.id!, source: .manual) }

        let vm = GridViewModel(assetRepo: lib.assets, thumbnailService: lib.thumbnails)
        await vm.apply(.tag(tag.id!))
        #expect(vm.assets.map(\.id) == [new, old])
        await vm.setDisplayOptions(sortMode: .createdOldest, typeFilter: .all)
        #expect(vm.assets.map(\.id) == [old, new])
        await vm.refresh()
        #expect(vm.assets.map(\.id) == [old, new])
        #expect(vm.totalCount == 3)
    }
}

@Suite struct FaceTests {
    @Test(arguments: [CGSize(width: 1080, height: 1920), CGSize(width: 1920, height: 1080), CGSize(width: 500, height: 500)])
    func cropIsSquareAndInside(size: CGSize) {
        let bounds = CGRect(origin: .zero, size: size)
        for origin in [0.0, 0.4, 0.85] {
            let bbox = CGRect(x: origin, y: origin, width: 0.15, height: 0.15 * size.width / size.height)
            let rect = FaceCropGeometry.square(around: bbox, in: size, padding: 0.25)
            #expect(abs(rect.width - rect.height) < 0.001)
            #expect(bounds.insetBy(dx: -0.001, dy: -0.001).contains(rect))
        }
        let huge = FaceCropGeometry.square(around: CGRect(x: 0, y: 0, width: 1, height: 1), in: size, padding: 0.25)
        #expect(huge.width == min(size.width, size.height))
    }

    @Test func reanalysisKeepsAssignedFaces() async throws {
        let lib = try TestLibrary()
        let asset = try await lib.insertAsset("/a.jpg")
        try await lib.saveFaces([lib.face(asset, x: 0.1), lib.face(asset, x: 0.6)])
        let first = try #require(try await lib.vision.facesFor(assetId: asset).first { $0.bboxX < 0.3 })
        let ana = try await lib.person("Ana")
        try await lib.vision.confirmFace(id: first.id!, personId: ana)

        // La misma cara casi en el mismo sitio, una nueva, y la de 0.6 ya no está.
        try await lib.vision.reconcileFaces(
            assetId: asset, detected: [lib.face(asset, x: 0.11), lib.face(asset, x: 0.35)], contentChanged: false
        )
        let faces = try await lib.vision.facesFor(assetId: asset)
        #expect(faces.count == 2)
        #expect(faces.filter { $0.personId == ana }.map(\.id) == [first.id])
        #expect(faces.contains { $0.bboxX == 0.35 })
    }

    @Test func rejectedFaceIsNotReassigned() async throws {
        let lib = try TestLibrary()
        let asset = try await lib.insertAsset("/a.jpg")
        let ana = try await lib.person("Ana")
        for x in [0.0, 0.3, 0.6] {
            try await lib.saveFaces([lib.face(asset, x: x, embedding: unitEmbedding(0))])
        }
        let faces = try await lib.vision.facesFor(assetId: asset)
        try await lib.vision.confirmFace(id: faces[0].id!, personId: ana)
        try await lib.vision.confirmFace(id: faces[1].id!, personId: ana)
        try await lib.vision.rejectFace(id: faces[1].id!)

        let result = await lib.clustering.reclusterAll()
        #expect(result.autoAssigned == 1)
        #expect(result.clusters == 1)
        let after = try await lib.vision.facesFor(assetId: asset)
        #expect(after.first { $0.id == faces[1].id }?.personId == nil)
        #expect(after.first { $0.id == faces[2].id }?.personId == ana)
        #expect(try await lib.vision.clusterSummary().map(\.sample.id) == [faces[1].id])

        // Al eliminar a la persona, sus caras vuelven a poder agruparse.
        try await lib.persons.delete(id: ana)
        await lib.clustering.reclusterAll()
        #expect(try await lib.vision.clusterSummary().map(\.count) == [3])
    }

    @Test(arguments: [0.0, 0.6, 2.5, .pi])
    func alignmentUndoesRotationAndScale(angle: Double) throws {
        // La plantilla girada, ampliada y desplazada tiene que volver a su sitio.
        let place = CGAffineTransform(translationX: 400, y: 300).rotated(by: angle).scaledBy(x: 3, y: 3)
        let p = FaceAlignment.template.map { $0.applying(place) }
        for eyes in [(p[0], p[1]), (p[1], p[0])] {
            let transform = try #require(FaceAlignment.transform(for: .init(
                leftEye: [eyes.0], rightEye: [eyes.1], noseCrest: [p[2]], lips: [p[3], p[4]]
            )))
            for (point, target) in zip(p, FaceAlignment.template) {
                let result = point.applying(transform)
                #expect(hypot(result.x - target.x, result.y - target.y) < 0.01)
            }
        }
    }

    @Test func groupingDoesNotDependOnOrderNorChain() {
        func vector(_ degrees: Float) -> [Float] { [cos(degrees * .pi / 180), sin(degrees * .pi / 180)] }
        // 0° y 100° son distintas aunque las intermedias las conecten.
        let angles: [Float] = [0, 5, 10, 90, 95, 100, 200]
        let orders: [[Float]] = [angles, angles.reversed(), [95, 0, 200, 100, 10, 90, 5]]
        for order in orders {
            let groups = FaceGrouping.groups(order.map(vector), maxDistance: 0.3)
            #expect(Set(groups.map { Set($0.map { order[$0] }) }) == [[0, 5, 10], [90, 95, 100], [200]])
        }
        let chained = FaceGrouping.groups(stride(from: Float(0), through: 180, by: 20).map(vector), maxDistance: 0.3)
        #expect(chained.count > 1)
        #expect(FaceGrouping.groups([], maxDistance: 0.3).isEmpty)
    }

    @Test func oldEmbeddingsAreRecalculatedAndIgnored() async throws {
        let lib = try TestLibrary()
        let asset = try await lib.insertAsset("/a.jpg")
        var old = lib.face(asset, embedding: unitEmbedding(0))
        old.embeddingVersion = 1
        try await lib.saveFaces([old, lib.face(asset, x: 0.6, embedding: unitEmbedding(0))])
        #expect(try await lib.vision.facesNeedingEmbedding().map(\.bboxX) == [0.1])
        #expect(try await lib.vision.facesWithEmbeddingUnassigned().map(\.bboxX) == [0.6])
        let id = try #require(try await lib.vision.facesNeedingEmbedding().first?.id)
        try await lib.vision.updateEmbedding(id: id, data: unitEmbedding(1))
        #expect(try await lib.vision.facesNeedingEmbedding().isEmpty)
    }

    @Test func faceTargetAndCountsMatchManager() async throws {
        let lib = try TestLibrary()
        let live = try await lib.insertAsset("/a.jpg")
        let deleted = try await lib.insertAsset("/b.jpg", deleted: true)
        let ana = try await lib.person("Ana")
        var assigned = lib.face(live, x: 0.1)
        assigned.personId = ana
        assigned.isConfirmed = true
        assigned.clusterId = 7
        var gone = assigned
        gone.assetId = deleted
        var grouped = lib.face(live, x: 0.5)
        grouped.clusterId = 7
        try await lib.saveFaces([assigned, gone, grouped, lib.face(live, x: 0.8)])

        let faces = try await lib.vision.facesFor(assetId: live).sorted { $0.bboxX < $1.bboxX }
        #expect(faces.map(FaceTarget.init) == [.person(ana), .cluster(7), .ungrouped])
        // Las caras de fotos eliminadas no se cuentan ni se muestran.
        #expect(try await lib.vision.faceCountFor(personId: ana) == 1)
        #expect(try await lib.vision.confirmedFacesFor(personId: ana).map(\.assetId) == [live])
        #expect(try await lib.vision.faceCountFor(clusterId: 7) == 1)
    }

    @Test func analysisIsPendingUntilItSucceeds() async throws {
        let lib = try TestLibrary()
        // Una foto lisa: sin caras, texto ni etiquetas también queda analizada.
        let context = try #require(CGContext(
            data: nil, width: 200, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let url = lib.file("lisa.png")
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))

        let plain = try await lib.insertAsset(url.path)
        let missing = try await lib.insertAsset("/no-existe.jpg")
        _ = try await lib.insertAsset("/eliminada.jpg", deleted: true)
        #expect(try await lib.vision.pendingAnalysisCount() == 2)

        for asset in try await lib.vision.assetsPendingAnalysis() {
            let succeeded = await lib.indexing.runVisionPipeline(asset: asset, id: asset.id!)
            #expect(succeeded == (asset.id == plain))
        }
        #expect(try await lib.vision.isAnalyzed(assetId: plain))
        #expect(try await lib.vision.assetsPendingAnalysis().map(\.id) == [missing])

        try await lib.vision.invalidateAnalysis(assetId: plain)
        #expect(try await lib.vision.pendingAnalysisCount() == 2)
    }

    @Test func detectedLabelsAreCountedFilteredAndExported() async throws {
        let lib = try TestLibrary()
        let a = try await lib.insertAsset("/a.jpg")
        let b = try await lib.insertAsset("/b.jpg")
        let deleted = try await lib.insertAsset("/c.jpg", deleted: true)
        for (id, labels) in [(a, ["dog", "hot_dog"]), (b, ["hot_dog"]), (deleted, ["dog"])] {
            try await lib.vision.saveClassifications(assetId: id, labels.map {
                VisionClassification(assetId: id, label: $0, confidence: 0.9)
            })
            try await lib.vision.markAnalyzed(assetId: id)
        }
        try await lib.vision.saveOCR(assetId: b, text: "=Hola; \"año\"", language: "es")

        #expect(try await lib.vision.labelCounts().map { "\($0.label):\($0.count)" } == ["hot_dog:2", "dog:1"])
        // La etiqueta es exacta: "dog" no trae "hot_dog".
        #expect(try await lib.assets.find(filter: .label("dog")).map(\.id) == [a])

        let export = try await lib.vision.analysisExport()
        #expect(export.map(\.path) == ["/a.jpg", "/b.jpg"])
        let csv = CSV.data(header: ["A", "T"], rows: export.map { [$0.path, $0.text] }, separator: ";")
        #expect(String(decoding: csv, as: UTF8.self)
            == "\u{FEFF}\"A\";\"T\"\r\n\"/a.jpg\";\"\"\r\n\"/b.jpg\";\"'=Hola; \"\"año\"\"\"\r\n")
        #expect(VisionService.supportedLabels.count > 500)
    }

    @Test func deletedAssetsAreHidden() async throws {
        let lib = try TestLibrary()
        let live = try await lib.insertAsset("/a.jpg")
        let deleted = try await lib.insertAsset("/b.jpg", deleted: true)
        try await lib.saveFaces([lib.face(live), lib.face(live, x: 0.7), lib.face(deleted)])
        #expect(try await lib.vision.unassignedFaceCount() == 2)
        #expect(try await lib.vision.unclusteredFaces().count == 2)
        #expect(try await lib.vision.facesNeedingEmbedding().count == 2)
    }

    @Test func bundledModelProducesNormalizedEmbeddings() async throws {
        let lib = try TestLibrary()
        let context = try #require(CGContext(
            data: nil, width: 300, height: 600, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.8, green: 0.6, blue: 0.5, alpha: 1))
        context.fill(CGRect(x: 50, y: 100, width: 200, height: 300))
        let url = lib.base.appendingPathComponent("cara.png")
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))

        let boxes = [CGRect(x: 0.2, y: 0.2, width: 0.5, height: 0.3), CGRect(x: 0.8, y: 0.9, width: 0.2, height: 0.1)]
        let results = try await VisionService().runFaceEmbeddings(url: url, bboxes: boxes)
        #expect(results.count == 2)
        for data in results {
            let vector = try #require(data.flatMap(VisionService.decodeFloatEmbedding))
            #expect(abs(VisionService.distance(vector, vector)) < 0.001)
        }
    }
}
