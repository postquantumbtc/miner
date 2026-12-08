import Foundation
import SQLite3

@main struct HistoryProbe {
    static func main() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let mainText = "qbc1zj8wr38865q28pdlkdmhytf9wjqndz4yp0365ml3z9x9nlgjpllxsf76jqg"
        let adenText = "aden1zj8wr38865q28pdlkdmhytf9wjqndz4yp0365ml3z9x9nlgjpllxs30r2r9"
        let main = try Payout(" " + mainText.uppercased() + "\n")
        let aden = try Payout(adenText)
        guard main.address == mainText, aden.address == adenText, main.chain == .main, aden.chain == .aden,
              main.script == "522091dc389cfaa01470b7f66eee45a4ae9026d154817c754dfe22298b3fa241ffcd",
              aden.script == main.script else { throw MinerError("Address network or payout script mismatch") }
        for invalid in ["", "Q" + mainText.dropFirst(), mainText.dropLast() + "q", "qbc" + adenText.dropFirst(4),
                        "qbcrt1zj8wr38865q28pdlkdmhytf9wjqndz4yp0365ml3z9x9nlgjpllxst3ctm8",
                        "aden1pj8wr38865q28pdlkdmhytf9wjqndz4yp0365ml3z9x9nlgjpllxsej69dw",
                        "qbc1zj8wr38865q28pdlkdmhytf9wjqndz4yp0365ml3z9x9nlgjplu5r3yr9"] {
            guard (try? Payout(invalid)) == nil else { throw MinerError("Accepted an invalid payout address") }
        }
        let found = Solution(hash: String(repeating: "1", count: 64), wire: Data([0x01]), attempts: 123,
                             seconds: 0.5, height: 42, reward: 5_000_000_001)
        let history = try History(directory: folder)
        let previous = MinerSettings(address: mainText, onlyOnAC: false)
        guard try history.restoreSettings(migrating: previous) == previous else { throw MinerError("Upgrade failed") }
        try history.savePowerPreference(true)
        try history.saveAddress(adenText)
        try history.record(found, payout: main)
        try history.record(found, payout: main)
        try history.record(found, payout: aden)
        // Earlier releases could save a Mainnet selection alongside an Aden address.
        var legacy: OpaquePointer?
        defer { sqlite3_close(legacy) }
        guard sqlite3_open(folder.appendingPathComponent("history.sqlite3").path, &legacy) == SQLITE_OK,
              sqlite3_exec(legacy, "ALTER TABLE preferences ADD COLUMN network TEXT NOT NULL DEFAULT 'main'", nil, nil, nil) == SQLITE_OK
        else { throw MinerError("Could not seed legacy network preference") }
        let restored = try History(directory: folder)
        let settings = try restored.restoreSettings(migrating: previous)
        guard settings == MinerSettings(address: adenText, onlyOnAC: true), try Payout(settings.address).chain == .aden
        else { throw MinerError("Restored settings did not follow the saved address") }
        guard try restored.records().count == 2, try restored.totals(.main).earned == 0,
              try restored.records().allSatisfy({ $0.pendingWire == found.wire }) else { throw MinerError("Pending recovery failed") }
        for (state, depth, expected) in [(BlockState.active, 1, found.reward), (.active, 101, found.reward),
                                          (.orphaned, -1, 0), (.active, 1, found.reward)] {
            try restored.update(BlockStatus(hash: found.hash, state: state, confirmations: depth), chain: .main)
            let total = try restored.totals(.main)
            guard total.earned == expected, total.maturing == (depth == 1 ? expected : 0),
                  try restored.totals(.aden).earned == 0 else { throw MinerError("Reward reconciliation failed") }
        }
        print("Address network detection, settings migration, pending recovery, duplicate, maturity, reorganization and network totals passed.")
    }
}
