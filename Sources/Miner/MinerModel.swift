import AppKit
import Combine
import Foundation
import IOKit.ps

@MainActor
final class MinerModel: ObservableObject {
    @Published var address: String {
        didSet {
            guard oldValue != address else { return }
            if !running { error = nil }
            do { try history?.saveAddress(address) } catch { self.error = error.localizedDescription }
        }
    }
    @Published var chain: Chain {
        didSet {
            guard oldValue != chain else { return }
            if running { stop() }
            error = nil
            do { try history?.saveNetwork(chain) } catch { self.error = error.localizedDescription }
            displayTotals()
        }
    }
    @Published var onlyOnAC: Bool {
        didSet {
            guard oldValue != onlyOnAC else { return }
            do { try history?.savePowerPreference(onlyOnAC) } catch { self.error = error.localizedDescription }
            evaluatePower()
        }
    }
    @Published private(set) var running = false
    @Published private(set) var status = "Ready"
    @Published private(set) var rate: Double = 0
    @Published private(set) var totals = Totals()
    @Published private(set) var error: String?

    var convertedAddress: String? {
        guard let payout = try? Payout(address, on: chain),
              payout.address != address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return nil }
        return payout.address
    }
    private let service = Service()
    private var history: History?
    private var worker: Task<Void, Never>?
    private var review: Task<Void, Never>?
    private var generation = 0
    private var sleeping = false
    private var submittingHash: String?
    private var activePayout: Payout?
    private var observations: [NSObjectProtocol] = []
    private var timer: Timer?
    private var lastReview = Date.distantPast
    private var samples: [(end: Double, count: Int, elapsed: Double)] = []

    init() {
        // Version 1.0.0 kept the payout and power preference in UserDefaults.
        let defaults = UserDefaults.standard
        var settings = MinerSettings(address: defaults.string(forKey: "payoutAddress") ?? "", network: .aden,
                                     onlyOnAC: defaults.bool(forKey: "onlyOnAC"))
        var store: History?
        var startupError: String?
        do {
            let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                       appropriateFor: nil, create: true)
            let local = try History(directory: support.appendingPathComponent("Qbitcoin Miner", isDirectory: true))
            settings = try local.restoreSettings(migrating: settings)
            store = local
        } catch { startupError = error.localizedDescription }
        history = store
        address = settings.address
        chain = settings.network
        onlyOnAC = settings.onlyOnAC
        error = startupError
        displayTotals()
        let center = NSWorkspace.shared.notificationCenter
        observations.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sleeping = true; self?.evaluatePower() }
        })
        observations.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sleeping = false; self?.evaluatePower(); self?.reviewHistory() }
        })
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.evaluatePower()
                if !self.sleeping && Date().timeIntervalSince(self.lastReview) >= 30 { self.reviewHistory() }
            }
        }
        reviewHistory()
    }

    func start() {
        guard !running else { return }
        do {
            guard history != nil else { throw MinerError("Mining history is unavailable. Check free disk space and reopen the app.") }
            let payout = try Payout(address, on: chain)
            address = address.trimmingCharacters(in: .whitespacesAndNewlines)
            activePayout = payout
            running = true
            error = nil
            evaluatePower()
        } catch { self.error = error.localizedDescription }
    }

    func stop() {
        running = false
        activePayout = nil
        cancelWorker()
        status = "Stopped"
    }

    private func cancelWorker() {
        generation += 1
        worker?.cancel()
        worker = nil
        rate = 0
        samples.removeAll()
    }

    private func evaluatePower() {
        guard running, let payout = activePayout else { return }
        let power = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let onBattery = IOPSGetProvidingPowerSourceType(power).takeUnretainedValue() as String == kIOPSBatteryPowerValue
        if sleeping || (onlyOnAC && onBattery) {
            if worker != nil { cancelWorker() }
            status = sleeping ? "Sleeping" : "Paused on battery"
            return
        }
        guard worker == nil else { return }
        let id = generation
        worker = Task { [weak self] in await self?.mine(payout, generation: id) }
    }

    private func mine(_ payout: Payout, generation id: Int) async {
        do {
            status = "Preparing Neural Engine"
            guard let model = Bundle.main.url(forResource: "PoNW", withExtension: "mlmodelc"),
                  let executable = Bundle.main.executableURL else { throw MinerError("The mining app is incomplete.") }
            let engine = try await NeuralWork.load(from: model)
            let search = Search(engine: engine, utility: executable.deletingLastPathComponent().appendingPathComponent("qbit-util"))
            var tag: String?, nextCheck = 0.0, delay = 1
            while true {
                try Task.checkCancellation()
                if tag == nil || ProcessInfo.processInfo.systemUptime >= nextCheck {
                    do {
                        if let (data, newTag) = try await service.work(payout.chain, since: tag) {
                            try Task.checkCancellation()
                            try await search.prepare(data, payout: payout)
                            tag = newTag
                        }
                        try Task.checkCancellation()
                        status = "Mining"
                        delay = 1
                        nextCheck = ProcessInfo.processInfo.systemUptime + 2
                    } catch is URLError {
                        try Task.checkCancellation()
                        status = "Reconnecting"
                        rate = 0
                        samples.removeAll()
                        tag = nil
                        try await Task.sleep(for: .seconds(delay))
                        delay = min(delay * 2, 30)
                        continue
                    }
                }
                let slice = try await search.advance()
                try Task.checkCancellation()
                let now = ProcessInfo.processInfo.systemUptime
                samples.append((now, slice.completed, slice.seconds))
                samples.removeAll { $0.end <= now - 10 }
                let span = max(0.001, now - (samples[0].end - samples[0].elapsed))
                rate = Double(samples.reduce(0) { $0 + $1.count }) / span
                if let solution = slice.solution {
                    guard let history else { throw MinerError("Mining history is unavailable.") }
                    try history.record(solution, payout: payout)
                    status = "Submitting block"
                    submittingHash = solution.hash
                    do {
                        let result = try await service.status(payout.chain, hash: solution.hash, submit: solution.wire)
                        try history.update(result, chain: payout.chain)
                        displayTotals()
                    } catch is URLError {
                        // The solution is already durable. A later review checks its hash before retrying.
                    }
                    if submittingHash == solution.hash { submittingHash = nil }
                    tag = nil
                } else if slice.exhausted { tag = nil }
            }
        } catch {
            guard id == generation, !Task.isCancelled else { return }
            stop()
            self.error = error.localizedDescription
        }
    }

    private func displayTotals() {
        do { totals = try history?.totals(chain) ?? Totals() }
        catch { self.error = error.localizedDescription }
    }

    private func reviewHistory() {
        guard let history else { return }
        lastReview = Date()
        if review != nil { return }
        review = Task { [weak self] in
            guard let self else { return }
            defer { review = nil }
            do {
                for block in try history.records() where block.hash != submittingHash {
                    do {
                        var state = try await service.status(block.chain, hash: block.hash)
                        if state.state == .unknown, let wire = block.pendingWire {
                            state = try await service.status(block.chain, hash: block.hash, submit: wire)
                        }
                        try history.update(state, chain: block.chain)
                    } catch is URLError { continue }
                }
                displayTotals()
            } catch { self.error = error.localizedDescription }
        }
    }
}

func amount(_ sat: Int64) -> String {
    let value = Decimal(sat) / 100_000_000
    return value.formatted(.number.precision(.fractionLength(0...8))) + " QBIT"
}
