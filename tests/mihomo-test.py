"""Exercise exported Mihomo proxies against a loopback Xray, without geo downloads."""
import contextlib
import http.server
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import threading
import time

import yaml

EDGE = Path(__file__).resolve().parents[1] / "etxr.sh"
XRAY = os.environ.get("XRAY", "xray")
MIHOMO = os.environ.get("MIHOMO", "mihomo")
SING_BOX = os.environ.get("SING_BOX", "sing-box")
LOCAL = "127.0.0.1"


def run(*args):
    return subprocess.check_output(args, text=True, timeout=30)


def port(kind=socket.SOCK_STREAM):
    with socket.socket(type=kind) as sock:
        sock.bind((LOCAL, 0))
        return sock.getsockname()[1]


@contextlib.contextmanager
def running(listen, *args, udp=False, env=None):
    with subprocess.Popen(args, stdin=subprocess.DEVNULL, env=env) as proc:
        try:
            for _ in range(100):
                if proc.poll() is not None:
                    raise RuntimeError(f"{args[0]} exited before listening")
                if udp:
                    if f":{listen:04X} " in Path("/proc/net/udp").read_text():
                        break
                    time.sleep(0.05)
                    continue
                try:
                    with socket.create_connection((LOCAL, listen), timeout=0.2) as sock:
                        if args[0] == MIHOMO:
                            sock.sendall(b"\x05\x01\x00")
                            if sock.recv(2, socket.MSG_WAITALL) != b"\x05\x00":
                                raise ConnectionError("Mihomo SOCKS listener not ready")
                        break
                except OSError:
                    time.sleep(0.05)
            else:
                raise TimeoutError(args[0])
            yield
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=4)
            except subprocess.TimeoutExpired:
                proc.kill()


class Probe(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(204)
        self.end_headers()

    do_HEAD = do_GET


def check_auto_delay(root, config, target, cert):
    groups = [dict(group) for group in config["proxy-groups"]]
    selector, = [g for g in groups if g.get("interval")]
    assert selector["type"] == "select" and selector["include-all"] and not selector["lazy"]
    assert selector["interval"] == 300 and selector["timeout"] == 5000
    assert selector["url"] == "https://www.gstatic.com/generate_204" and selector["expected-status"] == 204

    # Accelerate the timer and keep probes on loopback. Only read history, never request a delay.
    selector.update(url=f"http://{LOCAL}:{target}/generate_204", interval=2)
    api = str(root / "delay.sock")
    client = {"socks-port": port(), "external-controller-unix": api,
              "proxies": config["proxies"], "proxy-groups": groups,
              "unified-delay": config["unified-delay"], "rules": ["MATCH,REJECT"]}
    (root / "delay.yaml").write_text(json.dumps(client, ensure_ascii=False), encoding="utf-8")
    names = [p["name"] for p in config["proxies"]]
    with running(client["socks-port"], MIHOMO, "-d", str(root), "-f", "delay.yaml",
                 env=dict(os.environ, SSL_CERT_FILE=str(cert))):
        deadline = time.monotonic() + 15
        selected = None
        while True:
            data = json.loads(run("curl", "-fsS", "--noproxy", "*", "--unix-socket", api,
                                  "--max-time", "3", "http://localhost/proxies"))["proxies"]
            group = data[selector["name"]]
            if selected is None:
                selected = group["now"]
                assert selected in names and set(group["all"]) == set(names)
            assert group["now"] == selected
            counts = {}
            for name in names:
                result = data[name]["extra"].get(selector["url"], {})
                counts[name] = sum(h["delay"] > 0 for h in result.get("history", []))
            if min(counts.values()) >= 2:
                print("Automatic delay checks:", counts)
                return
            if time.monotonic() > deadline:
                raise AssertionError(counts)
            time.sleep(0.25)


def test(root, target):
    state_file = root / "state.json"
    os.environ.update(ETXR_STATE=str(state_file), ETXR_RUNTIME=str(root),
                      ETXR_GENERATED=str(root / "generated"), ETXR_CONTROL_DIR=str(root / "control"),
                      ETXR_SUBSCRIPTIONS=str(root / "subs"), XRAY_BIN=XRAY)
    cert, key = root / "cert.pem", root / "key.pem"
    run("openssl", "req", "-x509", "-newkey", "rsa:2048",
        "-nodes", "-days", "1", "-subj", "/CN=probe.example", "-addext",
        "subjectAltName=DNS:probe.example", "-keyout", key, "-out", cert)
    run(EDGE, "init", "--role", "gateway", "--name", "test", "--domain", "probe.example",
        "--address", LOCAL, "--cert", cert, "--key", key, "--nginx-mode", "standalone")
    secret = 'a"b\\c#d'
    run(EDGE, "user", "add", "--name", "demo", "--password", secret, "--nodes", "*")
    run(EDGE, "route", "add", "--name", "plain", "--path", "/one", "--port", str(port()))
    fields = {}
    for line in run(XRAY, "vlessenc").splitlines():
        parts = line.split('"')
        if len(parts) >= 5:
            fields[parts[1]] = parts[3]
    run(EDGE, "route", "add", "--name", "encrypted", "--path", "/two", "--port", str(port()),
        "--profile", "vlessenc-vision", "--decryption", fields["decryption"],
        "--client-encryption", fields["encryption"])
    tls_port = port()
    keys = dict(line.split(": ", 1) for line in run(XRAY, "x25519").splitlines() if ": " in line)
    run(EDGE, "reality", "add", "--name", "reality", "--path", "/three",
        "--port", str(port()), "--listen-address", LOCAL, "--target", f"{LOCAL}:{tls_port}",
        "--server-names", "probe.example", "--short-ids", "0123456789abcdef",
        "--private-key", keys["PrivateKey"], "--public-key",
        next(value for key, value in keys.items() if key.startswith("Password")))
    state = json.loads(state_file.read_text())
    for route in state["xray"]["routes"]:
        route.update(direct=True, public_port=route["port"], security="tls",
                     certificate=str(cert), certificate_key=str(key))
    state["hysteria2"].update(enabled=True, listen=LOCAL, port=port(socket.SOCK_DGRAM),
                              obfs="salamander", obfs_password=secret, certificate=str(cert),
                              certificate_key=str(key), insecure=False)
    state["data_plane"]["xray_api_port"] = port()
    state["data_plane"]["hy2_bridge_port"] = port()
    state_file.write_text(json.dumps(state))
    run(EDGE, "render")
    generated = root / "generated"
    profile = next((generated / "subscriptions").glob("*.yaml"))
    config = yaml.safe_load(profile.read_text())
    plain, encrypted, reality, hy2 = config["proxies"]
    assert reality["reality-opts"]["short-id"] == "0123456789abcdef"
    assert reality["reality-opts"]["support-x25519mlkem768"] is True
    assert hy2["password"] == hy2["obfs-password"] == secret
    assert encrypted["flow"] == "xtls-rprx-vision" and encrypted["encryption"] == fields["encryption"]
    assert len(plain["fingerprint"]) == 64
    if os.environ.get("MIHOMO_FULL_CHECK"):
        run(MIHOMO, "-d", str(root), "-t", "-f", profile)
    server = json.loads((generated / "xray.json").read_text())
    server["outbounds"][0]["settings"]["firewall"] = [
        {"action": "allow", "ip": [LOCAL + "/32"], "port": str(target)}
    ]
    run("go", "-C", EDGE.parent, "build", "-o", root / "dataplane", "./cmd/etxr-dataplane")
    (root / "server.json").write_text(json.dumps(server))
    with contextlib.ExitStack() as stack:
        stack.enter_context(running(tls_port, "openssl", "s_server", "-accept", f"{LOCAL}:{tls_port}",
                                    "-cert", cert, "-key", key, "-www", "-alpn", "h2", "-quiet",
                                    "-tls1_3", "-groups", "X25519"))
        stack.enter_context(running(plain["port"], XRAY, "run", "-c", "server.json"))
        stack.enter_context(running(hy2["port"], SING_BOX, "run", "-c",
                                    generated / "sing-box.json", udp=True))
        for proxy in config["proxies"]:
            socks = port()
            client = {"socks-port": socks, "proxies": config["proxies"],
                      "rules": ["MATCH," + proxy["name"]]}
            (root / "client.yaml").write_text(json.dumps(client))
            run(MIHOMO, "-d", str(root), "-t", "-f", "client.yaml")
            # Only QUIC trusts the temporary CA. XHTTP has to verify the exported pin.
            trust = dict(os.environ, SSL_CERT_FILE=str(cert)) if proxy == hy2 else None
            with running(socks, MIHOMO, "-d", str(root), "-f", "client.yaml", env=trust):
                status = run("curl", "--noproxy", "", "--socks5-hostname", f"{LOCAL}:{socks}",
                             "-sS", "-o", "/dev/null", "-w", "%{http_code}", "--max-time", "10",
                             f"http://{LOCAL}:{target}/")
                assert status == "204", (proxy["name"], status)
                print(proxy["name"], status)
        check_auto_delay(root, config, target, cert)
        meter = [root / "dataplane", "meter", "--state", state_file, "--usage-file",
                 root / "usage.json", "--xray-bin", XRAY, "--once"]
        run(*meter)
        first = json.loads(Path("usage.json").read_text())["users"]["demo"]
        assert first["uplink"] > 0 and first["downlink"] > 0
        run(*meter)
        assert json.loads(Path("usage.json").read_text())["users"]["demo"] == first
    run(EDGE, "user", "nodes", "demo", "--nodes", "test/xhttp/encrypted")
    run(EDGE, "render")
    assert yaml.safe_load(profile.read_text())["proxies"] == [encrypted]
    run(EDGE, "user", "nodes", "demo", "--nodes", "")
    run(EDGE, "render")
    assert yaml.safe_load(profile.read_text()) == {"proxies": [], "rules": ["MATCH,REJECT"]}
    run(MIHOMO, "-d", str(root), "-t", "-f", profile)
    print("mihomo-test: PASS")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp, http.server.HTTPServer((LOCAL, 0), Probe) as httpd:
        threading.Thread(target=httpd.serve_forever, daemon=True).start()
        try:
            with contextlib.chdir(tmp):
                test(Path(tmp), httpd.server_port)
        finally:
            httpd.shutdown()
