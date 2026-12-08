import CryptoKit
import Foundation

struct MinerError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum Chain: String, CaseIterable {
    case main, aden
    #if MINER_TESTING
    case regtest
    #endif

    var name: String {
        switch self {
        case .main: return "Mainnet"
        case .aden: return "Aden Testnet"
        #if MINER_TESTING
        case .regtest: return "Regtest"
        #endif
        }
    }
    var addressPrefix: String {
        switch self {
        case .main: return "qbc"
        case .aden: return "aden"
        #if MINER_TESTING
        case .regtest: return "qbcrt"
        #endif
        }
    }
    var genesis: String {
        switch self {
        case .main: return "0000072e42966adef84443a521477bfa0113e1c6329d1248aef34836b37d7d10"
        case .aden: return "0001480589d1675d1b28aca2f2e5e624d2b322f1609b177476ae1fae0794c0d6"
        #if MINER_TESTING
        case .regtest: return "6c661bd1e2e326b7ccb37afc417f5c589aea4f3c6485da2f10876ad6d21c7f5c"
        #endif
        }
    }
    var reserve: String {
        switch self {
        case .main: return "52202d59339586cb4fb8b9dda08a6da66d718d0d8ca86a5f1708c9f0b37bba301bff"
        case .aden: return "52201f097b15d6af4a23284e60493ece10402d0c17b5dc14a2753b20994ba1bc26c2"
        #if MINER_TESTING
        case .regtest: return "5220" + String(repeating: "11", count: 32)
        #endif
        }
    }
}

extension Data {
    init?(hex: String) {
        let bytes = Array(hex.utf8)
        guard bytes.count.isMultiple(of: 2) else { return nil }
        func digit(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: return c - 48
            case 65...70: return c - 55
            case 97...102: return c - 87
            default: return nil
            }
        }
        self.init(capacity: bytes.count / 2)
        for i in stride(from: 0, to: bytes.count, by: 2) {
            guard let hi = digit(bytes[i]), let lo = digit(bytes[i + 1]) else { return nil }
            append(hi << 4 | lo)
        }
    }

    var hex: String {
        let alphabet = Array("0123456789abcdef".utf8)
        return String(decoding: flatMap { [alphabet[Int($0 >> 4)], alphabet[Int($0 & 15)]] }, as: UTF8.self)
    }
    var sha: Data { Data(SHA256.hash(data: self)) }
}

struct Payout {
    let chain: Chain
    let address: String
    let script: String

    private static let alphabet = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l".utf8)
    private static let bech32m: UInt32 = 0x2bc830a3

    private static func polymod(_ prefix: String, _ words: [UInt8]) -> UInt32 {
        let generators: [UInt32] = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3]
        var checksum: UInt32 = 1
        for word in prefix.utf8.map({ $0 >> 5 }) + [0] + prefix.utf8.map({ $0 & 31 }) + words {
            let top = checksum >> 25
            checksum = ((checksum & 0x1ffffff) << 5) ^ UInt32(word)
            for i in 0..<5 where (top >> i) & 1 != 0 { checksum ^= generators[i] }
        }
        return checksum
    }

    init(_ text: String, on chain: Chain) throws {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let error = MinerError("Enter a valid Mainnet (qbc1z…) or Aden Testnet (aden1z…) receiving address.")
        guard value.utf8.count <= 90, value == value.lowercased() || value == value.uppercased() else { throw error }
        let address = value.lowercased()
        guard let split = address.lastIndex(of: "1") else { throw error }
        let hrp = String(address[..<split])
        guard [Chain.main.addressPrefix, Chain.aden.addressPrefix, chain.addressPrefix].contains(hrp) else { throw error }
        let words = try address[address.index(after: split)...].utf8.map { char -> UInt8 in
            guard let index = Self.alphabet.firstIndex(of: char) else { throw error }
            return UInt8(index)
        }
        guard words.count == 59, words[0] == 2 else { throw error }
        guard Self.polymod(hrp, words) == Self.bech32m else { throw error }
        var program = Data(), accumulator = 0, bits = 0
        for word in words.dropFirst().dropLast(6) {
            accumulator = ((accumulator << 5) | Int(word)) & 0xfff
            bits += 5
            if bits >= 8 {
                bits -= 8
                program.append(UInt8(truncatingIfNeeded: accumulator >> bits))
            }
        }
        guard program.count == 32, bits == 4, accumulator & 15 == 0 else { throw error }
        // Both public networks pay the same witness program. Encode that program for the selected chain.
        let payload = Array(words.dropLast(6))
        let remainder = Self.polymod(chain.addressPrefix, payload + [0, 0, 0, 0, 0, 0]) ^ Self.bech32m
        let check = (0..<6).map { UInt8((remainder >> (5 * (5 - $0))) & 31) }
        self.chain = chain
        self.address = chain.addressPrefix + "1" + String(decoding: (payload + check).map { Self.alphabet[Int($0)] }, as: UTF8.self)
        script = "5220" + program.hex
    }
}

struct Work: Decodable {
    let height: Int
    let previousblockhash: String
    let ponw_genesis: String
    let target: String
    let coinbasevalue: Int64
    let rules: [String]
    let reserve_script: String?
}

struct Candidate {
    let block: Data
    let target: Data
    let genesis: Data
    let height: Int
    let reward: Int64

    init(json: Data, payout: Payout, utility: URL) throws {
        let work = try JSONDecoder().decode(Work.self, from: json)
        let reserve = work.height == 1
        guard work.height > 0, work.ponw_genesis == payout.chain.genesis,
              work.rules.contains("!ponw-v2"), work.coinbasevalue >= 0,
              work.reserve_script == (reserve ? payout.chain.reserve : nil),
              let target = Data(hex: work.target), target.count == 32,
              let genesis = Data(hex: work.ponw_genesis) else {
            throw MinerError("The mining service returned an incompatible block template.")
        }
        let script = reserve ? payout.chain.reserve : payout.script
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = utility
        process.arguments = ["prepareponwblock", script]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        try process.run()
        do {
            try input.fileHandleForWriting.write(contentsOf: json)
            try input.fileHandleForWriting.close()
        } catch {
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
            throw error
        }
        let prepared = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let block = Data(hex: String(decoding: prepared, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)),
              block.count > 80 else { throw MinerError("Core could not prepare the block with this payout script.") }
        // The pinned helper creates the first coinbase output with exactly
        // coinbasevalue and the supplied script. The canonical block ID commits to it.
        self.block = block
        self.target = target
        self.genesis = Data(genesis.reversed())
        self.height = work.height
        self.reward = reserve ? 0 : work.coinbasevalue
    }
}

struct Solution {
    let hash: String
    let wire: Data
    let attempts: Int64
    let seconds: Double
    let height: Int
    let reward: Int64
}
