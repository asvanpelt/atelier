import Accelerate

/// Agrupa embeddings por similitud media entre grupos. A diferencia de asignar
/// cada cara al vecino más cercano, el resultado no depende del orden y una
/// sola pareja parecida no une a dos personas.
enum FaceGrouping {
    /// Índices de cada grupo, en el orden de su primera cara. Los vectores
    /// tienen que estar normalizados; `maxDistance` es distancia coseno.
    static func groups(_ vectors: [[Float]], maxDistance: Float) -> [[Int]] {
        // La similitud media entre dos grupos es el producto de sus sumas
        // dividido por los tamaños: no hace falta guardar la matriz N×N.
        var sums = vectors
        var members = vectors.indices.map { [$0] }
        var active = Set(vectors.indices)
        var finished: [[Int]] = []
        var chain: [Int] = []

        func distance(_ a: Int, _ b: Int) -> Float {
            1 - vDSP.dot(sums[a], sums[b]) / Float(members[a].count * members[b].count)
        }

        // Cadena de vecinos más cercanos: cuando dos grupos son recíprocamente
        // los más cercanos se unen, o quedan cerrados si ya están lejos.
        while let start = chain.last ?? active.min() {
            if chain.isEmpty { chain.append(start) }
            let previous = chain.count > 1 ? chain[chain.count - 2] : nil
            var best: (index: Int, distance: Float)? = previous.map { ($0, distance(start, $0)) }
            for other in active where other != start && other != previous {
                let d = distance(start, other)
                if best == nil || d < best!.distance { best = (other, d) }
            }

            guard let best, best.distance < maxDistance else {
                // Nada a su alcance, y unir otros grupos no lo acercará.
                finished.append(members[start])
                active.remove(start)
                chain.removeLast()
                continue
            }
            if best.index == previous {
                chain.removeLast(2)
                sums[best.index] = vDSP.add(sums[best.index], sums[start])
                members[best.index] += members[start]
                active.remove(start)
            } else {
                chain.append(best.index)
            }
        }
        return finished.map { $0.sorted() }.sorted { $0[0] < $1[0] }
    }

    /// Distancia media a las `count` muestras más cercanas.
    static func distance(from vector: [Float], toNearest count: Int, of samples: [[Float]]) -> Float? {
        guard !samples.isEmpty else { return nil }
        let nearest = samples.map { VisionService.distance(vector, $0) }.sorted().prefix(count)
        return nearest.reduce(0, +) / Float(nearest.count)
    }
}
