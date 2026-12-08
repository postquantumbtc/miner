import AppKit
import SwiftUI

private let walletURL = URL(string: "https://wallet.postquantumbtc.org/")!
private let wordmark = Bundle.main.url(forResource: "qbit-logo", withExtension: "svg").flatMap(NSImage.init(contentsOf:))
private let menuSymbol: NSImage? = {
    guard let url = Bundle.main.url(forResource: "qbit-symbol", withExtension: "svg"),
          let artwork = NSImage(contentsOf: url) else { return nil }
    // The status item reads the NSImage's intrinsic size, including on Retina displays.
    let icon = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { bounds in
        artwork.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1)
        return true
    }
    icon.isTemplate = true
    return icon
}()

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main
struct MinerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var miner = MinerModel()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("Qbitcoin Miner", id: "miner") { MinerView(miner: miner) }
            .windowResizability(.contentSize)
            .defaultPosition(.center)
        MenuBarExtra {
            Text(miner.status)
            if miner.running { Text("\(miner.rate.formatted(.number.precision(.fractionLength(1)))) attempts/s") }
            Button("Open Miner") { openWindow(id: "miner"); NSApp.activate(ignoringOtherApps: true) }
            if miner.running { Button("Stop Mining") { miner.stop() } }
            Divider()
            Button("Quit Qbitcoin Miner") { miner.stop(); NSApp.terminate(nil) }
        } label: {
            HStack(spacing: 4) {
                if let menuSymbol {
                    Image(nsImage: menuSymbol)
                } else { Text("QBIT") }
                if miner.running { Text("\(miner.rate.formatted(.number.precision(.fractionLength(1))))/s").monospacedDigit() }
            }
            .accessibilityLabel("Qbitcoin Miner, \(miner.status), \(miner.rate.formatted()) attempts per second")
        }
    }
}

struct MinerView: View {
    @ObservedObject var miner: MinerModel
    @Environment(\.colorScheme) private var scheme
    private var accent: Color { scheme == .dark ? Color(red: 0.68, green: 0.88, blue: 0.55) : Color(red: 0.15, green: 0.38, blue: 0.26) }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                HStack(spacing: 8) {
                    if let wordmark {
                        Image(nsImage: wordmark).renderingMode(scheme == .dark ? .template : .original)
                            .resizable().scaledToFit().frame(width: 100, height: 37).foregroundStyle(.primary)
                    } else { Text("Qbitcoin").font(.title.weight(.semibold)) }
                    Text("Miner").font(.title.weight(.semibold))
                }
                .accessibilityElement(children: .ignore).accessibilityLabel("Qbitcoin Miner")
                Spacer()
                VStack(alignment: .leading, spacing: 3) {
                    Text("Network").font(.caption).foregroundStyle(.secondary)
                    Picker("Mining network", selection: $miner.chain) {
                        Text(Chain.aden.name).tag(Chain.aden)
                        Text(Chain.main.name).tag(Chain.main)
                    }
                    .pickerStyle(.segmented).labelsHidden()
                    .accessibilityHint("Changing the network stops the current mining session.")
                }.fixedSize()
            }
            VStack(alignment: .leading, spacing: 7) {
                Text("Wallet address").font(.headline)
                TextField("Enter your receiving address", text: $miner.address)
                    .textFieldStyle(.roundedBorder).controlSize(.large)
                    .accessibilityLabel("Wallet address").disabled(miner.running)
                    .onSubmit { miner.start() }
                Link("Create a wallet", destination: walletURL)
                    .accessibilityHint("Opens Qbitcoin Wallet in your browser")
                if let converted = miner.convertedAddress {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(miner.chain.name) payout address").font(.caption.weight(.medium))
                        Text(converted).font(.caption.monospaced()).textSelection(.enabled)
                    }.foregroundStyle(.secondary)
                }
            }
            HStack {
                Button(miner.running ? "Stop Mining" : "Start Mining") {
                    if miner.running { miner.stop() } else { miner.start() }
                }
                .buttonStyle(.borderedProminent).controlSize(.large).tint(accent)
                .disabled(!miner.running && miner.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Spacer()
                Text(miner.status).foregroundStyle(.secondary)
            }
            if let error = miner.error {
                Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack(alignment: .top, spacing: 24) {
                metric("Mining speed", miner.rate.formatted(.number.precision(.fractionLength(1))) + " attempts/s")
                metric("Total mined on this Mac", amount(miner.totals.earned))
            }
            if miner.totals.maturing > 0 {
                Text("Maturing: \(amount(miner.totals.maturing))").foregroundStyle(.secondary)
            }
            GroupBox {
                VStack(alignment: .leading, spacing: 9) {
                    if let block = miner.totals.last {
                        let base = miner.chain == .aden ? "https://explorer.postquantumbtc.org/aden" : "https://explorer.postquantumbtc.org"
                        Link("Block #\(String(block.height)) ↗", destination: URL(string: "\(base)/block/\(block.hash)")!)
                            .accessibilityLabel("Open block \(block.height) in Explorer")
                        Text("\(block.attempts.formatted()) attempts  ·  \(searchTime(block.seconds))  ·  \(amount(block.reward))")
                            .monospacedDigit()
                    } else {
                        Text("No blocks found on this Mac yet.").foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(6)
            } label: { Text("Last block found").font(.headline) }
            Toggle("Only mine on power adapter", isOn: $miner.onlyOnAC).toggleStyle(.checkbox)
        }
        .padding(26).frame(width: 534).tint(accent)
    }

    private func metric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.callout).foregroundStyle(.secondary)
            Text(value).font(.title2.weight(.medium)).monospacedDigit()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func searchTime(_ seconds: Double) -> String {
        if seconds < 1 { return (seconds * 1000).formatted(.number.precision(.fractionLength(1))) + " ms" }
        return seconds.formatted(.number.precision(.fractionLength(2))) + " s"
    }
}
