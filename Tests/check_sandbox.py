"""Check a release bundle and its signed entitlements using synthetic local traffic.

Usage: python3 Tests/check_sandbox.py "build/release/Sortie.app"
Run outside any outer sandbox that would also deny the positive control.
"""

import pathlib
import plistlib
import socket
import subprocess
import sys
import tempfile


def run(*args, output=False):
    return subprocess.run(args, check=True, capture_output=output).stdout


def check_probe(probe, mode):
    marker = b"sortie-synthetic"
    for protocol, kind in (("tcp", socket.SOCK_STREAM), ("udp", socket.SOCK_DGRAM)):
        with socket.socket(socket.AF_INET, kind) as listener:
            listener.bind(("127.0.0.1", 0))
            listener.settimeout(2)
            if kind == socket.SOCK_STREAM:
                listener.listen(1)
            run(probe, str(listener.getsockname()[1]), protocol, mode)
            if mode == "allow":
                if kind == socket.SOCK_STREAM:
                    connection, _ = listener.accept()
                    with connection:
                        connection.settimeout(2)
                        received = connection.makefile("rb").read(len(marker))
                else:
                    received, _ = listener.recvfrom(256)
                if received != marker:
                    sys.exit("Positive control did not receive the synthetic marker.")
            else:
                listener.settimeout(0.1)
                try:
                    if kind == socket.SOCK_STREAM:
                        connection, _ = listener.accept()
                        connection.close()
                    else:
                        listener.recvfrom(256)
                except socket.timeout:
                    continue
                sys.exit("The signed sandbox probe reached the loopback listener.")


def main(app):
    run("codesign", "--verify", "--strict", app)
    signed = run("codesign", "-d", "--entitlements", "-", "--xml", app, output=True)
    required = {key: True for key in (
        "com.apple.security.app-sandbox",
        "com.apple.security.files.user-selected.read-write",
        "com.apple.security.files.bookmarks.app-scope",
    )}
    if plistlib.loads(signed) != required:
        sys.exit("Release entitlement allowlist mismatch.")
    print("PASS: release signature and exact entitlement allowlist.", flush=True)

    executable_name = plistlib.loads((app / "Contents/Info.plist").read_bytes())["CFBundleExecutable"]
    executable = app / "Contents/MacOS" / executable_name
    model_linked = b"FoundationModels" in run("otool", "-L", executable, output=True)
    model_symbols = b"FoundationModels" in run("nm", "-u", executable, output=True)
    with tempfile.TemporaryDirectory(prefix="sortie-network-qualification-") as temporary:
        root = pathlib.Path(temporary)
        helper = root / "NetworkProbe.app"
        macos = helper / "Contents/MacOS"
        macos.mkdir(parents=True)
        binary = macos / "NetworkProbe"
        (helper / "Contents/Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": "local.sortie.SyntheticNetworkProbe",
            "CFBundleExecutable": binary.name,
            "CFBundlePackageType": "APPL",
            "CFBundleVersion": "1",
        }))
        entitlements = root / "entitlements.plist"
        entitlements.write_bytes(signed)
        run("xcrun", "clang", "-Wall", "-Wextra", "-Werror",
            pathlib.Path(__file__).with_name("SandboxProbe.c"), "-o", binary)
        run("codesign", "--force", "--sign", "-", helper, output=True)
        check_probe(binary, "allow")
        print("PASS: positive control delivered the local TCP and UDP markers.", flush=True)
        run("codesign", "--force", "--sign", "-", "--entitlements", entitlements, helper, output=True)
        run("codesign", "--verify", "--strict", helper)
        check_probe(binary, "deny")
        print("PASS: the same probe with the release entitlements received permission errors; no marker arrived.", flush=True)

    if model_linked or model_symbols:
        sys.exit("The release binary still links or imports FoundationModels. The model path is unqualified.")
    print("PASS: the release binary has no FoundationModels dependency or imported model symbols.")
    print("This check covers the rules-only binary and direct sandbox network access. "
          "Testing the model service and other delegated services requires an isolated Mac or VM.")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    main(pathlib.Path(sys.argv[1]).resolve())
