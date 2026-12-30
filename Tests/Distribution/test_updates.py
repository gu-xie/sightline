"""Real Sparkle integration using disposable apps, an in-memory key and a loopback feed."""

import base64
import http.server
import plistlib
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from pathlib import Path

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

ROOT = Path(__file__).resolve().parents[2]
SCENARIOS = (
    "disabled",
    "current",
    "older",
    "notify",
    "tampered-feed",
    "wrong-app",
    "tampered-download",
    "install",
)


def run(*cmd):
    subprocess.run(cmd, check=True, stdout=subprocess.DEVNULL, timeout=90)


class Server(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.server.requests.append(self.path)
        data = self.server.files.get(self.path)
        if data is None:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header(
            "Content-Type",
            "application/xml"
            if self.path.endswith(".xml")
            else "application/octet-stream",
        )
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        pass


def signed_feed(key, identifier, address, image, build):
    signature = base64.b64encode(key.sign(image)).decode("ascii")
    xml = f"""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
<channel><title>Update test</title>
<sparkle:bundleIdentifier>{identifier}</sparkle:bundleIdentifier>
<item><title>Version 2</title>
<sparkle:version>{build}</sparkle:version>
<sparkle:shortVersionString>2.0</sparkle:shortVersionString>
<sparkle:minimumSystemVersion>14.2</sparkle:minimumSystemVersion>
<enclosure url="{address}/Update.dmg" length="{len(image)}" type="application/octet-stream" sparkle:edSignature="{signature}"/>
</item></channel></rss>
""".encode()
    signed = base64.b64encode(key.sign(xml)).decode("ascii")
    return (
        xml
        + f"<!-- sparkle-signatures:\nedSignature: {signed}\nlength: {len(xml)}\n-->\n".encode()
    )


def exercise(root, server, scenario):
    folder = root / scenario
    folder.mkdir()
    current = folder / "UpdateHost.app"
    updated = folder / "new" / "UpdateHost.app"
    identifier = "com.guxie.sightline.test.a" + uuid.uuid4().hex
    address = f"http://127.0.0.1:{server.server_port}"
    key = Ed25519PrivateKey.generate()
    info = plistlib.loads((ROOT / "Resources/Info.plist").read_bytes())
    info.update(
        CFBundleName="UpdateHost",
        CFBundleDisplayName="UpdateHost",
        CFBundleExecutable="UpdateHost",
        CFBundleIdentifier=identifier,
        SUFeedURL=address + "/appcast.xml",
        SUPublicEDKey=base64.b64encode(key.public_key().public_bytes_raw()).decode(
            "ascii"
        ),
        SightlineRelease=True,
    )
    if scenario == "notify":
        info["SUAutomaticallyUpdate"] = False
    if scenario == "disabled":
        info["SUEnableAutomaticChecks"] = False

    def fixture(app, version):
        contents = app / "Contents"
        (contents / "MacOS").mkdir(parents=True)
        shutil.copy2(root / "UpdateHost", contents / "MacOS")
        shutil.copytree(
            root / "Sparkle.framework",
            contents / "Frameworks/Sparkle.framework",
            symlinks=True,
        )
        info.update(
            CFBundleVersion=str(version), CFBundleShortVersionString=f"{version}.0"
        )
        (contents / "Info.plist").write_bytes(plistlib.dumps(info))
        run("codesign", "--force", "--timestamp=none", "-s", "-", app)
        run("codesign", "--verify", "--deep", "--strict", app)

    initial = 3 if scenario == "older" else 1
    fixture(current, initial)
    data = b"never requested"
    if scenario in ("install", "tampered-download"):
        fixture(updated, 2)
        dmg = folder / "Update.dmg"
        run(
            "hdiutil",
            "create",
            "-quiet",
            "-format",
            "UDZO",
            "-fs",
            "HFS+",
            "-srcfolder",
            updated.parent,
            dmg,
        )
        data = dmg.read_bytes()
    build = 1 if scenario == "current" else 2
    feed = signed_feed(
        key,
        "other.bundle" if scenario == "wrong-app" else identifier,
        address,
        data,
        build,
    )
    if scenario == "tampered-feed":
        feed = feed.replace(b"Version 2", b"Version 3")
    if scenario == "tampered-download":
        data = bytes([data[0] ^ 1]) + data[1:]
    server.requests = []
    server.files = {"/appcast.xml": feed, "/Update.dmg": data}
    home = folder / "Home"
    home.mkdir()
    run_env = {
        "HOME": str(home),
        "CFFIXED_USER_HOME": str(home),
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
    }
    proc = subprocess.run(
        [current / "Contents/MacOS/UpdateHost", scenario],
        env=run_env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        check=False,
        text=True,
        timeout=45,
    )
    print(
        scenario, server.requests, proc.stdout.strip().replace("\n", " · "), flush=True
    )
    expected = {
        "disabled": "idle",
        "notify": "available",
        "current": "current",
        "older": "current",
        "install": "ready",
    }.get(scenario, "failed")
    if proc.returncode != 0 or "finish " + expected not in proc.stdout:
        print(proc.stderr[-1600:], file=sys.stderr)
        raise AssertionError(f"Unexpected updater result in {scenario}")
    assert server.requests.count("/appcast.xml") == (0 if scenario == "disabled" else 1)
    assert ("/Update.dmg" in server.requests) == (
        scenario in ("install", "tampered-download")
    )
    assert all(path in server.files for path in server.requests)

    def installed_version():
        try:
            return plistlib.loads((current / "Contents/Info.plist").read_bytes())[
                "CFBundleVersion"
            ]
        except FileNotFoundError:
            return None

    if scenario == "install":
        deadline = time.monotonic() + 25
        while installed_version() != "2" and time.monotonic() < deadline:
            time.sleep(0.1)
        assert installed_version() == "2", "A verified update did not install on quit"
        run("codesign", "--verify", "--strict", "--deep", current)
    else:
        assert installed_version() == str(initial), "Unexpected replacement"


def main():
    scenarios = sys.argv[1:] or SCENARIOS
    if not set(scenarios).issubset(SCENARIOS):
        raise SystemExit(f"Choose from {', '.join(SCENARIOS)}")
    framework = ROOT / "dist/Sightline.app/Contents/Frameworks/Sparkle.framework"
    with tempfile.TemporaryDirectory(
        prefix="update-e2e.", dir=ROOT / ".build"
    ) as stage:
        root = Path(stage)
        shutil.copytree(framework, root / "Sparkle.framework", symlinks=True)
        # Compile with the SwiftPM headers and run the stripped, packaged framework.
        binaries = subprocess.check_output(
            ["swift", "build", "-c", "release", "--show-bin-path"], cwd=ROOT, text=True
        ).strip()
        run(
            "swiftc",
            "-warnings-as-errors",
            "-swift-version",
            "5",
            "-parse-as-library",
            "-F",
            binaries,
            "-Xlinker",
            "-rpath",
            "-Xlinker",
            "@executable_path/../Frameworks",
            ROOT / "Sources/Sightline/SoftwareUpdates.swift",
            ROOT / "Tests/Distribution/UpdateHost.swift",
            "-o",
            root / "UpdateHost",
        )
        with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Server) as server:
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                for scenario in scenarios:
                    exercise(root, server, scenario)
            finally:
                server.shutdown()
                thread.join()


if __name__ == "__main__":
    main()
