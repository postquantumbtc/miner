"""Install the private miner service on the existing Qbitcoin CapRover manager."""
import argparse
import fcntl
import hashlib
import hmac
import importlib.util
import json
import os
import re
import secrets
import subprocess
import sys
import tempfile
import time
from pathlib import Path

METHODS = "getblockhash,getblocktemplate,getblockheader,submitblock"
CHAINS = {"main": 9332, "aden": 49332}
PRIVATE = Path("/opt/qbit/shared")


def write_private(path, contents, uid=None, gid=None):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as file:
        try:
            file.write(contents.encode())
            file.flush()
            os.fsync(file.fileno())
            if uid is not None:
                os.fchown(file.fileno(), uid, gid)
            os.replace(file.name, path)
        finally:
            Path(file.name).unlink(missing_ok=True)


def node_service(core, net):
    for name in ("srv-captain--qbit-core-" + net, "qbit-core-" + net):
        if subprocess.run(["docker", "service", "inspect", name],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0:
            return name
    raise RuntimeError("Cannot locate the Core service for " + net)


def container(core, name):
    tasks = core.docker("ps", "-q", "--filter", "label=com.docker.swarm.service.name=" + name).split()
    if len(tasks) != 1:
        raise RuntimeError("Expected one running Core task for " + name)
    return tasks[0]


def rpc_as_miner(cid, password, method, *args):
    return subprocess.run(["docker", "exec", "-i", cid, "qbitcoin-node", "cli", "-rpcclienttimeout=4",
                           "-rpcuser=miner", "-stdinrpcpass", method, *args], input=password + "\n", text=True,
                          capture_output=True, timeout=12)


def configure_node(core, net, credential):
    service = node_service(core, net)
    cid = container(core, service)
    genesis = core.docker("exec", cid, "qbitcoin-node", "cli", "getblockhash", "0")
    mounts = json.loads(core.docker("inspect", "--format", "{{json .Mounts}}", cid))
    [volume] = [m for m in mounts if m["Destination"] == "/var/lib/qbitcoin" and m["Type"] == "volume" and m["RW"]]
    data = Path(volume["Source"])
    path = data / "qbitcoin.conf"
    old = path.read_text() if path.exists() else ""
    salt, password = credential
    digest = hmac.new(salt.encode(), password.encode(), hashlib.sha256).hexdigest()
    section = (f"# BEGIN qbit-miner managed RPC\n[{net}]\nrpcauth=miner:{salt}${digest}\n"
               f"rpcwhitelist=miner:{METHODS}\n# END qbit-miner managed RPC\n")
    if section not in old:
        if re.search(r"^(?:rpcauth|rpcwhitelist)=miner:", old, re.MULTILINE):
            raise RuntimeError(f"Existing miner configuration in {net} differs from the managed credentials.")
        identity = path.stat() if path.exists() else data.stat()
        write_private(path, old + ("\n" if old else "") + section, identity.st_uid, identity.st_gid)
    if rpc_as_miner(cid, password, "getblockhash", "0").stdout.strip() != genesis:
        # A single writer restarts on its current persistent volume. Wait for it before touching the next network.
        core.docker("service", "update", "--force", "--detach=true", "--update-order", "stop-first", service)
        for _ in range(120):
            time.sleep(2)
            try:
                cid = container(core, service)
                if rpc_as_miner(cid, password, "getblockhash", "0").stdout.strip() == genesis:
                    break
            except (RuntimeError, subprocess.SubprocessError):
                pass
        else:
            raise RuntimeError("The limited RPC account did not become ready on " + net)
    denied = rpc_as_miner(cid, password, "getconnectioncount")
    if denied.returncode == 0:
        raise RuntimeError("The miner RPC account is missing its method restrictions on " + net)
    print(net, "Core mining access verified", flush=True)
    return service


def deploy(core, token, revision):
    if not re.fullmatch("[0-9a-f]{40}", revision):
        raise ValueError("Expected a full source commit.")
    image = "qbit-miner:git-" + revision
    if core.docker("image", "inspect", "--format", '{{index .Config.Labels "org.opencontainers.image.revision"}}', image) != revision:
        raise RuntimeError("The miner image must be built from the requested revision.")
    project = core.project_id(token)
    name = "qbit-miner"
    existing = core.check_owner(name, project)
    PRIVATE.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (PRIVATE / ".miner-deploy.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        path = PRIVATE / "miner-rpc.json"
        if not path.exists():
            write_private(path, json.dumps({net: [secrets.token_hex(16), secrets.token_urlsafe(36)] for net in CHAINS}))
        creds = json.loads(path.read_text())
        env = {}
        for net, port in CHAINS.items():
            host = configure_node(core, net, creds[net])
            prefix = "QBIT_" + net.upper() + "_RPC_"
            env.update({prefix + "HOST": host, prefix + "PORT": str(port), prefix + "USER": "miner",
                        prefix + "PASSWORD": creds[net][1]})
        if not existing:
            core.api(token, "user/apps/appDefinitions/register/", {"appName": name, "projectId": project, "hasPersistentData": False})
        core.api(token, "user/apps/appDefinitions/update/", {"appName": name, "notExposeAsWebApp": True,
                 "instanceCount": 1, "containerHttpPort": 8080, "ports": [],
                 "envVars": [{"key": k, "value": v} for k, v in env.items()]}, "PATCH")
        core.APPS[name] = ("miner", None, None)
        core.publish(token, "git-" + revision, [name], commit=revision)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--core-services", required=True, type=Path)
    parser.add_argument("--commit", required=True)
    opts = parser.parse_args()
    spec = importlib.util.spec_from_file_location("core_services", opts.core_services)
    core = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(core)
    deploy(core, json.load(sys.stdin)["token"], opts.commit)
