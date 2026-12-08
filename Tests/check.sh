#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build
xcrun swiftc -swift-version 5 -target arm64-apple-macos15.0 -parse-as-library -typecheck Sources/Miner/*.swift
xcrun swiftc -swift-version 5 -target arm64-apple-macos15.0 -parse-as-library \
    Sources/Miner/Work.swift Sources/Miner/Service.swift Sources/Miner/History.swift Tests/HistoryProbe.swift -o .build/history-probe
.build/history-probe
if [ "$#" -gt 0 ]; then
    test "$1" = "--hardware"
    : "${QBIT_CORE_SOURCE:?Set QBIT_CORE_SOURCE}" "${QBIT_TEST_BIN:?Set QBIT_TEST_BIN}" "${QBIT_UTIL:?Set QBIT_UTIL}"
    xcrun coremlcompiler compile Packaging/PoNW.mlpackage .build
    xcrun swiftc -O -swift-version 5 -D MINER_TESTING -target arm64-apple-macos15.0 -parse-as-library \
        Sources/Miner/Work.swift Sources/Miner/Service.swift Sources/Miner/NeuralWork.swift Tests/WorkerProbe.swift -o .build/worker-probe
    python3 Tests/regtest.py --core "$QBIT_CORE_SOURCE" --bins "$QBIT_TEST_BIN" --utility "$QBIT_UTIL" \
        --model .build/PoNW.mlmodelc --probe .build/worker-probe
fi
