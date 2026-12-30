"""Check the public Sparkle feed and DMG without access to the signing machine."""

import base64
import plistlib
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey

RELEASES = "https://github.com/gu-xie/sightline/releases"
SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def verify(plist, directory):
    with plist.open("rb") as handle:
        info = plistlib.load(handle)
    require(info["CFBundleIdentifier"] == "com.guxie.sightline", "Unexpected app")
    require(
        info["SUFeedURL"] == f"{RELEASES}/latest/download/appcast.xml", "Wrong feed URL"
    )
    for flag in (
        "SURequireSignedFeed",
        "SUVerifyUpdateBeforeExtraction",
        "SURequireFeedBundleIdentifier",
    ):
        require(info[flag] is True, f"Required setting missing: {flag}")
    key = Ed25519PublicKey.from_public_bytes(
        base64.b64decode(info["SUPublicEDKey"], validate=True)
    )
    data = (directory / "appcast.xml").read_bytes()
    require(len(data) <= 32768, "Unexpected feed size")
    body, marker, trailer = data.partition(b"<!-- sparkle-signatures:\n")
    fields = re.fullmatch(
        rb"edSignature: ([A-Za-z0-9+/=]+)\nlength: ([0-9]+)\n-->\n", trailer
    )
    require(
        marker and fields and int(fields[2]) == len(body),
        "Missing or malformed feed signature",
    )
    key.verify(base64.b64decode(fields[1], validate=True), body)
    root = ET.fromstring(body)
    require(
        root.tag == "rss" and len(root.findall("channel")) == 1,
        "Unexpected feed layout",
    )
    channel = root.find("channel")
    require(
        channel.findtext(SPARKLE + "bundleIdentifier") == info["CFBundleIdentifier"],
        "Wrong app",
    )
    [item] = channel.findall("item")
    version = info["CFBundleShortVersionString"]
    require(
        item.findtext(SPARKLE + "version") == info["CFBundleVersion"], "Wrong build"
    )
    require(
        item.findtext(SPARKLE + "shortVersionString") == version,
        "Wrong release version",
    )
    require(
        item.findtext(SPARKLE + "minimumSystemVersion")
        == info["LSMinimumSystemVersion"],
        "Wrong macOS minimum",
    )
    [enclosure] = item.findall("enclosure")
    name = f"Sightline-{version}-macos-arm64.dmg"
    require(
        enclosure.get("url") == f"{RELEASES}/download/v{version}/{name}",
        "Wrong update URL",
    )
    image = (directory / name).read_bytes()
    require(int(enclosure.attrib["length"]) == len(image) > 0, "Incorrect image size")
    key.verify(
        base64.b64decode(enclosure.attrib[SPARKLE + "edSignature"], validate=True),
        image,
    )
    print(
        f"Verified the appcast and disk image for Sightline {version} ({info['CFBundleVersion']})."
    )


if __name__ == "__main__":
    verify(Path(sys.argv[1]), Path(sys.argv[2]))
