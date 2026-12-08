"""Public solo mining API backed by private, method-limited Qbitcoin Core RPC."""
import asyncio
import hashlib
import json
import os
import re
import time
from dataclasses import dataclass

from aiohttp import ClientError, ClientSession, ClientTimeout, encode_basic_auth, web

GENESIS = {
    "main": "0000072e42966adef84443a521477bfa0113e1c6329d1248aef34836b37d7d10",
    "aden": "0001480589d1675d1b28aca2f2e5e624d2b322f1609b177476ae1fae0794c0d6",
}
HASH = re.compile(r"[a-f0-9]{64}")
MAX_BLOCK = 4_000_000
MARKER = bytes.fromhex("504e32ff")
RULES = {"rules": ["segwit", "ponw-v2"]}


class RPCError(Exception):
    def __init__(self, code):
        self.code = code


@dataclass(frozen=True)
class Backend:
    url: str
    authorization: str
    genesis: str


def tagged(name, data):
    prefix = hashlib.sha256(("Qbitcoin/PoNW/v2/" + name).encode("ascii")).digest()
    return hashlib.sha256(prefix + prefix + data).digest()


def reply(state, block_hash, confirmations=0):
    return web.json_response({"state": state, "hash": block_hash, "confirmations": confirmations},
                             headers={"Cache-Control": "no-store"})


class Gateway:
    def __init__(self, backends):
        self.backends = backends
        self.locks = {net: asyncio.Lock() for net in backends}
        self.templates = {}
        self.submissions = asyncio.Semaphore(4)
        self.session = None

    async def lifecycle(self, app):
        async with ClientSession(timeout=ClientTimeout(total=12)) as self.session:
            yield

    async def rpc(self, net, method, *params):
        backend = self.backends[net]
        payload = {"jsonrpc": "2.0", "id": 1, "method": method, "params": params}
        try:
            async with self.session.post(backend.url, headers={"Authorization": backend.authorization}, json=payload) as response:
                if response.status != 200:
                    raise web.HTTPServiceUnavailable(text="Mining node is unavailable.")
                data = await response.json(content_type=None)
        except (ClientError, TimeoutError, ValueError) as exc:
            raise web.HTTPServiceUnavailable(text="Mining node is unavailable.") from exc
        if data.get("error"):
            raise RPCError(data["error"].get("code"))
        return data["result"]

    async def template(self, net):
        async with self.locks[net]:
            current = self.templates.get(net)
            if current and time.monotonic() - current[0] < 2:
                return current[1:]
            if await self.rpc(net, "getblockhash", 0) != self.backends[net].genesis:
                raise web.HTTPServiceUnavailable(text="Mining node is on a different chain.")
            work = await self.rpc(net, "getblocktemplate", RULES)
            if work.get("ponw_genesis") != self.backends[net].genesis or "!ponw-v2" not in work["rules"]:
                raise web.HTTPServiceUnavailable(text="Mining node returned incompatible work.")
            # Core changes longpollid for a new tip or set of transactions.
            etag = '"' + hashlib.sha256(work["longpollid"].encode("ascii")).hexdigest() + '"'
            body = json.dumps(work, separators=(",", ":")).encode()
            self.templates[net] = (time.monotonic(), work, etag, body)
            return work, etag, body

    async def work(self, request):
        _, etag, body = await self.template(request.match_info["network"])
        headers = {"ETag": etag, "Cache-Control": "no-store"}
        if request.headers.get("If-None-Match") == etag:
            return web.Response(status=304, headers=headers)
        return web.Response(body=body, content_type="application/json", headers=headers)

    async def status(self, net, block_hash):
        try:
            header = await self.rpc(net, "getblockheader", block_hash)
        except RPCError as exc:
            if exc.code != -5:
                raise
            return reply("unknown", block_hash)
        depth = header["confirmations"]
        return reply("active" if depth > 0 else "orphaned", block_hash, depth)

    async def lookup(self, request):
        block_hash = request.match_info["hash"]
        if not HASH.fullmatch(block_hash):
            raise web.HTTPBadRequest(text="Invalid block hash.")
        return await self.status(request.match_info["network"], block_hash)

    async def submit(self, request):
        if request.content_type != "application/octet-stream":
            raise web.HTTPUnsupportedMediaType(text="Send a binary block.")
        if self.submissions.locked():
            raise web.HTTPTooManyRequests(text="Retry the submission shortly.")
        async with self.submissions:
            raw = await request.read()
            if len(raw) <= 116 or raw[72:76] != MARKER:
                raise web.HTTPBadRequest(text="Invalid PoNW block.")
            net = request.match_info["network"]
            canonical = raw[:72] + raw[76:84]
            ident = hashlib.sha256(hashlib.sha256(canonical).digest()).digest()
            block_hash = ident[::-1].hex()
            work, _, _ = await self.template(net)
            if raw[4:36][::-1].hex() != work["previousblockhash"]:
                known = await self.status(net, block_hash)
                return known if json.loads(known.body)["state"] != "unknown" else reply("orphaned", block_hash)
            seed = tagged("seed", bytes.fromhex(self.backends[net].genesis)[::-1] + ident)
            score = int.from_bytes(tagged("score", seed + raw[84:116]), "little")
            if raw[76:80][::-1].hex() != work["bits"] or score > int(work["target"], 16):
                return reply("rejected", block_hash)
            outcome = await self.rpc(net, "submitblock", raw.hex())
            if outcome in (None, "duplicate", "inconclusive", "duplicate-inconclusive"):
                self.templates.pop(net, None)
                return await self.status(net, block_hash)
            if outcome in ("inconclusive-not-best-prevblk", "stale-prevblk"):
                return reply("orphaned", block_hash)
            return reply("rejected", block_hash)

    def application(self):
        @web.middleware
        async def errors(request, handler):
            if "network" in request.match_info and request.match_info["network"] not in self.backends:
                raise web.HTTPNotFound(text="Unknown mining network.")
            try:
                return await handler(request)
            except RPCError as exc:
                raise web.HTTPServiceUnavailable(text="Mining node is not ready.") from exc

        app = web.Application(client_max_size=MAX_BLOCK + 1, middlewares=[errors])
        app.cleanup_ctx.append(self.lifecycle)
        prefix = "/miner/v1/{network}"
        app.router.add_get(prefix + "/work", self.work)
        app.router.add_post(prefix + "/blocks", self.submit)
        app.router.add_get(prefix + "/blocks/{hash}", self.lookup)
        return app


def configured_backends():
    result = {}
    for net, genesis in GENESIS.items():
        prefix = "QBIT_" + net.upper() + "_RPC_"
        result[net] = Backend("http://" + os.environ[prefix + "HOST"] + ":" + os.environ[prefix + "PORT"],
                              encode_basic_auth(os.environ[prefix + "USER"], os.environ[prefix + "PASSWORD"]), genesis)
    return result


if __name__ == "__main__":
    web.run_app(Gateway(configured_backends()).application(), port=8080, access_log=None)
