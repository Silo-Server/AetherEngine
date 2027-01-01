#if !targetEnvironment(simulator)
import CoreML
import CoreVideo
import Foundation
import Metal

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

    // Operate in source coordinates, before the neural network can turn a tiny compression
    // change into a different line. Keep previous pixels on the GPU, never a decoder buffer.
    final class InputFilter: @unchecked Sendable {
        struct Sample {
            let index: Int64, generation: UInt64, seconds: Double, interval: Double
        }
        private struct Signal: Equatable {
            let color: UpscaleColorParams
            let transfer, primaries: String?

            init(_ input: CVPixelBuffer, _ color: UpscaleColorParams) {
                self.color = color
                transfer = CVBufferCopyAttachment(input, kCVImageBufferTransferFunctionKey, nil) as? String
                primaries = CVBufferCopyAttachment(input, kCVImageBufferColorPrimariesKey, nil) as? String
            }
        }
        private static let cache = MetalPipelineCache<MTLComputePipelineState>()
        private let queue = DispatchQueue(label: "AetherEngine.Gen45Balanced.input", qos: .userInitiated)
        private let pipeline: MTLComputePipelineState
        private var history: MTLTexture, next: MTLTexture
        private var previous: (sample: Sample, signal: Signal)?

        init(device: MTLDevice) throws {
            pipeline = try Self.cache.resolve(device: device) {
                let library = try device.makeLibrary(source: UpscaleShaderSource.source + Self.shader, options: nil)
                guard let fn = library.makeFunction(name: "balancedInput") else { throw MetalStageError("no Balanced input kernel") }
                return try device.makeComputePipelineState(function: fn)
            }
            history = try MetalFrameIO.privateTexture(device, width: width, height: height)
            next = try MetalFrameIO.privateTexture(device, width: width, height: height)
        }

        // Only input conversion is serial. A rejected GPU write must never become history
        // for an already waiting frame. Both Core ML predictions may still be in flight.
        func submit(_ prepare: @escaping @Sendable (InputFilter) throws -> (Pixel, EncodedGPUWork),
                    done: @escaping @Sendable (Result<Pixel, Error>) -> Void) {
            queue.async { [self] in
                do {
                    let (pixel, work) = try prepare(self)
                    _ = try work.commitAndWait()
                    swap(&history, &next)
                    done(.success(pixel))
                } catch {
                    previous = nil
                    done(.failure(error))
                }
            }
        }

        func encode(_ sample: Sample, input: CVPixelBuffer, color: UpscaleColorParams, io: MetalFrameIO, command: MTLCommandBuffer,
                    luma: MTLTexture, chroma: MTLTexture, output: MTLTexture) throws {
            dispatchPrecondition(condition: .onQueue(queue))
            guard let enc = command.makeComputeCommandEncoder() else { throw MetalStageError("no encoder") }
            let signal = Signal(input, color)
            var params = color, useHistory: UInt32 = 0
            if let previous, previous.signal == signal, previous.sample.generation == sample.generation,
               previous.sample.index + 1 == sample.index,
               abs(sample.seconds - previous.sample.seconds - sample.interval) < sample.interval * 0.5 {
                useHistory = 1
            }
            enc.setBytes(&params, length: MemoryLayout<UpscaleColorParams>.size, index: 0)
            enc.setBytes(&useHistory, length: MemoryLayout<UInt32>.size, index: 1)
            io.dispatch(enc, pipeline, textures: [luma, chroma, output, history, next], grid: (width, height))
            enc.endEncoding()
            previous = (sample, signal)
        }

        private static let shader = """
        kernel void balancedInput(constant UpscaleColorParams &p [[buffer(0)]], constant uint &reuse [[buffer(1)]],
                texture2d<float, access::read> y [[texture(0)]], texture2d<float, access::sample> uv [[texture(1)]],
                texture2d<float, access::write> rgb [[texture(2)]], texture2d<float, access::read> history [[texture(3)]],
                texture2d<float, access::write> next [[texture(4)]], uint2 pos [[thread_position_in_grid]]) {
            if (pos.x >= y.get_width() || pos.y >= y.get_height()) return;
            constexpr sampler linear(coord::pixel, address::clamp_to_edge, filter::linear);
            float2 c = uv.sample(linear, chromaSitingSamplePos(float2(pos), float2(p.sitingX, p.sitingY))).rg;
            float raw = y.read(pos).r;
            float3 value = float3(raw, c);
            // The fourth half-float stores the exact 8-bit code and the direction
            // of its last step. Quarter levels are exact over the whole 0...255 range.
            float code = round(raw * 255.0f), direction = 0.0f;
            if (reuse != 0) {
                float4 center = history.read(pos);
                float3 old = center.rgb;
                float step = code - round(center.a);
                direction = sign(step);
                float change = 0.0f;
                bool reversing = false;
                uint matching = 0;
                for (int j = -1; j <= 1; ++j) {
                    for (int i = -1; i <= 1; ++i) {
                        uint2 q = uint2(clamp(int2(pos) + int2(i, j), int2(0), int2(y.get_width(), y.get_height()) - 1));
                        float now = y.read(q).r * 255.0f;
                        float4 prior = history.read(q);
                        change += abs(now - prior.r);
                        float d = round(now) - round(prior.a);
                        float previousDirection = prior.a - round(prior.a);
                        reversing = reversing || d * step < 0.0f || d * previousDirection < 0.0f;
                        matching += uint(d * step > 0.0f);
                    }
                }
                // Neighbours can fade at different rates. Follow a coherent change
                // supported by two neighbours unless a changing pixel just reversed.
                bool fading = !reversing && matching >= 3;
                float3 delta = abs(value * 255.0f - old);
                float stable = 1.0f - smoothstep(6.0f, 15.0f, change / 9.0f);
                stable *= 1.0f - smoothstep(12.0f, 28.0f, delta.x);
                stable *= 1.0f - smoothstep(5.0f, 15.0f, max(delta.y, delta.z));
                // Use chroma as a motion cue, but keep the current colour through hue changes.
                if (!fading && delta.x > 0.01f) value.x = mix(value.x, old.x / 255.0f, 0.8f * stable);
            }
            next.write(float4(value * 255.0f, code + direction * 0.25f), pos);
            rgb.write(float4(decodeNV12(value.x, value.yz, p), 1.0f), pos);
        }
        """
    }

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
