/// Lugar de "Administrar caras" al que lleva una cara.
enum FaceTarget: Hashable {
    case person(Int64)
    case cluster(Int64)
    case ungrouped

    init(_ face: FaceObservation) {
        if face.isConfirmed, let personId = face.personId {
            self = .person(personId)
        } else if let clusterId = face.clusterId {
            self = .cluster(clusterId)
        } else {
            self = .ungrouped
        }
    }
}
