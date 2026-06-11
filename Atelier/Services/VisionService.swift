import Foundation
import Vision
import AppKit

actor VisionService {

    private static let maxPixelSize: CGFloat = 2048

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
        let pad = 0.15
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

        let request = VNGenerateImageFeaturePrintRequest()
        request.imageCropAndScaleOption = .centerCrop

        let handler = VNImageRequestHandler(cgImage: cropped, options: [:])
        try handler.perform([request])

        guard let obs = request.results?.first else { return nil }
        return try NSKeyedArchiver.archivedData(withRootObject: obs, requiringSecureCoding: true)
    }

    nonisolated static func decodeFeaturePrint(_ data: Data) -> VNFeaturePrintObservation? {
        try? NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: data)
    }

    nonisolated static func distance(_ a: Data, _ b: Data) -> Float? {
        guard let oa = decodeFeaturePrint(a), let ob = decodeFeaturePrint(b) else { return nil }
        var dist: Float = 0
        do {
            try oa.computeDistance(&dist, to: ob)
            return dist
        } catch {
            return nil
        }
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
}
