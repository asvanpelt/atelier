import CoreGraphics

/// Alineación de caras para AdaFace. El modelo se entrenó con los ojos, la nariz
/// y la boca siempre en la misma posición; sin alinear, la inclinación y el
/// encuadre pesan tanto como la identidad.
enum FaceAlignment {
    /// Puntos en píxeles, con origen arriba a la izquierda.
    struct Landmarks {
        var leftEye: [CGPoint]
        var rightEye: [CGPoint]
        var noseCrest: [CGPoint]
        var lips: [CGPoint]
    }

    /// Posiciones estándar (ArcFace/AdaFace) en un recorte de 112×112:
    /// ojo izquierdo, ojo derecho, nariz y comisuras, según se ven en la imagen.
    static let template: [CGPoint] = [
        CGPoint(x: 38.2946, y: 51.6963),
        CGPoint(x: 73.5318, y: 51.5014),
        CGPoint(x: 56.0252, y: 71.7366),
        CGPoint(x: 41.5493, y: 92.3655),
        CGPoint(x: 70.7299, y: 92.2041)
    ]

    /// Transformación (rotación, escala y traslación) de la imagen al recorte.
    static func transform(for landmarks: Landmarks) -> CGAffineTransform? {
        guard var left = center(landmarks.leftEye), var right = center(landmarks.rightEye),
              let mouth = center(landmarks.lips) else { return nil }
        let down = CGPoint(x: mouth.x - (left.x + right.x) / 2, y: mouth.y - (left.y + right.y) / 2)
        // Qué ojo va a la izquierda depende de hacia dónde queda la boca; así
        // funciona también con caras giradas o cabeza abajo.
        if (right.x - left.x) * down.y - (right.y - left.y) * down.x < 0 {
            swap(&left, &right)
        }
        let axis = CGPoint(x: right.x - left.x, y: right.y - left.y)
        let toMouth = { (p: CGPoint) in p.x * down.x + p.y * down.y }
        let along = { (p: CGPoint) in p.x * axis.x + p.y * axis.y }
        guard let mouthLeft = landmarks.lips.min(by: { along($0) < along($1) }),
              let mouthRight = landmarks.lips.max(by: { along($0) < along($1) }),
              let noseTip = landmarks.noseCrest.max(by: { toMouth($0) < toMouth($1) }) else { return nil }
        return similarity(from: [left, right, noseTip, mouthLeft, mouthRight], to: template)
    }

    private static func center(_ points: [CGPoint]) -> CGPoint? {
        guard !points.isEmpty else { return nil }
        let n = CGFloat(points.count)
        return CGPoint(x: points.reduce(0) { $0 + $1.x } / n, y: points.reduce(0) { $0 + $1.y } / n)
    }

    /// Similitud de mínimos cuadrados entre dos conjuntos de puntos.
    static func similarity(from source: [CGPoint], to target: [CGPoint]) -> CGAffineTransform? {
        guard source.count == target.count, !source.isEmpty else { return nil }
        let n = CGFloat(source.count)
        let sx = source.reduce(0) { $0 + $1.x } / n, sy = source.reduce(0) { $0 + $1.y } / n
        let tx = target.reduce(0) { $0 + $1.x } / n, ty = target.reduce(0) { $0 + $1.y } / n
        var a: CGFloat = 0, b: CGFloat = 0, norm: CGFloat = 0
        for (s, t) in zip(source, target) {
            let px = s.x - sx, py = s.y - sy, qx = t.x - tx, qy = t.y - ty
            a += px * qx + py * qy
            b += px * qy - py * qx
            norm += px * px + py * py
        }
        guard norm > 0 else { return nil }
        a /= norm
        b /= norm
        guard a * a + b * b > 0 else { return nil }
        return CGAffineTransform(a: a, b: b, c: -b, d: a, tx: tx - a * sx + b * sy, ty: ty - b * sx - a * sy)
    }
}
