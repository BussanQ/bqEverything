#!/usr/bin/env python3
"""Check the signed distribution bundle without printing private values."""
import os
from pathlib import Path
import pwd
import re
import socket
import sys


EXPECTED = {
    "Contents/Info.plist",
    "Contents/MacOS/EverythingMac",
    "Contents/Resources/AppIcon.icns",
    "Contents/_CodeSignature/CodeResources",
}


def verify(app):
    files = set()
    for entry in app.rglob("*"):
        if entry.is_symlink():
            sys.exit("Bundle check failed: unexpected symbolic link.")
        if not entry.is_dir():
            files.add(entry.relative_to(app).as_posix())
    if files != EXPECTED:
        sys.exit("Bundle check failed: unexpected or missing files.")

    account = pwd.getpwuid(os.getuid())
    host = socket.gethostname()
    names = {account.pw_name, account.pw_gecos.split(",")[0], host, host.split(".")[0]}
    paths = {
        str(Path(__file__).resolve().parents[1]), str(Path.home()), account.pw_dir,
        "/Users/", "/Volumes/", "/var/folders/", "/private/tmp/", "/Applications/Xcode",
        "/Library/Developer/", ".xctoolchain/", "/.build/",
    }
    checks = []
    for encoding in ("utf-8", "utf-16le", "utf-16be"):
        for path in paths - {"", "/"}:
            checks.append(("local path", re.compile(re.escape(path.encode(encoding)))))
        for name in names - {""}:
            literal = re.escape(name.encode(encoding))
            checks.append(("account or host", re.compile(rb"(?<![a-z0-9])" + literal +
                                                        rb"(?![a-z0-9])", re.I)))
    checks.extend([
        ("email address", re.compile(rb"[\w.+-]{1,64}@[\w.-]{1,128}\.[a-zA-Z]{2,24}\b")),
        ("private key", re.compile(rb"-----BEGIN (?:[A-Z0-9 ]+ )?PRIVATE KEY-----")),
    ])
    for filename in sorted(files):
        data = (app / filename).read_bytes()
        for kind, pattern in checks:
            if pattern.search(data):
                sys.exit(f"Bundle check failed: {kind} found in {filename}.")
    print(f"Bundle check passed for {len(files)} files.")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("Usage: python3 Scripts/verify-app.py <app>")
    verify(Path(sys.argv[1]))
