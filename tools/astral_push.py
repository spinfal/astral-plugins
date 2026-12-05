"""Push astral plugins to an iPhone from Windows, without iproxy.

astral's development server listens only on the phone's own localhost (port 9324),
so this tunnels to it through Apple's usbmux service (Apple Mobile Device Service,
127.0.0.1:27015), which reaches phones over USB, or over Wi-Fi when Wi-Fi sync is on.

    python tools/astral_push.py devices
    python tools/astral_push.py status  --code ABCD2345
    python tools/astral_push.py push plugins/relationship-notifier plugins/quote-card --code ABCD2345
    python tools/astral_push.py logs    --code ABCD2345
    python tools/astral_push.py eval rda.quote-card "return astral.api" --code ABCD2345
    python tools/astral_push.py rescue rda.quote-card rda.relationship-notifier --code ABCD2345

The pairing code is shown under Developer mode in astral's settings. It can also be
set once in the ASTRAL_DEV_PAIRING environment variable.
"""

import argparse
import base64
import json
import os
import plistlib
import socket
import struct
import sys
import tomllib
from pathlib import Path

USBMUX = ("127.0.0.1", 27015)
DEV_PORT = 9324
PLIST_MESSAGE = 8
ASSET_EXTENSIONS = {".mp3", ".m4a", ".wav", ".caf", ".aac", ".png", ".webp"}


class UsbmuxError(Exception):
    pass


def _send(sock, payload, tag):
    body = plistlib.dumps(payload)
    sock.sendall(struct.pack("<IIII", 16 + len(body), 1, PLIST_MESSAGE, tag) + body)


def _receive(sock):
    header = _read_exact(sock, 16)
    length, _version, _message, _tag = struct.unpack("<IIII", header)
    return plistlib.loads(_read_exact(sock, length - 16))


def _read_exact(sock, count):
    data = b""
    while len(data) < count:
        chunk = sock.recv(count - len(data))
        if not chunk:
            raise UsbmuxError("usbmux closed the connection")
        data += chunk
    return data


def _usbmux():
    try:
        return socket.create_connection(USBMUX, timeout=5)
    except OSError as error:
        raise UsbmuxError(
            f"can't reach Apple's usbmux service at {USBMUX[0]}:{USBMUX[1]} ({error}); "
            "is Apple Mobile Device Service running?"
        ) from error


def _request(payload):
    payload = {"ClientVersionString": "astral-push", "ProgName": "astral-push", **payload}
    sock = _usbmux()
    try:
        _send(sock, payload, 1)
        return _receive(sock)
    finally:
        sock.close()


def devices():
    reply = _request({"MessageType": "ListDevices"})
    found = []
    for entry in reply.get("DeviceList", []):
        properties = entry.get("Properties", {})
        found.append(
            {
                "id": entry.get("DeviceID"),
                "serial": properties.get("SerialNumber", "?"),
                "connection": properties.get("ConnectionType", "?"),
            }
        )
    return found


def pick_device(serial=None):
    found = devices()
    if serial:
        found = [device for device in found if device["serial"] == serial]
    if not found:
        raise UsbmuxError(
            "no iPhone found: plug it in with a cable, unlock it and tap Trust "
            "(or turn on Wi-Fi sync in the Apple Devices app)"
        )
    # Prefer a cable over Wi-Fi.
    found.sort(key=lambda device: device["connection"] != "USB")
    return found[0]


def tunnel(device, port=DEV_PORT):
    sock = _usbmux()
    network_port = ((port & 0xFF) << 8) | (port >> 8)
    _send(
        sock,
        {
            "MessageType": "Connect",
            "ClientVersionString": "astral-push",
            "ProgName": "astral-push",
            "DeviceID": device["id"],
            "PortNumber": network_port,
        },
        2,
    )
    reply = _receive(sock)
    if reply.get("Number", -1) != 0:
        sock.close()
        raise UsbmuxError(
            f"the phone refused port {port} (usbmux result {reply.get('Number')}); "
            "turn on Developer mode in astral's settings and relaunch Discord"
        )
    sock.settimeout(30)
    return sock


def http(device, method, path, code, body=None):
    sock = tunnel(device)
    try:
        data = b"" if body is None else json.dumps(body).encode()
        head = [
            f"{method} {path} HTTP/1.1",
            "Host: 127.0.0.1",
            "Connection: close",
            f"Content-Length: {len(data)}",
        ]
        if code:
            head.append(f"X-Astral-Pairing: {code}")
        if body is not None:
            head.append("Content-Type: application/json")
        sock.sendall(("\r\n".join(head) + "\r\n\r\n").encode() + data)
        response = b""
        while True:
            try:
                chunk = sock.recv(65536)
            except socket.timeout:
                break
            if not chunk:
                break
            response += chunk
    finally:
        sock.close()
    header, _, text = response.partition(b"\r\n\r\n")
    status_line = header.split(b"\r\n", 1)[0].decode(errors="replace")
    return status_line, text.decode(errors="replace")


def rescue(device, code, plugin_ids, seconds=180, log_path="rescue-logs.json"):
    """Waits for Discord's dev server to come up during a launch, saves its log, then turns plugins off."""
    import time

    deadline = time.time() + seconds
    while time.time() < deadline:
        try:
            status, text = http(device, "GET", "/logs", code)
        except (UsbmuxError, OSError):
            time.sleep(0.15)
            continue
        if " 200 " not in f"{status} ":
            print(f"dev server answered: {status} {text[:200]}")
            time.sleep(0.15)
            continue
        Path(log_path).write_text(text, encoding="utf-8")
        print(f"saved the log to {log_path}")
        for plugin_id in plugin_ids:
            try:
                status, text = http(device, "POST", "/plugin/enabled", code, {"id": plugin_id, "enabled": False})
                print(f"{plugin_id}: {status} {text.strip()}")
            except (UsbmuxError, OSError) as error:
                print(f"{plugin_id}: failed ({error})")
        return 0
    print("Discord's dev server never came up")
    return 1


def plugin_payload(folder):
    folder = Path(folder)
    manifest_text = (folder / "manifest.toml").read_text(encoding="utf-8")
    manifest = tomllib.loads(manifest_text)
    main_name = manifest.get("main", "main.lua")
    modules = {}
    for path in sorted(folder.rglob("*.lua")):
        relative = path.relative_to(folder).as_posix()
        if relative == main_name or relative.startswith("tests/"):
            continue
        modules[relative] = path.read_text(encoding="utf-8")
    for path in sorted((folder / "i18n").glob("*.toml")):
        modules[f"i18n/{path.name}"] = path.read_text(encoding="utf-8")
    assets = {}
    for path in sorted(folder.rglob("*")):
        if path.is_file() and path.suffix.lower() in ASSET_EXTENSIONS:
            assets[path.relative_to(folder).as_posix()] = base64.b64encode(path.read_bytes()).decode()
    return manifest.get("id", folder.name), {
        "manifest": manifest_text,
        "main": (folder / main_name).read_text(encoding="utf-8"),
        "modules": modules,
        "assets": assets,
    }


def main():
    parser = argparse.ArgumentParser(description="Push astral plugins to an iPhone over usbmux.")
    parser.add_argument("command", choices=["devices", "status", "push", "logs", "eval", "rescue"])
    parser.add_argument("folders", nargs="*", help="plugin folders for push, or a plugin id and Lua code for eval")
    parser.add_argument("--code", default=os.environ.get("ASTRAL_DEV_PAIRING", ""), help="pairing code")
    parser.add_argument("--serial", help="pick a device by serial number (UDID)")
    args = parser.parse_args()
    code = args.code.replace("-", "").strip().upper()

    try:
        if args.command == "devices":
            found = devices()
            if not found:
                print("no devices")
            for device in found:
                print(f"{device['serial']}  {device['connection']}  (usbmux id {device['id']})")
            return 0

        device = pick_device(args.serial)
        print(f"using {device['serial']} over {device['connection']}", file=sys.stderr)
        if args.command == "status":
            status, text = http(device, "GET", "/status", code)
            print(status)
            print(text)
        elif args.command == "eval":
            if len(args.folders) != 2:
                parser.error("eval needs a plugin id and the Lua code to run")
            status, text = http(device, "POST", "/eval", code, {"plugin": args.folders[0], "code": args.folders[1]})
            print(status)
            print(text)
        elif args.command == "rescue":
            if not args.folders:
                parser.error("rescue needs the plugin ids to turn off")
            return rescue(device, code, args.folders)
        elif args.command == "logs":
            status, text = http(device, "GET", "/logs", code)
            print(status)
            print(text)
        else:
            if not args.folders:
                parser.error("push needs at least one plugin folder")
            failed = False
            for folder in args.folders:
                plugin_id, payload = plugin_payload(folder)
                status, text = http(device, "PUT", "/plugin", code, payload)
                print(f"{plugin_id}: {status}")
                if text.strip():
                    print(text.strip())
                failed = failed or " 200 " not in f"{status} "
            return 1 if failed else 0
    except UsbmuxError as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
