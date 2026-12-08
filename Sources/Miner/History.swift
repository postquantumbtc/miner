import Foundation
import SQLite3

struct MinedBlock {
    let hash: String
    let height: Int64
    let attempts: Int64
    let seconds: Double
    let reward: Int64
}
struct Totals {
    var earned: Int64 = 0
    var maturing: Int64 = 0
    var last: MinedBlock?
}
struct RecordedBlock {
    let chain: Chain
    let hash: String
    let pendingWire: Data?
}
struct MinerSettings: Equatable {
    var address: String
    var onlyOnAC: Bool
}

private enum SQLValue {
    case text(String), integer(Int64), real(Double), bytes(Data)
    func bind(to statement: OpaquePointer, at index: Int32) -> Int32 {
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        switch self {
        case .text(let text): return sqlite3_bind_text(statement, index, text, -1, copy)
        case .integer(let value): return sqlite3_bind_int64(statement, index, value)
        case .real(let value): return sqlite3_bind_double(statement, index, value)
        case .bytes(let data):
            return data.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), copy) }
        }
    }
}

/// All access belongs to the controller's main actor. Each state change is a single SQLite transaction.
final class History {
    private var db: OpaquePointer?
    init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard sqlite3_open(directory.appendingPathComponent("history.sqlite3").path, &db) == SQLITE_OK else {
            sqlite3_close(db)
            db = nil
            throw MinerError("Could not open the mining history on this Mac.")
        }
        sqlite3_busy_timeout(db, 3000)
        try query("""
            CREATE TABLE IF NOT EXISTS blocks (
                chain TEXT NOT NULL, hash TEXT NOT NULL, address TEXT NOT NULL, height INTEGER NOT NULL,
                attempts INTEGER NOT NULL, seconds REAL NOT NULL, reward INTEGER NOT NULL, found REAL NOT NULL,
                state TEXT NOT NULL DEFAULT 'unknown', confirmations INTEGER NOT NULL DEFAULT 0, wire BLOB,
                PRIMARY KEY(chain, hash))
            """)
        try query("""
            CREATE TABLE IF NOT EXISTS preferences (
                id INTEGER PRIMARY KEY CHECK(id=1), address TEXT NOT NULL, only_on_ac INTEGER NOT NULL)
            """)
        try query("BEGIN IMMEDIATE")
        do {
            var hasNetworkPreference = false
            try query("SELECT 1 FROM pragma_table_info('preferences') WHERE name='network'") { _ in hasNetworkPreference = true }
            if hasNetworkPreference { try query("ALTER TABLE preferences DROP COLUMN network") }
            try query("COMMIT")
        } catch {
            try? query("ROLLBACK")
            throw error
        }
    }
    deinit { sqlite3_close(db) }

    private func query(_ sql: String, _ args: [SQLValue] = [], row: (OpaquePointer) -> Void = { _ in }) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw MinerError("Could not read the local mining history.")
        }
        defer { sqlite3_finalize(statement) }
        for (i, argument) in args.enumerated() {
            guard argument.bind(to: statement, at: Int32(i + 1)) == SQLITE_OK else {
                throw MinerError("Could not record block data.")
            }
        }
        var rc = sqlite3_step(statement)
        while rc == SQLITE_ROW {
            row(statement)
            rc = sqlite3_step(statement)
        }
        guard rc == SQLITE_DONE else { throw MinerError("Could not update the local mining history.") }
    }

    func record(_ solution: Solution, payout: Payout) throws {
        try query("""
            INSERT INTO blocks(chain,hash,address,height,attempts,seconds,reward,found,wire)
            VALUES(?,?,?,?,?,?,?,?,?) ON CONFLICT(chain,hash) DO NOTHING
            """, [.text(payout.chain.rawValue), .text(solution.hash), .text(payout.address),
                  .integer(Int64(solution.height)), .integer(solution.attempts), .real(solution.seconds),
                  .integer(solution.reward), .real(Date().timeIntervalSince1970), .bytes(solution.wire)])
    }

    func restoreSettings(migrating previous: MinerSettings) throws -> MinerSettings {
        try query("INSERT OR IGNORE INTO preferences(id,address,only_on_ac) VALUES(1,?,?)",
                  [.text(previous.address), .integer(previous.onlyOnAC ? 1 : 0)])
        var result = previous
        try query("SELECT address,only_on_ac FROM preferences WHERE id=1") { s in
            result.address = String(cString: sqlite3_column_text(s, 0))
            result.onlyOnAC = sqlite3_column_int(s, 1) != 0
        }
        return result
    }

    func saveAddress(_ value: String) throws {
        try query("UPDATE preferences SET address=? WHERE id=1", [.text(value)])
    }
    func savePowerPreference(_ value: Bool) throws {
        try query("UPDATE preferences SET only_on_ac=? WHERE id=1", [.integer(value ? 1 : 0)])
    }

    func records() throws -> [RecordedBlock] {
        var records: [RecordedBlock] = []
        try query("SELECT chain,hash,wire FROM blocks WHERE state != 'rejected' ORDER BY wire IS NOT NULL DESC, found DESC") { s in
            guard let chain = Chain(rawValue: String(cString: sqlite3_column_text(s, 0))) else { return }
            let wire = sqlite3_column_blob(s, 2).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(s, 2))) }
            records.append(RecordedBlock(chain: chain, hash: String(cString: sqlite3_column_text(s, 1)), pendingWire: wire))
        }
        return records
    }

    func update(_ status: BlockStatus, chain: Chain) throws {
        try query("""
            UPDATE blocks SET state=?, confirmations=?, wire=CASE WHEN ?='unknown' THEN wire ELSE NULL END
            WHERE chain=? AND hash=?
            """, [.text(status.state.rawValue), .integer(Int64(status.confirmations)), .text(status.state.rawValue),
                  .text(chain.rawValue), .text(status.hash)])
    }

    func totals(_ chain: Chain) throws -> Totals {
        var result = Totals()
        try query("""
            SELECT SUM(reward),SUM(CASE WHEN confirmations<=100 THEN reward ELSE 0 END)
            FROM blocks WHERE state='active' AND chain=?
            """, [.text(chain.rawValue)]) { s in
            result.earned = sqlite3_column_int64(s, 0)
            result.maturing = sqlite3_column_int64(s, 1)
        }
        try query("""
            SELECT hash,height,attempts,seconds,reward FROM blocks WHERE state='active' AND chain=?
            ORDER BY found DESC LIMIT 1
            """, [.text(chain.rawValue)]) { s in
            result.last = MinedBlock(hash: String(cString: sqlite3_column_text(s, 0)), height: sqlite3_column_int64(s, 1),
                                     attempts: sqlite3_column_int64(s, 2), seconds: sqlite3_column_double(s, 3),
                                     reward: sqlite3_column_int64(s, 4))
        }
        return result
    }
}
