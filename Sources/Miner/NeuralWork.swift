import CoreML
import Foundation

/// Executes the two FP16 operations from Core's reference graph on the ANE.
final class NeuralWork {
    private let model: MLModel
    private let left: MLMultiArray
    private let right: MLMultiArray
    private let input: MLDictionaryFeatureProvider
    private let side = 64
    private static let seedTag = taggedPrefix("seed")
    private static let scoreTag = taggedPrefix("score")

    private static func taggedPrefix(_ name: String) -> Data {
        let tag = Data("Qbitcoin/PoNW/v2/\(name)".utf8).sha
        return tag + tag
    }

    static func load(from url: URL) async throws -> NeuralWork {
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndNeuralEngine
        let plan = try await MLComputePlan.load(contentsOf: url, configuration: config)
        guard case let .program(program) = plan.modelStructure, let block = program.functions["main"]?.block else {
            throw MinerError("The bundled mining model is invalid.")
        }
        let operators = block.operations.compactMap { operation -> String? in
            guard case .neuralEngine = plan.deviceUsage(for: operation)?.preferred else { return nil }
            return operation.operatorName.components(separatedBy: ".").last
        }
        guard Set(operators).isSuperset(of: ["mul", "conv"]) else {
            throw MinerError("Core ML could not run the mining model on this Mac’s Neural Engine.")
        }
        return try NeuralWork(model: MLModel(contentsOf: url, configuration: config))
    }

    private init(model: MLModel) throws {
        self.model = model
        let shape: [NSNumber] = [1, 64, 192, 192]
        left = try MLMultiArray(shape: shape, dataType: .float16)
        right = try MLMultiArray(shape: shape, dataType: .float16)
        guard [left, right].allSatisfy({ $0.strides.map(\.intValue).suffix(3) == [36864, 192, 1] }) else {
            throw MinerError("Core ML returned an unsupported input layout.")
        }
        input = try MLDictionaryFeatureProvider(dictionary: ["left": left, "right": right])
    }

    private func operand(_ seed: Data, _ sideIndex: UInt8) -> [UInt8] {
        var input = seed + [sideIndex, 0, 0, 0, 0]
        var result = [UInt8]()
        result.reserveCapacity(4096)
        for counter in 0..<128 {
            input[33] = UInt8(counter)
            result.append(contentsOf: input.sha)
        }
        return result
    }

    private func digits(_ byte: UInt8) -> (Float16, Float16, Float16) {
        let value = Int(Int8(bitPattern: byte))
        let low = ((value + 4) & 7) - 4
        let quotient = (value - low) / 8
        let mid = ((quotient + 4) & 7) - 4
        return (Float16(low), Float16(mid), Float16((quotient - mid) / 8))
    }

    func commitment(seed: Data) throws -> Data {
        let a = operand(seed, 0), b = operand(seed, 1)
        let width = side * 3
        let lp = left.dataPointer.assumingMemoryBound(to: Float16.self)
        let rp = right.dataPointer.assumingMemoryBound(to: Float16.self)
        for k in 0..<side {
            let leftPlane = lp + k * width * width, rightPlane = rp + k * width * width
            for i in 0..<side {
                let (l0, l1, l2) = digits(a[i * side + k])
                (leftPlane + i * width).update(repeating: l0, count: width)
                (leftPlane + (side + i) * width).update(repeating: l1, count: width)
                (leftPlane + (2 * side + i) * width).update(repeating: l2, count: width)
                let (r0, r1, r2) = digits(b[k * side + i])
                rightPlane[i] = r0
                rightPlane[side + i] = r1
                rightPlane[2 * side + i] = r2
            }
            for row in 1..<width { (rightPlane + row * width).update(from: rightPlane, count: width) }
        }
        guard let output = try model.prediction(from: input).featureValue(for: "dot_products")?.multiArrayValue,
              output.dataType == .float16, output.shape.suffix(2).map(\.intValue) == [width, width] else {
            throw MinerError("Core ML returned an unexpected matrix result.")
        }
        let strides = output.strides.suffix(2).map(\.intValue)
        let values = output.dataPointer.assumingMemoryBound(to: Float16.self)
        var product = [Int32](repeating: 0, count: side * side)
        for aDigit in 0..<3 {
            for bDigit in 0..<3 {
                let weight = Int32(1 << (3 * (aDigit + bDigit)))
                for row in 0..<side {
                    let offset = (aDigit * side + row) * strides[0] + bDigit * side * strides[1]
                    for col in 0..<side {
                        product[row * side + col] += Int32(values[offset + col * strides[1]]) * weight
                    }
                }
            }
        }
        // Supported arm64 Macs store the required signed int32 values little-endian.
        return product.withUnsafeBytes { Data($0).sha }
    }

    func attempt(_ candidate: Candidate, nonce: UInt32) throws -> (String, Data)? {
        var nonceLE = nonce.littleEndian
        let header = candidate.block.prefix(76) + withUnsafeBytes(of: &nonceLE) { Data($0) }
        let id = header.sha.sha
        let seed = (Self.seedTag + candidate.genesis + id).sha
        let digest = try commitment(seed: seed)
        let score = (Self.scoreTag + seed + digest).sha
        guard !candidate.target.lexicographicallyPrecedes(score.reversed()) else { return nil }
        let wire = header.prefix(72) + [0x50, 0x4e, 0x32, 0xff] + header.suffix(8) + digest + candidate.block.dropFirst(80)
        return (Data(id.reversed()).hex, wire)
    }
}

struct Slice {
    let completed: Int
    let seconds: Double
    let solution: Solution?
    let exhausted: Bool
}

/// The actor owns all mutable ML buffers; UI updates never run predictions.
actor Search {
    private let engine: NeuralWork
    private let utility: URL
    private var candidate: Candidate?
    private var attempts: Int64 = 0
    private var activeSeconds = 0.0

    init(engine: NeuralWork, utility: URL) {
        self.engine = engine
        self.utility = utility
    }

    func prepare(_ json: Data, payout: Payout) throws {
        candidate = try Candidate(json: json, payout: payout, utility: utility)
        attempts = 0
        activeSeconds = 0
    }

    func advance() throws -> Slice {
        guard let candidate else { throw MinerError("Waiting for a block template.") }
        let start = ProcessInfo.processInfo.systemUptime
        var count = 0
        var match: (String, Data)?
        repeat {
            try Task.checkCancellation()
            match = try autoreleasepool { try engine.attempt(candidate, nonce: UInt32(attempts)) }
            attempts += 1
            count += 1
        } while match == nil && attempts <= Int64(UInt32.max) && ProcessInfo.processInfo.systemUptime - start < 0.2
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        activeSeconds += elapsed
        let solution = match.map { Solution(hash: $0.0, wire: $0.1, attempts: attempts, seconds: activeSeconds,
                                            height: candidate.height, reward: candidate.reward) }
        return Slice(completed: count, seconds: elapsed, solution: solution, exhausted: attempts > Int64(UInt32.max))
    }
}
