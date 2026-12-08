# Qbitcoin Miner for Mac

Mine QBIT on an Apple silicon Mac with macOS 15 or newer. The app runs the Qbitcoin PoNW v2 matrix search on your Neural Engine and sends each solved block to Qbitcoin Core. [Download Qbitcoin Miner](https://github.com/postquantumbtc/miner/releases/latest/download/Qbitcoin-Miner-macOS-arm64.dmg)

## Start mining

1. Open the disk image, drag **Qbitcoin Miner** into Applications, then open that copy. The DMG is unsigned and the app is distributed without Apple notarization. If macOS says it cannot verify the developer, go to **System Settings → Privacy & Security → Open Anyway** after your first attempt to open the app. [Apple's first-launch instructions](https://support.apple.com/en-us/102445)
2. Paste your Qbitcoin receiving address. Miner verifies it and shows **Mainnet** for a `qbc1z…` address or **Aden Testnet** for an `aden1z…` address. **Create a wallet** opens Qbitcoin Wallet. You can also open the wallet directly on either network. [Mainnet wallet](https://wallet.postquantumbtc.org/) · [Aden testnet wallet](https://wallet.postquantumbtc.org/?network=aden)
3. Select **Start Mining**. Closing the window keeps mining in the menu bar. Select **Stop Mining** to enter an address for the other network, or **Quit Qbitcoin Miner** to exit. To pause when unplugged, enable **Only mine on power adapter**.

Miner restores your receiving address, power preference and mined-block history when you reopen it. After an upgrade, the saved address determines the network for your next session. Previously mined blocks keep their original network. Press **Start Mining** to begin a new session.

**Mining speed** measures completed attempts over the last ten seconds. **Last block found** shows attempts and active search time for the winning candidate. **Total mined on this Mac** counts this installation's active-chain coinbase rewards including fees, separately for each network. Maturing rewards appear separately. Block one pays the project reserve. The local SQLite history survives restarts and reconciles confirmations and chain reorganizations with Core.

## Build

On an Apple silicon Mac with Xcode and Python 3.10 or later, run the following command from this repository.

~~~sh
python3 Tools/package.py --tag v1.0.3
~~~

The packager verifies the pinned SHA-256 of the Core v3.0.0 macOS archive, bundles its native `qbit-util` and compiles the included Core ML graph. It applies an ad hoc signature to the finished application bundle, mounts the unsigned DMG read-only, and verifies the bundle and nested code before writing the DMG and its SHA-256 manifest to `dist/`. An existing Core archive can be supplied with `--core-archive PATH`. Python, Xcode and a local node are build tools only.

The graph was exported from the Core v3.0.0 reference worker at commit `043bb2f97b7fd1d1b7f39f9cd1a67f0d7804eecc`. Run `Tools/export_model.py SOURCE/miner.py DESTINATION.mlpackage` with Core's documented mining dependencies on a compatible Mac to regenerate it. On startup the app checks that Core ML assigned both matrix operations to the Neural Engine. [Core PoNW specification](https://github.com/postquantumbtc/qbitcoin/blob/v3.0.0/doc/ponw.md)

## Verify a release

Run `Tests/check.sh` on macOS. To exercise the Neural Engine, set `QBIT_CORE_SOURCE` to a Core v3.0.0 source checkout, `QBIT_TEST_BIN` to a test-enabled build containing `qbitd` and `qbit-cli`, and `QBIT_UTIL` to the release's native helper. Install `Gateway/requirements.txt` into the test Python environment and run `Tests/check.sh --hardware`. This test mines two blocks against the HTTP service, checks payouts with an independent peer, resubmits a duplicate and invalidates a block to verify reorganization tracking.

Publish the DMG tested on hardware together with `dist/SHA256SUMS` on the matching GitHub release. Keep the filename `Qbitcoin-Miner-macOS-arm64.dmg` across stable releases so the website always downloads the current package.

## Mining service

The gateway serves `GET /miner/v1/{network}/work`, `POST /miner/v1/{network}/blocks` with a binary PoNW block, and `GET /miner/v1/{network}/blocks/{hash}`. Public networks are `main` and `aden`. Work supports conditional GET using the ETag. Block responses contain the canonical hash, state and confirmation count. The Mac builds the payout locally. The gateway caches work briefly and validates the target before sending a candidate to Core.

Run the service container privately behind the Qbitcoin website. Configure `QBIT_{MAIN,ADEN}_RPC_{HOST,PORT,USER,PASSWORD}` with a dedicated Core user allowed to call only `getblockhash,getblocktemplate,getblockheader,submitblock`. For the Qbitcoin CapRover deployment, build the image on the manager from a released source commit, label it with `org.opencontainers.image.revision` and tag it `qbit-miner:git-COMMIT`. Run `python3 Gateway/caprover.py --core-services PATH/TO/services.py --commit COMMIT` with the CapRover access JSON on standard input. The installer preserves the Core data volumes, installs the scoped RPC credentials, restarts each node in turn if needed and deploys the gateway on the private overlay.
