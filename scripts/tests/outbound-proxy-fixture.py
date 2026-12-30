import base64
import hashlib
import ipaddress
import json
import secrets
import socket
import socketserver
import ssl
import struct
import subprocess
import sys
import threading
import time
from contextlib import closing
from pathlib import Path

binary = Path(sys.argv[1]).resolve()
root = binary.parent


def certificate():
    cert = root / "leaf.pem"
    key = root / "leaf-key.pem"
    try:
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                        "-subj", "/CN=proxy-dns.invalid", "-keyout", key, "-out", cert,
                        "-days", "1"], check=True, capture_output=True)
        pin = hashlib.sha256(ssl.PEM_cert_to_DER_cert(cert.read_text())).digest()
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(cert, key)
        return tls, pin
    finally:
        key.unlink(missing_ok=True)
        cert.unlink(missing_ok=True)


original, digest = certificate()
replacement, _ = certificate()
tls = original
secret = secrets.token_urlsafe()
seen = []
target_name = "proxy-dns.invalid"
target_ip = "2001:db8::21"
target_port = 5443

class Server(socketserver.ThreadingTCPServer):
    daemon_threads = True
    allow_reuse_address = True

class TLS(socketserver.BaseRequestHandler):
    def handle(self):
        try:
            with tls.wrap_socket(self.request, server_side=True) as endpoint:
                endpoint.recv(1)
        except (OSError, ssl.SSLError):
            pass

def running(handler, address=("127.0.0.1", 0)):
    server = Server(address, handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server

class Proxy(socketserver.StreamRequestHandler):
    def handle(self):
        self.request.settimeout(2)
        if self.rfile.peek(1)[:1] == b"\x05":
            greeting = self.rfile.read(2)
            modes = self.rfile.read(greeting[1])
            assert 2 in modes
            self.wfile.write(b"\x05\x02")
            version, size = self.rfile.read(2)
            identity = self.rfile.read(size)
            secret_len = self.rfile.read(1)[0]
            credential = self.rfile.read(secret_len)
            if version != 1 or identity != b"fixture" or credential != secret.encode():
                self.wfile.write(b"\x01\x01")
                return
            self.wfile.write(b"\x01\x00")
            version, command, _, address = self.rfile.read(4)
            assert version == 5 and command == 1
            if address == 3:
                destination = self.rfile.read(self.rfile.read(1)[0]).decode()
            elif address == 1:
                destination = str(ipaddress.IPv4Address(self.rfile.read(4)))
            elif address == 4:
                destination = str(ipaddress.IPv6Address(self.rfile.read(16)))
            else:
                raise AssertionError("unexpected SOCKS address type")
            port = struct.unpack("!H", self.rfile.read(2))[0]
            response = b"\x05\x00\x00\x01\x7f\x00\x00\x01\x00\x00"
        else:
            line = self.rfile.readline().decode().split()
            headers = {}
            while (header := self.rfile.readline().strip()):
                field, value = header.split(b":", 1)
                headers[field.lower()] = value.strip()
            expected = b"Basic " + base64.b64encode(("fixture:" + secret).encode())
            if headers.get(b"proxy-authorization") != expected:
                self.wfile.write(b'HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm="fixture"\r\nContent-Length: 0\r\n\r\n')
                return
            assert line[0] == "CONNECT"
            destination, port = line[1].rsplit(":", 1)
            destination, port = destination.strip("[]"), int(port)
            response = b"HTTP/1.1 200 Connection Established\r\n\r\n"
        if (destination, port) not in [(target_name, target_port), (target_ip, target_port)]:
            return
        seen.append((destination, port))
        with socket.create_connection(backend.server_address) as upstream:
            self.wfile.write(response[:3])
            time.sleep(0.02)
            self.wfile.write(response[3:])

            def forward():
                try:
                    while data := self.request.recv(65536):
                        upstream.sendall(data)
                except OSError:
                    pass
                finally:
                    try: upstream.shutdown(socket.SHUT_WR)
                    except OSError: pass
            threading.Thread(target=forward, daemon=True).start()
            try:
                while data := upstream.recv(65536):
                    self.request.sendall(data)
            except OSError:
                pass

def check(kind, host, expected, proxy_port, token=None, pin=digest, destination_port=target_port):
    data = dict(proxy=kind, port=proxy_port, username="fixture", password=token or secret,
                target=host, targetPort=destination_port, digest=base64.b64encode(pin).decode() if pin else None)
    result = subprocess.run([binary], input=json.dumps(data), text=True, capture_output=True, timeout=4, check=True)
    output = result.stdout.strip()
    assert output in expected, (kind, host, expected, output)

backend = running(TLS)
frontend = running(Proxy)
port = frontend.server_address[1]
for kind in ("connect", "socks5"):
    check(kind, target_name, {"ready"}, port)
    check(kind, target_ip, {"ready"}, port)
    tls = replacement
    check(kind, target_name, {"tls-failure"}, port)
    tls = original
    check(kind, target_name, {"auth407"} if kind == "connect" else {"socks-auth"}, port, token=secrets.token_urlsafe())
    check(kind, "127.0.0.1", {"failed", "unavailable"}, port)
    assert seen[-3:] == [(target_name, target_port), (target_ip, target_port), (target_name, target_port)]
    print(kind, "authenticated DNS, IPv6, wrong certificate, rejected authentication, target isolation")
frontend.shutdown()
frontend.server_close()
for kind in ("connect", "socks5"):
    check(kind, target_name, {"failed", "unavailable"}, port)
# A listening local target would succeed if the offline proxy were bypassed.
for local in ["127.0.0.1"] + sys.argv[2:]:
    with closing(socket.socket()) as trap:
        trap.bind((local, 0))
        trap.listen()
        for kind in ("connect", "socks5"):
            check(kind, local, {"failed", "unavailable"}, port, pin=None, destination_port=trap.getsockname()[1])
        trap.settimeout(0.1)
        try: trap.accept()
        except socket.timeout:
            pass
        else:
            raise AssertionError("required proxy bypassed the local trap")
with running(Proxy, ("127.0.0.1", port)):
    for kind in ("connect", "socks5"):
        check(kind, target_name, {"ready"}, port)
print("required proxy stayed closed during outage and recovered on retry")
