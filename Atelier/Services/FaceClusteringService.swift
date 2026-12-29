import Foundation
import Vision

actor FaceClusteringService {
    private let visionRepo: VisionRepository
    private let assetRepo: AssetRepository
    private let visionService: VisionService

    /// Medidos con caras alineadas: la misma persona suele quedar por debajo de
    /// 0,60 y personas distintas alrededor de 1.
    static let autoAssignThreshold: Float = 0.60
    static let defaultClusterThreshold: Float = 0.70
    /// La clave anterior guardaba valores de otra escala.
    static let clusterThresholdKey = "faceClusterDistance"

    /// Muestras de una persona con las que se compara una cara.
    private static let samplesToMatch = 3

    init(visionRepo: VisionRepository, assetRepo: AssetRepository, visionService: VisionService) {
        self.visionRepo = visionRepo
        self.assetRepo = assetRepo
        self.visionService = visionService
    }

    struct Progress {
        let stage: String
        let current: Int
        let total: Int
    }

    func backfillEmbeddings(progress: (@Sendable (Progress) -> Void)? = nil) async {
        let pending: [FaceObservation]
        do {
            pending = try await visionRepo.facesNeedingEmbedding()
        } catch {
            Logger.indexing.error("Error fetching faces sin embedding: \(error)")
            return
        }
        let total = pending.count
        var done = 0
        // Vienen ordenadas por asset: cada foto se abre una sola vez.
        for faces in Dictionary(grouping: pending, by: \.assetId).sorted(by: { $0.key < $1.key }).map(\.value) {
            await computeEmbeddings(for: faces)
            done += faces.count
            progress?(Progress(stage: "Calculando embeddings", current: done, total: total))
        }
    }

    /// Calcula y guarda los embeddings de caras que pertenecen al mismo asset.
    func computeEmbeddings(for faces: [FaceObservation]) async {
        guard let assetId = faces.first?.assetId else { return }
        do {
            guard let asset = try await assetRepo.find(id: assetId), asset.exists else { return }
            let bboxes = faces.map { CGRect(x: $0.bboxX, y: $0.bboxY, width: $0.bboxW, height: $0.bboxH) }
            let embeddings = try await visionService.runFaceEmbeddings(url: asset.fileURL, bboxes: bboxes)
            for (face, data) in zip(faces, embeddings) {
                guard let faceId = face.id, let data else { continue }
                try await visionRepo.updateEmbedding(id: faceId, data: data)
            }
        } catch {
            Logger.indexing.warning("Error computando embeddings del asset \(assetId): \(error)")
        }
    }

    /// Asigna las caras cercanas a una persona conocida y agrupa el resto.
    @discardableResult
    func reclusterAll(progress: (@Sendable (Progress) -> Void)? = nil) async -> (autoAssigned: Int, clusters: Int) {
        do {
            try await visionRepo.deleteDuplicateUnassignedFaces()

            let personSamples = samplesByPerson(try await visionRepo.confirmedFacesWithEmbedding())
            let rejected = try await visionRepo.rejectedPersons()
            let faces = try await visionRepo.facesWithEmbeddingUnassigned().compactMap { face in
                face.id.flatMap { id in
                    face.embedding.flatMap(VisionService.decodeFloatEmbedding).map { (id: id, vector: $0) }
                }
            }

            var personByFace: [Int64: Int64] = [:]
            var pending: [(id: Int64, vector: [Float])] = []
            for (idx, face) in faces.enumerated() {
                progress?(Progress(stage: "Buscando personas", current: idx + 1, total: faces.count))
                if let person = closestPerson(
                    to: [face.vector], in: personSamples, excluding: rejected[face.id] ?? []
                ) {
                    personByFace[face.id] = person
                } else {
                    pending.append(face)
                }
            }

            progress?(Progress(stage: "Agrupando caras", current: 0, total: pending.count))
            var clusterByFace: [Int64: Int64] = [:]
            var clusters: Int64 = 0
            for group in FaceGrouping.groups(pending.map(\.vector), maxDistance: clusterThreshold) {
                let members = group.map { pending[$0] }
                // Una cara difícil puede no parecerse sola a la persona, pero sí
                // su grupo. Si el usuario descartó a alguien, vale para todo el grupo.
                let excluded = members.reduce(into: Set<Int64>()) { $0.formUnion(rejected[$1.id] ?? []) }
                if let person = closestPerson(to: members.map(\.vector), in: personSamples, excluding: excluded) {
                    for member in members { personByFace[member.id] = person }
                } else {
                    clusters += 1
                    for member in members { clusterByFace[member.id] = clusters }
                }
            }

            try await visionRepo.applyClustering(persons: personByFace, clusters: clusterByFace)
            return (personByFace.count, Int(clusters))
        } catch {
            Logger.indexing.error("Error reclustering: \(error)")
            return (0, 0)
        }
    }

    /// Persona más cercana al conjunto de caras, si está dentro del umbral.
    private func closestPerson(
        to vectors: [[Float]], in samples: [Int64: [[Float]]], excluding excluded: Set<Int64>
    ) -> Int64? {
        samples
            .filter { !excluded.contains($0.key) }
            .compactMap { person, known -> (person: Int64, distance: Float)? in
                let distances = vectors.compactMap {
                    FaceGrouping.distance(from: $0, toNearest: Self.samplesToMatch, of: known)
                }
                guard !distances.isEmpty else { return nil }
                return (person, distances.reduce(0, +) / Float(distances.count))
            }
            .filter { $0.distance < Self.autoAssignThreshold }
            .min { $0.distance < $1.distance }?
            .person
    }

    private func samplesByPerson(_ faces: [FaceObservation]) -> [Int64: [[Float]]] {
        var dict: [Int64: [[Float]]] = [:]
        for face in faces {
            guard let pid = face.personId,
                  let embedding = face.embedding.flatMap(VisionService.decodeFloatEmbedding) else { continue }
            dict[pid, default: []].append(embedding)
        }
        return dict
    }

    private var clusterThreshold: Float {
        let stored = UserDefaults.standard.double(forKey: Self.clusterThresholdKey)
        return stored > 0 ? Float(stored) : Self.defaultClusterThreshold
    }
}
