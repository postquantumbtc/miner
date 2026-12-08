"""Check the shipped Swift solver, HTTP gateway and two independent PoNW nodes."""
import argparse
import asyncio
import json
import runpy
import sys
import tempfile
from pathlib import Path

from aiohttp import ClientSession, encode_basic_auth, web

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "Gateway"))
from server import Backend, Gateway


async def exercise(args, folder):
    harness = runpy.run_path(str(args.core / "contrib/ponw/test_regtest.py"))
    node = harness["Node"](args.bins, folder / "miner")
    peer = harness["Node"](args.bins, folder / "verifier")
    runner = None
    try:
        node.start()
        peer.start()
        node.rpc("addnode", f"127.0.0.1:{peer.port}", "onetry")
        genesis = node.rpc("getblockhash", 0)
        user, password = next(node.path.rglob(".cookie")).read_text().strip().split(":", 1)
        backend = Backend(f"http://127.0.0.1:{node.rpcport}", encode_basic_auth(user, password), genesis)
        runner = web.AppRunner(Gateway({"regtest": backend}).application())
        await runner.setup()
        port = harness["freeport"]()
        await web.TCPSite(runner, "127.0.0.1", port).start()
        base = f"http://127.0.0.1:{port}/miner/v1"
        descriptor = json.loads(node.rpc("getdescriptorinfo", "mldsa87(" + "22" * 32 + ")"))["descriptor"]
        address, = json.loads(node.rpc("deriveaddresses", descriptor))
        # Paste the Mainnet spelling while explicitly mining on regtest and verify the actual coinbase below.
        encoders = runpy.run_path(str(args.core / "test/functional/test_framework/segwit_addr.py"))
        program = bytes.fromhex(json.loads(node.rpc("validateaddress", address))["witness_program"])
        pasted = encoders["encode_segwit_address"]("qbc", 2, program)
        process = await asyncio.create_subprocess_exec(args.probe, args.model, args.utility, base, pasted,
                                                      stdout=asyncio.subprocess.PIPE)
        output, _ = await asyncio.wait_for(process.communicate(), 90)
        assert process.returncode == 0
        rows = [line.split() for line in output.decode().splitlines()]
        assert len(rows) == 2
        async with ClientSession() as client:
            for height, (number, block_hash, attempts, seconds, reward) in enumerate(rows, 1):
                assert int(number) == height and int(attempts) > 0 and float(seconds) > 0
                for _ in range(100):
                    if int(peer.rpc("getblockcount")) >= height:
                        break
                    await asyncio.sleep(0.1)
                assert peer.rpc("getblockhash", height) == block_hash
                block = json.loads(peer.rpc("getblock", block_hash, 2))
                assert block["nonce"] + 1 == int(attempts)
                earned = sum(round(v["value"] * 100_000_000) for v in block["tx"][0]["vout"]
                             if v["scriptPubKey"].get("address") == address)
                assert int(reward) == earned == (0 if height == 1 else 5_000_000_000)
                data = bytes.fromhex(peer.rpc("getblock", block_hash, 0))
                async with client.post(base + "/regtest/blocks", data=data) as resp:
                    assert (await resp.json())["state"] == "active"
                print(f"Verified block {height}: {attempts} attempts, {seconds}s, {earned} payout units", flush=True)
            node.rpc("invalidateblock", rows[-1][1])
            async with client.get(base + "/regtest/blocks/" + rows[-1][1]) as resp:
                assert (await resp.json())["state"] == "orphaned"
    finally:
        if runner is not None:
            await runner.cleanup()
        node.stop()
        peer.stop()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("core", "bins", "probe", "model", "utility"):
        parser.add_argument("--" + key, type=Path, required=True)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        asyncio.run(exercise(args, Path(tmp)))
