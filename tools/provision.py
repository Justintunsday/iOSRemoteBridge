"""Create local pairing files for the OpenCode mobile-use service."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import secrets
import shutil
import ssl
import subprocess

def openssl_path():
    result = shutil.which("openssl")
    if not result:
        candidate = Path("C:/Program Files/Git/usr/bin/openssl.exe")
        if candidate.exists(): result = str(candidate)
    if not result: raise RuntimeError("OpenSSL is required to create a local TLS identity")
    return result

def provision(host, directory, port=7444, *, allow_loopback_tls=False, loopback_only=False):
    if type(port) is not int or not 1024 <= port <= 65535 or port == 7443:
        raise ValueError("choose a dedicated port in 1024..65535 other than 7443")
    if loopback_only:
        allow_loopback_tls = True
    directory = Path(directory)
    if directory.exists(): raise ValueError("choose a new output directory; existing credentials are never overwritten")
    directory.mkdir(parents=True, mode=0o700)
    key, cert, p12 = (directory / n for n in ("server.key", "server.crt", "server.p12"))
    password, token = secrets.token_hex(32), secrets.token_hex(32)
    exe = openssl_path()
    subprocess.run([exe, "req", "-x509", "-newkey", "rsa:3072", "-sha256", "-nodes", "-days", "365",
                    "-subj", "/CN=iOSRemoteBridge OpenCode mobile-use", "-keyout", str(key), "-out", str(cert)],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    env = dict(os.environ, IRB_P12_PASSWORD=password)
    subprocess.run([exe, "pkcs12", "-export", "-inkey", str(key), "-in", str(cert), "-out", str(p12),
                    "-keypbe", "PBE-SHA1-3DES", "-certpbe", "PBE-SHA1-3DES", "-macalg", "sha1",
                    "-passout", "env:IRB_P12_PASSWORD"], env=env, check=True,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    pin = hashlib.sha256(ssl.PEM_cert_to_DER_cert(cert.read_text())).hexdigest()
    pairing = {"service": "opencode-mobile-use", "port": port, "token": token}
    device_cfg = dict(pairing, p12_password=password)
    if allow_loopback_tls:
        device_cfg["allow_loopback_tls"] = True
    if loopback_only:
        device_cfg["loopback_only"] = True
    (directory / "device-config.json").write_text(json.dumps(device_cfg, indent=2))
    (directory / "client-config.json").write_text(json.dumps(dict(pairing, host=host, certificate_sha256=pin), indent=2))
    for path in directory.iterdir(): path.chmod(0o600)
    return pin

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", required=True, help="iPhone Wi-Fi IPv4 address (or 127.0.0.1 with --allow-loopback-tls)")
    parser.add_argument("--output", default="credentials/opencode-mobile-use")
    parser.add_argument("--port", type=int, default=7444)
    parser.add_argument("--allow-loopback-tls", action="store_true",
                        help="allow TLS 1.2+ + IRB_AUTH connections on 127.0.0.1 in addition to Wi-Fi")
    parser.add_argument("--loopback-only", action="store_true",
                        help="bind TLS listener strictly to 127.0.0.1 (implies --allow-loopback-tls)")
    args = parser.parse_args()
    try:
        pin = provision(args.host, args.output, args.port,
                        allow_loopback_tls=args.allow_loopback_tls,
                        loopback_only=args.loopback_only)
    except (OSError, ValueError) as exc:
        parser.error(str(exc))
    print(f"Created local pairing files in {args.output}; certificate SHA256: {pin}")
    print("Install device-config.json and server.p12 in /var/mobile/Library/iOSRemoteBridgeOpenCode. See docs/OPENCODE_MOBILE_USE.md.")

if __name__ == "__main__": main()
