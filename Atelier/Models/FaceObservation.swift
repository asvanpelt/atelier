import Foundation
import GRDB

struct FaceObservation: Codable {
    var id: Int64?
    var assetId: Int64
    var bboxX: Double
    var bboxY: Double
    var bboxW: Double
    var bboxH: Double
    var quality: Double?
    var personId: Int64?
    var confidence: Double?
    var isConfirmed: Bool
    var isReference: Bool
    var embedding: Data?
    var clusterId: Int64?
    var embeddingVersion = currentEmbeddingVersion

    /// Subirla cuando cambie el modelo o la preparación de la cara: los
    /// embeddings de otra versión se ignoran y se recalculan.
    static let currentEmbeddingVersion = 2

    var hasCurrentEmbedding: Bool {
        embeddingVersion == Self.currentEmbeddingVersion && VisionService.isFaceEmbeddingData(embedding)
    }

    enum Columns {
        static let id = Column(CodingKeys.id)
        static let assetId = Column(CodingKeys.assetId)
        static let personId = Column(CodingKeys.personId)
        static let confidence = Column(CodingKeys.confidence)
        static let isConfirmed = Column(CodingKeys.isConfirmed)
        static let isReference = Column(CodingKeys.isReference)
        static let embedding = Column(CodingKeys.embedding)
        static let clusterId = Column(CodingKeys.clusterId)
    }

    enum CodingKeys: String, CodingKey {
        case id
        case assetId = "asset_id"
        case bboxX = "bbox_x"
        case bboxY = "bbox_y"
        case bboxW = "bbox_w"
        case bboxH = "bbox_h"
        case quality
        case personId = "person_id"
        case confidence
        case isConfirmed = "is_confirmed"
        case isReference = "is_reference"
        case embedding
        case clusterId = "cluster_id"
        case embeddingVersion = "embedding_version"
    }
}

extension FaceObservation: FetchableRecord, MutablePersistableRecord, TableRecord {
    static let databaseTableName = "face_observations"

    mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}

extension FaceObservation {
    /// Intersección sobre unión de los dos recuadros (0...1).
    func overlap(with other: FaceObservation) -> Double {
        let a = CGRect(x: bboxX, y: bboxY, width: bboxW, height: bboxH)
        let b = CGRect(x: other.bboxX, y: other.bboxY, width: other.bboxW, height: other.bboxH)
        let shared = a.intersection(b)
        guard !shared.isNull else { return 0 }
        let sharedArea = shared.width * shared.height
        let union = a.width * a.height + b.width * b.height - sharedArea
        return union > 0 ? sharedArea / union : 0
    }
}
