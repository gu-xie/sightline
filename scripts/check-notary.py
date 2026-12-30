"""Check access via Apple's saved profile without reading the credential here."""

import subprocess
import sys
import time


def check(profile: str) -> None:
    command = [
        "xcrun",
        "notarytool",
        "history",
        "--keychain-profile",
        profile,
        "--no-progress",
        "--output-format",
        "json",
    ]
    # Only the read-only request may be retried. Suppress private submission
    # history and keep credential errors out of shared build logs.
    for attempt in range(3):
        try:
            result = subprocess.run(
                command,
                check=False,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
                timeout=15,
            )
        except subprocess.TimeoutExpired:
            sys.exit(
                "Notary profile check timed out. Check the Mac's lock state and network."
            )
        if result.returncode == 0:
            return
        message = result.stderr.lower()
        if b"keychain" in message or b"user interaction" in message:
            sys.exit(
                "Saved notary profile unavailable. Unlock this Mac and check the profile name."
            )
        transient = (
            b"could not connect",
            b"connection refused",
            b"network",
            b"timed out",
            b"-1004",
        )
        if not any(word in message for word in transient):
            sys.exit(
                "Apple could not verify the saved notary profile. Check its access."
            )
        if attempt < 2:
            time.sleep(1 + attempt)
    sys.exit("Cannot reach Apple's notary service. Check the network.")


if __name__ == "__main__":
    check(sys.argv[1])
