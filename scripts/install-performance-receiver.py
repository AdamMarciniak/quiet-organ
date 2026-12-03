#!/usr/bin/env python3
"""Install the current user's receiver and export its private Quiet Organ pairing file."""
import argparse
import os
import json
from pathlib import Path
import plistlib
import re
import secrets
import shutil
import subprocess
import sys
import tempfile

LABEL = "local.quietorgan.performance-receiver"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("profile", type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    host = subprocess.check_output(["/usr/sbin/scutil", "--get", "LocalHostName"], text=True).strip()
    if not re.fullmatch(r"[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?", host):
        raise ValueError("Invalid local hostname")
    host += ".local"
    folder = Path.home() / "Library/Application Support/QuietOrganReceiver"
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    key, cert, token = (folder / name for name in ("pairing-ca.key", "pairing-ca.pem", "token"))
    if not key.exists() and not cert.exists():
        with tempfile.TemporaryDirectory(dir=folder) as tmp:
            stage = Path(tmp)
            subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1825",
                            "-subj", "/CN=Quiet Organ private receiver CA", "-addext", "subjectAltName=DNS:" + host,
                            "-addext", "basicConstraints=critical,CA:TRUE,pathlen:0",
                            "-addext", "keyUsage=critical,keyCertSign,cRLSign",
                            "-keyout", stage / "key", "-out", stage / "cert"],
                           check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
            (stage / "key").replace(key)
            (stage / "cert").replace(cert)
    if not token.exists():
        token.write_text(secrets.token_hex(32))
    if not all(p.is_file() for p in (key, cert, token)):
        raise RuntimeError("Incomplete receiver identity in " + str(folder))
    match = subprocess.check_output(["openssl", "x509", "-in", cert, "-noout", "-checkhost", host], text=True)
    if "does match certificate" not in match:
        raise RuntimeError("Receiver identity belongs to a different local hostname")
    (folder / "listener.json").write_text(json.dumps({"host": host, "openssl": shutil.which("openssl")}))

    der = subprocess.check_output(["openssl", "x509", "-in", cert, "-outform", "DER"])
    profile = {"host": host, "certificate": der, "token": token.read_text().strip()}
    args.profile.write_bytes(plistlib.dumps(profile))
    args.profile.chmod(0o600)
    receiver = folder / "performance-receiver.py"
    shutil.copyfile(Path(__file__).with_name(receiver.name), receiver)
    agents = Path.home() / "Library/LaunchAgents"
    agents.mkdir(parents=True, exist_ok=True)
    agent = agents / (LABEL + ".plist")
    agent.write_bytes(plistlib.dumps({"Label": LABEL, "ProgramArguments": [
        shutil.which("python3") or sys.executable, str(receiver), "--directory", str(folder)],
        "RunAtLoad": True, "KeepAlive": True, "ThrottleInterval": 15, "Umask": 0o077,
        "StandardErrorPath": str(folder / "receiver-errors.log")}))
    domain = "gui/" + str(os.getuid())
    target = domain + "/" + LABEL
    if subprocess.run(["launchctl", "print", target], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0:
        subprocess.run(["launchctl", "bootout", target], check=True)
    subprocess.run(["launchctl", "bootstrap", domain, str(agent)], check=True)
    print("Receiver started for", host, "on TCP 48180")
    print("Database:", folder / "performance.sqlite3")


if __name__ == "__main__":
    main()
