import CoreGraphics

enum FaceCropGeometry {
    /// Recorte cuadrado en píxeles alrededor de una cara, con origen abajo a la
    /// izquierda como las coordenadas de Vision. `bbox` viene normalizado por
    /// separado en cada eje, así que el lado hay que medirlo en píxeles: en una
    /// foto no cuadrada, un cuadrado normalizado es un rectángulo y deformaba
    /// la cara. Cerca del borde se desplaza en vez de recortarse.
    static func square(around bbox: CGRect, in imageSize: CGSize, padding: CGFloat) -> CGRect {
        let wanted = max(bbox.width * imageSize.width, bbox.height * imageSize.height) * (1 + padding)
        let side = min(wanted, imageSize.width, imageSize.height)
        let x = bbox.midX * imageSize.width - side / 2
        let y = bbox.midY * imageSize.height - side / 2
        return CGRect(
            x: min(max(0, x), imageSize.width - side),
            y: min(max(0, y), imageSize.height - side),
            width: side,
            height: side
        )
    }
}
