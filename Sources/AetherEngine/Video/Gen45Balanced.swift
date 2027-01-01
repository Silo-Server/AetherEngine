#if !targetEnvironment(simulator)
import CoreML
import CoreVideo
import Foundation

/// One model per upscaler. Core ML's async prediction API can overlap the two pipeline slots.
/// Each slot owns both image buffers until its prediction returns, even after a timeout.
@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
final class Gen45Balanced: @unchecked Sendable {
    typealias Pixel = UncheckedSendable<CVPixelBuffer>
    typealias Prediction = @Sendable (CVPixelBuffer, CVPixelBuffer) async throws -> CVPixelBuffer
    typealias Completion = @Sendable (Result<Pixel, Error>, FrameUpscaler.StageTimes) -> Void
    static let preparationQueue = DispatchQueue(label: "AetherEngine.Gen45Balanced.prepare", qos: .userInitiated)
    private static let width = UpscaleRouteDecision.balancedWidth, height = UpscaleRouteDecision.balancedHeight
    private let inputs: CVPixelBufferPool, outputs: CVPixelBufferPool, predict: Prediction

    init(predict: @escaping Prediction) throws {
        inputs = try makePool(width: Self.width, height: Self.height, format: kCVPixelFormatType_32BGRA)
        outputs = try makePool(width: 2 * Self.width, height: 2 * Self.height, format: kCVPixelFormatType_32BGRA)
        self.predict = predict
    }

    static func load() throws -> Gen45Balanced {
        guard let url = Bundle.main.url(forResource: "gen45_balanced", withExtension: "mlmodelc") else {
            throw MetalStageError("gen45_balanced.mlmodelc missing from app bundle")
        }
        guard MLModel.availableComputeDevices.contains(where: { if case .neuralEngine = $0 { true } else { false } }) else {
            throw MetalStageError("Neural Engine unavailable")
        }
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndNeuralEngine
        config.optimizationHints.specializationStrategy = .fastPrediction
        let model: MLModel
        do { model = try MLModel(contentsOf: url, configuration: config) }
        catch { throw MetalStageError("Core ML could not load the model") }
        let d = model.modelDescription
        guard d.inputDescriptionsByName.count == 1, d.outputDescriptionsByName.count == 1,
              let x = d.inputDescriptionsByName["x"]?.imageConstraint, let y = d.outputDescriptionsByName["y"]?.imageConstraint,
              x.pixelsWide == width, x.pixelsHigh == height, y.pixelsWide == 2 * width, y.pixelsHigh == 2 * height,
              x.pixelFormatType == kCVPixelFormatType_32BGRA, y.pixelFormatType == kCVPixelFormatType_32BGRA else {
            throw MetalStageError("incompatible image features")
        }
        let shared = UncheckedSendable(model)
        return try Gen45Balanced { input, backing in
            let features = try MLDictionaryFeatureProvider(dictionary: ["x": MLFeatureValue(pixelBuffer: input)])
            let options = MLPredictionOptions()
            options.outputBackings = ["y": backing]
            let result = try await shared.value.prediction(from: features, options: options)
            guard let image = result.featureValue(for: "y")?.imageBufferValue,
                  CVPixelBufferGetWidth(image) == 2 * width, CVPixelBufferGetHeight(image) == 2 * height,
                  CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA, CVPixelBufferGetIOSurface(image) != nil
            else { throw MetalStageError("incompatible prediction") }
            return image
        }
    }

    func inputBuffer() throws -> CVPixelBuffer { try pooledBuffer(inputs) }

    func start(_ rgb: CVPixelBuffer, timeout: Double, times: FrameUpscaler.StageTimes, done: @escaping Completion) {
        let request = Request(done), input = Pixel(rgb), start = DispatchTime.now().uptimeNanoseconds
        let timer = UncheckedSendable(DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated)))
        timer.value.schedule(deadline: .now() + timeout)
        let task = BlockingWork.detached(priority: .userInitiated) { [self] in
            defer { timer.value.cancel() }
            do {
                let image = try await predict(input.value, pooledBuffer(outputs))
                var measured = times
                measured.ml = MetalFrameIO.elapsedMs(since: start)
                request.finish(.success(Pixel(image)), measured)
            } catch { request.finish(.failure(MetalStageError("prediction failed")), times) }
        }
        timer.value.setEventHandler {
            task.cancel()
            request.finish(.failure(MetalStageError("prediction timed out")), times)
        }
        timer.value.resume()
    }

    // A late result must not release a pipeline slot twice or keep its decoder and renderer alive.
    private final class Request: @unchecked Sendable {
        private let lock = NSLock()
        private var done: Completion?
        init(_ done: @escaping Completion) { self.done = done }
        func finish(_ result: Result<Pixel, Error>, _ times: FrameUpscaler.StageTimes) {
            let callback = lock.withLock { defer { done = nil }; return done }
            callback?(result, times)
        }
    }
}
#endif
