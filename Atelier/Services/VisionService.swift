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

    func runFaceEmbedding(url: URL, bbox: (x: Double, y: Double, w: Double, h: Double)) async throws -> Data? {
        guard let image = loadCGImage(from: url) else { return nil }
        let pad = 0.25
        let cx = bbox.x + bbox.w / 2
        let cy = bbox.y + bbox.h / 2
        let side = max(bbox.w, bbox.h) * (1 + pad)
        let nx = max(0, cx - side / 2)
        let ny = max(0, cy - side / 2)
        let nw = min(side, 1 - nx)
        let nh = min(side, 1 - ny)

        let cropRect = CGRect(
            x: nx * Double(image.width),
            y: (1 - ny - nh) * Double(image.height),
            width: nw * Double(image.width),
            height: nh * Double(image.height)
        )
        guard let cropped = image.cropping(to: cropRect) else { return nil }

        let pixelBuffer = try makePixelBuffer(from: cropped, size: Self.faceEmbeddingInputSize)
        let model = try loadFaceEmbeddingModel()
        let input = try MLDictionaryFeatureProvider(dictionary: [
            "face_image": MLFeatureValue(pixelBuffer: pixelBuffer)
        ])
        let output = try await model.prediction(from: input)

        guard let embedding = output.featureValue(for: "embedding")?.multiArrayValue else {
            return nil
        }
        let floats = normalizedFloats(from: embedding)
        guard floats.count == Self.faceEmbeddingDimension else { return nil }
        return floats.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    nonisolated static func decodeFeaturePrint(_ data: Data) -> VNFeaturePrintObservation? {
        try? NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: data)
    }

    nonisolated static func distance(_ a: Data, _ b: Data) -> Float? {
        if let va = decodeFloatEmbedding(a), let vb = decodeFloatEmbedding(b), va.count == vb.count {
            return cosineDistance(va, vb)
        }

        guard let oa = decodeFeaturePrint(a), let ob = decodeFeaturePrint(b) else { return nil }
        var dist: Float = 0
        do {
            try oa.computeDistance(&dist, to: ob)
            return dist
        } catch {
            return nil
        }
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

    nonisolated private static func cosineDistance(_ a: [Float], _ b: [Float]) -> Float? {
        guard a.count == b.count, !a.isEmpty else { return nil }
        var dot: Float = 0
        var normA: Float = 0
        var normB: Float = 0
        for idx in a.indices {
            dot += a[idx] * b[idx]
            normA += a[idx] * a[idx]
            normB += b[idx] * b[idx]
        }
        guard normA > 0, normB > 0 else { return nil }
        return 1 - dot / (sqrt(normA) * sqrt(normB))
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

        guard let packageURL = Bundle.module.url(
            forResource: "AdaFace_IR18",
            withExtension: "mlpackage"
        ) else {
            throw VisionError.faceEmbeddingModelMissing
        }

        let temporaryCompiledURL = try MLModel.compileModel(at: packageURL)
        try fileManager.copyItem(at: temporaryCompiledURL, to: compiledURL)
        let model = try MLModel(contentsOf: compiledURL, configuration: configuration)
        faceEmbeddingModel = model
        return model
    }

    private func makePixelBuffer(from image: CGImage, size: Int) throws -> CVPixelBuffer {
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

        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        return pixelBuffer
    }

    private func normalizedFloats(from array: MLMultiArray) -> [Float] {
        var values = (0..<array.count).map { Float(truncating: array[$0]) }
        let norm = sqrt(values.reduce(Float(0)) { $0 + $1 * $1 })
        guard norm > 0 else { return values }
        for idx in values.indices {
            values[idx] /= norm
        }
        return values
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
