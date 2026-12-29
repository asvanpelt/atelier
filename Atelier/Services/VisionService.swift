import Accelerate
import Foundation
import Vision
import AppKit
@preconcurrency import CoreML
import CoreVideo

actor VisionService {

    private static let maxPixelSize: CGFloat = 2048
    private static let faceEmbeddingDimension = 512
    private static let faceEmbeddingInputSize = 112

    private var faceEmbeddingModel: MLModel?

    struct OCRResult {
        let text: String
        let language: String?
    }

    struct ClassificationResult {
        let label: String
        let confidence: Double
    }

    struct FaceResult {
        let bboxX: Double
        let bboxY: Double
        let bboxW: Double
        let bboxH: Double
        let quality: Double?
    }

    struct VisionPipelineResult {
        let ocr: [OCRResult]
        let classifications: [ClassificationResult]
        let faces: [FaceResult]
    }

    func runVision(url: URL) async throws -> VisionPipelineResult {
        guard let image = loadCGImage(from: url) else {
            throw VisionError.invalidImage
        }

        let ocr = try runOCR(on: image)
        let classifications = try runClassification(on: image)
        let faces = try runFaceDetection(on: image)

        return VisionPipelineResult(ocr: ocr, classifications: classifications, faces: faces)
    }

    func runOCR(url: URL) async throws -> [OCRResult] {
        guard let image = loadCGImage(from: url) else {
            throw VisionError.invalidImage
        }
        return try runOCR(on: image)
    }

    func runClassification(url: URL) async throws -> [ClassificationResult] {
        guard let image = loadCGImage(from: url) else {
            throw VisionError.invalidImage
        }
        return try runClassification(on: image)
    }

    func runFaceDetection(url: URL) async throws -> [FaceResult] {
        guard let image = loadCGImage(from: url) else {
            throw VisionError.invalidImage
        }
        return try runFaceDetection(on: image)
    }

    /// Todas las etiquetas que Vision puede asignar, en inglés.
    static let supportedLabels: [String] = (try? VNClassifyImageRequest().supportedIdentifiers()) ?? []

    // Las peticiones de Vision se ejecutan de forma síncrona dentro de
    // perform(); con continuation + completion handler, un error reanudaba
    // la continuación dos veces (handler y catch) y abortaba el proceso.

    private func runOCR(on image: CGImage) throws -> [OCRResult] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["es", "en", "fr", "pt", "de", "it"]
        request.automaticallyDetectsLanguage = true

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try handler.perform([request])

        guard let observations = request.results else { return [] }

        var results: [OCRResult] = []
        for observation in observations {
            guard let candidate = observation.topCandidates(1).first else { continue }
            if candidate.confidence > 0.3 {
                results.append(OCRResult(text: candidate.string, language: nil))
            }
        }
        return results
    }

    private func runClassification(on image: CGImage) throws -> [ClassificationResult] {
        let request = VNClassifyImageRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try handler.perform([request])

        guard let observations = request.results else { return [] }

        return observations
            .filter { $0.confidence > 0.3 }
            .sorted { $0.confidence > $1.confidence }
            .prefix(20)
            .map { ClassificationResult(label: $0.identifier, confidence: Double($0.confidence)) }
    }

    private func runFaceDetection(on image: CGImage) throws -> [FaceResult] {
        let request = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try handler.perform([request])

        guard let observations = request.results else { return [] }

        return observations.map { obs in
            let bbox = obs.boundingBox
            return FaceResult(
                bboxX: bbox.origin.x,
                bboxY: bbox.origin.y,
                bboxW: bbox.width,
                bboxH: bbox.height,
                quality: nil
            )
        }
    }

    /// Embeddings de varias caras de una misma imagen, que se decodifica una sola vez.
    func runFaceEmbeddings(url: URL, bboxes: [CGRect]) async throws -> [Data?] {
        guard let image = loadCGImage(from: url) else { throw VisionError.invalidImage }
        let model = try loadFaceEmbeddingModel()
        var results: [Data?] = []
        for bbox in bboxes {
            results.append(try await faceEmbedding(in: image, bbox: bbox, model: model))
        }
        return results
    }

    private func faceEmbedding(in image: CGImage, bbox: CGRect, model: MLModel) async throws -> Data? {
        let transform = alignment(of: bbox, in: image) ?? Self.unalignedTransform(of: bbox, in: image)
        // La cara y su espejo se promedian: compensa la pose y la luz lateral.
        var sum = [Float](repeating: 0, count: Self.faceEmbeddingDimension)
        for mirrored in [false, true] {
            let pixelBuffer = try makeFaceBuffer(from: image, transform: transform, mirrored: mirrored)
            let input = try MLDictionaryFeatureProvider(dictionary: [
                "face_image": MLFeatureValue(pixelBuffer: pixelBuffer)
            ])
            let output = try await model.prediction(from: input)
            guard let embedding = output.featureValue(for: "embedding")?.multiArrayValue,
                  embedding.count == Self.faceEmbeddingDimension else { return nil }
            sum = vDSP.add(sum, Self.normalized((0..<embedding.count).map { Float(truncating: embedding[$0]) }))
        }
        return Self.normalized(sum).withUnsafeBufferPointer { Data(buffer: $0) }
    }

    /// Lleva ojos, nariz y boca a la posición que espera el modelo.
    private func alignment(of bbox: CGRect, in image: CGImage) -> CGAffineTransform? {
        let request = VNDetectFaceLandmarksRequest()
        request.inputFaceObservations = [VNFaceObservation(boundingBox: bbox)]
        try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        guard let found = request.results?.first?.landmarks,
              let leftEye = found.leftEye, let rightEye = found.rightEye,
              let nose = found.noseCrest, let lips = found.outerLips else { return nil }

        let size = CGSize(width: image.width, height: image.height)
        func points(_ region: VNFaceLandmarkRegion2D) -> [CGPoint] {
            region.pointsInImage(imageSize: size).map { CGPoint(x: $0.x, y: size.height - $0.y) }
        }
        return FaceAlignment.transform(for: .init(
            leftEye: points(leftEye), rightEye: points(rightEye), noseCrest: points(nose), lips: points(lips)
        ))
    }

    /// Recorte cuadrado sin alinear, para caras en las que no se encuentran los rasgos.
    private static func unalignedTransform(of bbox: CGRect, in image: CGImage) -> CGAffineTransform {
        let size = CGSize(width: image.width, height: image.height)
        let square = FaceCropGeometry.square(around: bbox, in: size, padding: 0.25)
        let scale = CGFloat(faceEmbeddingInputSize) / square.width
        return CGAffineTransform(
            a: scale, b: 0, c: 0, d: scale,
            tx: -square.minX * scale, ty: -(size.height - square.maxY) * scale
        )
    }

    nonisolated static func isFaceEmbeddingData(_ data: Data?) -> Bool {
        data?.count == faceEmbeddingDimension * MemoryLayout<Float>.size
    }

    nonisolated static func decodeFloatEmbedding(_ data: Data) -> [Float]? {
        guard isFaceEmbeddingData(data) else { return nil }
        return data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.bindMemory(to: Float.self).baseAddress else {
                return nil
            }
            return Array(UnsafeBufferPointer(start: baseAddress, count: faceEmbeddingDimension))
        }
    }

    /// Distancia coseno entre vectores ya normalizados.
    nonisolated static func distance(_ a: [Float], _ b: [Float]) -> Float {
        1 - vDSP.dot(a, b)
    }

    private func loadFaceEmbeddingModel() throws -> MLModel {
        if let faceEmbeddingModel {
            return faceEmbeddingModel
        }

        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all

        let fileManager = FileManager.default
        let appSupport = try fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let modelCacheDirectory = appSupport
            .appendingPathComponent("Atelier", isDirectory: true)
            .appendingPathComponent("CompiledModels", isDirectory: true)
        try fileManager.createDirectory(at: modelCacheDirectory, withIntermediateDirectories: true)

        let compiledURL = modelCacheDirectory.appendingPathComponent("AdaFace_IR18.mlmodelc", isDirectory: true)
        if fileManager.fileExists(atPath: compiledURL.path),
           let model = try? MLModel(contentsOf: compiledURL, configuration: configuration) {
            faceEmbeddingModel = model
            return model
        }

        if fileManager.fileExists(atPath: compiledURL.path) {
            try fileManager.removeItem(at: compiledURL)
        }

        guard let packageURL = AppResources.bundle.url(
            forResource: "AdaFace_IR18",
            withExtension: "mlpackage",
            subdirectory: "Models"
        ) else {
            throw VisionError.faceEmbeddingModelMissing
        }

        let temporaryCompiledURL = try MLModel.compileModel(at: packageURL)
        try fileManager.copyItem(at: temporaryCompiledURL, to: compiledURL)
        let model = try MLModel(contentsOf: compiledURL, configuration: configuration)
        faceEmbeddingModel = model
        return model
    }

    /// `transform` va de píxeles de la imagen a píxeles del recorte, ambos con
    /// el origen arriba a la izquierda.
    private func makeFaceBuffer(
        from image: CGImage, transform: CGAffineTransform, mirrored: Bool
    ) throws -> CVPixelBuffer {
        let size = Self.faceEmbeddingInputSize
        var pixelBuffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            size,
            size,
            kCVPixelFormatType_32BGRA,
            attributes as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let pixelBuffer else {
            throw VisionError.pixelBufferCreationFailed
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(pixelBuffer),
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else {
            throw VisionError.pixelBufferCreationFailed
        }

        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        context.interpolationQuality = .high
        // CGContext tiene el origen abajo.
        context.translateBy(x: 0, y: CGFloat(size))
        context.scaleBy(x: 1, y: -1)
        if mirrored {
            context.translateBy(x: CGFloat(size), y: 0)
            context.scaleBy(x: -1, y: 1)
        }
        context.concatenate(transform)
        context.translateBy(x: 0, y: CGFloat(image.height))
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))

        swapRedAndBlue(in: pixelBuffer)
        return pixelBuffer
    }

    /// AdaFace se entrenó con los canales en orden BGR y el modelo convertido
    /// no los intercambia.
    private func swapRedAndBlue(in buffer: CVPixelBuffer) {
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        var image = vImage_Buffer(
            data: base,
            height: vImagePixelCount(CVPixelBufferGetHeight(buffer)),
            width: vImagePixelCount(CVPixelBufferGetWidth(buffer)),
            rowBytes: CVPixelBufferGetBytesPerRow(buffer)
        )
        let map: [UInt8] = [2, 1, 0, 3]
        vImagePermuteChannels_ARGB8888(&image, &image, map, vImage_Flags(kvImageNoFlags))
    }

    private static func normalized(_ values: [Float]) -> [Float] {
        let norm = sqrt(vDSP.sumOfSquares(values))
        return norm > 0 ? vDSP.divide(values, norm) : values
    }

    private func loadCGImage(from url: URL) -> CGImage? {
        guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Self.maxPixelSize
        ]

        return CGImageSourceCreateThumbnailAtIndex(imageSource, 0, options as CFDictionary)
    }
}

enum VisionError: Error {
    case invalidImage
    case processingFailed
    case faceEmbeddingModelMissing
    case pixelBufferCreationFailed
}
