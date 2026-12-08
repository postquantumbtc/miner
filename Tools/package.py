"""Build the self-contained arm64 application and unsigned drag-install disk image."""
import argparse
import hashlib
import plistlib
import shutil
import subprocess
import tarfile
import tempfile
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CORE = "qbitcoin-v3.0.0-macos-arm64"
CORE_SHA = "a27c6b9dc4d2f1369fcc5535c4b9c9b42da8712965a5960b778b27f4564c1eae"
ASSET = "Qbitcoin-Miner-macOS-arm64.dmg"


def run(*args):
    subprocess.run(list(map(str, args)), check=True)


def package(archive, tag):
    build, dist = ROOT / ".build", ROOT / "dist"
    build.mkdir(exist_ok=True)
    dist.mkdir(exist_ok=True)
    info = ROOT / "Packaging/Info.plist"
    if tag and "v" + plistlib.loads(info.read_bytes())["CFBundleShortVersionString"] != tag:
        raise ValueError("The release tag must match the application version.")
    if archive is None:
        archive = build / (CORE + ".tar.gz")
        if not archive.exists():
            url = "https://github.com/postquantumbtc/qbitcoin/releases/download/v3.0.0/" + archive.name
            with tempfile.NamedTemporaryFile(dir=build) as download:
                with urllib.request.urlopen(url, timeout=90) as response:
                    shutil.copyfileobj(response, download)
                download.flush()
                if hashlib.sha256(Path(download.name).read_bytes()).hexdigest() != CORE_SHA:
                    raise ValueError("Core download checksum mismatch.")
                shutil.copyfile(download.name, archive)
    if hashlib.sha256(archive.read_bytes()).hexdigest() != CORE_SHA:
        raise ValueError("Core archive checksum mismatch.")
    with tempfile.TemporaryDirectory(dir=build) as folder:
        temporary = Path(folder)
        stage = temporary / "image"
        bundle = stage / "Qbitcoin Miner.app"
        contents = bundle / "Contents"
        mac, resources = contents / "MacOS", contents / "Resources"
        mac.mkdir(parents=True)
        resources.mkdir()
        (stage / "Applications").symlink_to("/Applications")
        shutil.copyfile(info, contents / "Info.plist")
        shutil.copyfile(ROOT / "COPYING", resources / "COPYING")
        for logo in ("qbit-logo.svg", "qbit-symbol.svg"):
            shutil.copyfile(ROOT / "Packaging" / logo, resources / logo)
        with tarfile.open(archive) as source:
            for member, dest in [("bin/qbit-util", mac / "qbit-util"), ("COPYING", resources / "Core-COPYING"),
                                 ("LICENSE-mldsa-native", resources / "LICENSE-mldsa-native")]:
                with source.extractfile(CORE + "/" + member) as stream, dest.open("wb") as output:
                    shutil.copyfileobj(stream, output)
        (mac / "qbit-util").chmod(0o755)
        run("xcrun", "coremlcompiler", "compile", ROOT / "Packaging/PoNW.mlpackage", resources)
        run("xcrun", "swiftc", "-swift-version", "5", "-target", "arm64-apple-macos15.0", "-parse-as-library",
            "-whole-module-optimization", "-O", *sorted((ROOT / "Sources/Miner").glob("*.swift")),
            "-o", mac / "QbitcoinMiner")
        icons = temporary / "Miner.iconset"
        icons.mkdir()
        for size in (16, 32, 128, 256, 512):
            for scale in (1, 2):
                file = icons / (f"icon_{size}x{size}" + ("@2x" if scale == 2 else "") + ".png")
                subprocess.run(["sips", "-z", str(size * scale), str(size * scale), str(ROOT / "Packaging/Icon.png"),
                                "--out", str(file)], stdout=subprocess.DEVNULL, check=True)
        run("iconutil", "-c", "icns", icons, "-o", resources / "Miner.icns")
        # The arm64 linker seals the executable only. Seal the entire finished app locally.
        run("codesign", "--force", "--sign", "-", "--timestamp=none", bundle)
        run("hdiutil", "create", "-quiet", "-format", "UDZO", "-fs", "HFS+", "-volname", "Qbitcoin Miner",
            "-srcfolder", stage, temporary / ASSET)
        mount = temporary / "mounted"
        mount.mkdir()
        run("hdiutil", "attach", "-quiet", "-readonly", "-nobrowse", "-mountpoint", mount, temporary / ASSET)
        try:
            run("codesign", "--verify", "--deep", "--strict", "--all-architectures", mount / bundle.name)
        finally:
            run("hdiutil", "detach", "-quiet", mount)
        digest = hashlib.sha256((temporary / ASSET).read_bytes()).hexdigest()
        (temporary / ASSET).replace(dist / ASSET)
        (dist / "SHA256SUMS").write_text(f"{digest}  {ASSET}\n")
        print(f"{digest}  {dist / ASSET}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--core-archive", type=Path)
    parser.add_argument("--tag")
    args = parser.parse_args()
    package(args.core_archive, args.tag)
