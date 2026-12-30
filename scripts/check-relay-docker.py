#!/usr/bin/env python3
"""Exercise Docker deployment with isolated volumes and temporary TLS credentials."""

import argparse
import base64
from contextlib import ExitStack
import hmac
import json
import os
from pathlib import Path
import secrets
import shutil
import socket
import ssl
import struct
import subprocess
import tempfile
import time


ROOT = Path(__file__).resolve().parents[1]
DEVICE = "672d6104-a890-4c4c-8862-c8f28f55953a"
VIEWER = "4e62e848-75ec-4179-9f6e-74615cd8183b"
ISSUER = "a" * 32
NODE = "rfixture"


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def receive(connection, count):
    data = bytearray()
    while len(data) < count:
        part = connection.recv(count - len(data))
        if not part:
            raise RuntimeError("Unexpected relay EOF")
        data.extend(part)
    return bytes(data)


def read_message(connection, operation):
    size = struct.unpack("!I", receive(connection, 4))[0]
    require(0 < size <= 8192, "Invalid relay frame size")
    message = json.loads(receive(connection, size))
    require(message.get("op") == operation, "Unexpected relay operation")
    return message


def b64u(value):
    return base64.urlsafe_b64encode(value).rstrip(b"=")


def generate_ticket_signer(directory, kid):
    private = directory / f"{kid}.pem"
    subprocess.run(["openssl", "genpkey", "-algorithm", "ED25519", "-out", str(private)], check=True,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    private.chmod(0o600)
    der = subprocess.check_output(["openssl", "pkey", "-in", str(private), "-pubout", "-outform", "DER"])
    require(len(der) == 44, "Invalid synthetic relay signing key")
    public = kid.encode() + b" " + b64u(der[-32:]) + b"\n"

    def sign(kind):
        claims = {"v": 1, "kid": kid, "iss": ISSUER, "k": kind, "node": NODE,
                  "dev": DEVICE if kind == "host" else VIEWER, "exp": int(time.time()) + 240, "kbps": 0}
        if kind == "viewer":
            claims["tgt"] = DEVICE
        payload = json.dumps(claims, separators=(",", ":")).encode()
        source = directory / f"{kid}.payload"
        source.write_bytes(b"QuietDesk relay ticket v1\n" + payload)
        signature = subprocess.check_output(
            ["openssl", "pkeyutl", "-sign", "-rawin", "-inkey", str(private), "-in", str(source)])
        return (b"QDT1." + b64u(payload) + b"." + b64u(signature)).decode()

    return public, sign


def relay_tls_context(certificate, automatic):
    if not automatic:
        return ssl.create_default_context(cafile=str(certificate)), None
    # The appliance's self-signed leaf has CA:FALSE. Verify its provisioned
    # endpoint identity once, then compare the actual DER before sending credentials.
    for condition in (["-checkip", "127.0.0.1"], ["-checkend", "0"]):
        subprocess.run(["openssl", "x509", "-in", str(certificate), "-noout", *condition], check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    context.check_hostname = False
    context.verify_mode = ssl.CERT_NONE
    return context, ssl.PEM_cert_to_DER_cert(certificate.read_text())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--self-signed", action="store_true")
    parser.add_argument("--image", help="pull and test an existing image with only deployment files, without Go sources")
    arguments = parser.parse_args()
    automatic = arguments.self_signed
    subprocess.run(["docker", "info"], check=True, stdout=subprocess.DEVNULL)
    (ROOT / "work").mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="relay-docker-checks-", dir=ROOT / "work") as temporary:
        directory = Path(temporary)
        deployment = ROOT / "relay"
        configuration = deployment / "compose.yaml"
        if arguments.image:
            deployment = directory / "deployment"
            deployment.mkdir()
            for filename in ["deploy.sh", "compose.image.yaml"]:
                shutil.copy2(ROOT / "relay" / filename, deployment / filename)
            configuration = deployment / "compose.image.yaml"
        certificate, key = directory / "fullchain.pem", directory / "privkey.pem"
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                        "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost",
                        "-keyout", str(key), "-out", str(certificate)],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        key.chmod(0o600)
        with socket.socket() as candidate, socket.socket(type=socket.SOCK_DGRAM) as udp:
            candidate.bind(("127.0.0.1", 0))
            port = candidate.getsockname()[1]
            udp.bind(("127.0.0.1", port))
            with socket.socket(type=socket.SOCK_DGRAM) as auxiliary:
                auxiliary.bind(("127.0.0.1", port + 1))
        project = "qdr-check-" + secrets.token_hex(6)
        environment = {**os.environ, "COMPOSE_PROJECT_NAME": project, "QUIETDESK_RELAY_PORT": str(port), "QUIETDESK_RELAY_PROBE_PORT": str(port+1),
                       "QUIETDESK_RELAY_IMAGE": arguments.image or project + ":test"}

        def compose(*arguments, **options):
            return subprocess.run(["docker", "compose", "-f", str(configuration), *arguments],
                                  env=environment, check=True, text=True, capture_output=True, timeout=180, **options).stdout

        def deploy(success=True, ip="127.0.0.1", ticket_options=()):
            arguments = ["--ip", ip] if automatic else [str(certificate), str(key)]
            result = subprocess.run(["sh", str(deployment / "deploy.sh"), *ticket_options, *arguments],
                                    env=environment, text=True, capture_output=True, timeout=600)
            if (result.returncode == 0) != success:
                raise RuntimeError("Unexpected deployment result:\n" + result.stdout[-4000:] + result.stderr[-4000:])

        try:
            if arguments.image:
                require({path.name for path in deployment.iterdir()} == {"deploy.sh", "compose.image.yaml"}, "Image fixture contains application sources")
                services = json.loads(compose("--profile", "tools", "config", "--format", "json"))["services"]
                require(all("build" not in service for service in services.values()), "Image deployment can build local sources")
            deploy()
            if automatic:
                certificate.write_text(compose("exec", "-T", "relay", "openssl", "x509", "-in", "/etc/quietdesk-relay/fullchain.pem", "-outform", "PEM"))
            original_certificate = certificate.read_bytes()
            require(compose("exec", "-T", "relay", "id", "-u").strip() == "65532", "Relay runs as root")
            access = compose("exec", "-T", "relay", "cat", "/var/lib/quietdesk-relay/access.key").strip()
            require(len(bytes.fromhex(access)) == 32, "Invalid generated access key")
            require(compose("exec", "-T", "relay", "stat", "-c", "%a:%u:%h", "/var/lib/quietdesk-relay/access.key").strip()
                    == "600:65532:1", "Access key permissions or ownership are unsafe")
            require(compose("exec", "-T", "relay", "stat", "-c", "%a:%u", "/var/lib/quietdesk-relay").strip()
                    == "700:65532", "State directory permissions or ownership are unsafe")
            container = compose("ps", "-q", "relay").strip()
            inspect = json.loads(subprocess.check_output(["docker", "inspect", container], text=True))[0]
            require(inspect["HostConfig"]["ReadonlyRootfs"], "Root filesystem is writable")
            bindings = inspect["HostConfig"]["PortBindings"]
            require(set(bindings) == {"7443/tcp", "7443/udp", "7444/udp"}, "Unexpected published ports")
            require(bindings["7444/udp"][0]["HostPort"] == str(port + 1), "Wrong auxiliary UDP port")
            context, expected_leaf = relay_tls_context(certificate, automatic)
            owner = base64.b64encode(secrets.token_bytes(32)).decode()

            def connect(stack, operation, *, with_access=True, **fields):
                raw = stack.enter_context(socket.create_connection(("127.0.0.1", port), timeout=5))
                connection = stack.enter_context(context.wrap_socket(raw, server_hostname="127.0.0.1" if automatic else "localhost"))
                if expected_leaf is not None:
                    require(hmac.compare_digest(connection.getpeercert(binary_form=True), expected_leaf),
                            "Relay did not present the provisioned TLS leaf")
                message = {"version": 1, "op": operation, "deviceID": DEVICE}
                if with_access:
                    message["accessKey"] = base64.b64encode(bytes.fromhex(access)).decode()
                data = json.dumps({**message, **fields}).encode()
                connection.sendall(struct.pack("!I", len(data)) + data)
                return connection

            with ExitStack() as stack:
                wrong = connect(stack, "connect", accessKey=base64.b64encode(secrets.token_bytes(32)).decode())
                require(read_message(wrong, "error").get("error") == "unauthorized", "Bad credentials accepted")
                host = connect(stack, "register", ownerKey=owner)
                registration = read_message(host, "registered")["registration"]
                viewer = connect(stack, "connect")
                circuit = read_message(host, "incoming")["circuitID"]
                accepted = connect(stack, "accept", circuitID=circuit, registration=registration)
                read_message(viewer, "ready")
                read_message(accepted, "ready")
                for sender, receiver in [(viewer, accepted), (accepted, viewer)]:
                    payload = secrets.token_bytes(4096)
                    sender.sendall(payload)
                    require(receive(receiver, len(payload)) == payload, "Reliable forwarding changed bytes")

                lease = connect(stack, "datagram")
                host_route = read_message(host, "incomingDatagram")
                host_udp = stack.enter_context(socket.socket(type=socket.SOCK_DGRAM))
                viewer_udp = stack.enter_context(socket.socket(type=socket.SOCK_DGRAM))
                for connection in [host_udp, viewer_udp]:
                    connection.settimeout(5)
                    connection.connect(("127.0.0.1", port))

                def packet(route, side, sequence, payload=b""):
                    data = struct.pack("!4sBBQ16sH", b"QDR1", side, 0, sequence,
                                       base64.b64decode(route["datagramID"]), len(payload)) + payload
                    return data + hmac.digest(base64.b64decode(route["datagramKey"]), data, "sha256")

                host_udp.send(packet(host_route, 1, 1))
                viewer_route = read_message(lease, "datagramReady")
                viewer_udp.send(packet(viewer_route, 0, 1))
                # Forward viewer -> host first, so the viewer endpoint is known before the reverse path.
                for sender, receiver, route, destination, side in [
                    (viewer_udp, host_udp, viewer_route, host_route, 0),
                    (host_udp, viewer_udp, host_route, viewer_route, 1),
                ]:
                    payload = secrets.token_bytes(512)
                    sender.send(packet(route, side, 2, payload))
                    forwarded = receiver.recv(2048)
                    require(forwarded[5] == 1 and forwarded[32:-32] == payload, "UDP forwarding failed")
                    require(hmac.compare_digest(forwarded[-32:], hmac.digest(base64.b64decode(destination["datagramKey"]),
                                                                            forwarded[:-32], "sha256")),
                            "Forwarded UDP authentication failed")

            state = compose("exec", "-T", "relay", "cat", "/var/lib/quietdesk-relay/devices.json")
            deploy()
            exported = compose("exec", "-T", "relay", "openssl", "x509", "-in", "/etc/quietdesk-relay/fullchain.pem", "-outform", "PEM")
            require(exported.encode() == original_certificate, "Redeployment replaced the node certificate")
            if automatic:
                deploy(success=False, ip="127.0.0.2")
            require(compose("exec", "-T", "relay", "cat", "/var/lib/quietdesk-relay/access.key").strip() == access,
                    "Redeployment replaced the access key")
            require(compose("exec", "-T", "relay", "cat", "/var/lib/quietdesk-relay/devices.json") == state,
                    "Redeployment changed device ownership")
            with ExitStack() as stack:
                wrong = connect(stack, "register", ownerKey=base64.b64encode(secrets.token_bytes(32)).decode())
                require(read_message(wrong, "error").get("error") == "owner_mismatch", "Device identity was lost")
                read_message(connect(stack, "register", ownerKey=owner), "registered")
            installed = compose("exec", "-T", "relay", "sha256sum", "/etc/quietdesk-relay/privkey.pem")
            replacement = directory / "mismatched.pem"
            subprocess.run(["openssl", "genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", str(replacement)],
                           check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            result = subprocess.run(["sh", str(deployment / "deploy.sh"), str(certificate), str(replacement)],
                                    env=environment, text=True, capture_output=True, timeout=180)
            require(result.returncode != 0, "Invalid certificate deployment succeeded")
            require(compose("exec", "-T", "relay", "sha256sum", "/etc/quietdesk-relay/privkey.pem") == installed,
                    "Invalid certificate deployment replaced the installed private key")
            json.loads(compose("exec", "-T", "relay", "wget", "-qO-", "http://127.0.0.1:9091/healthz"))

            old_public, old_sign = generate_ticket_signer(directory, "oldkey")
            new_public, new_sign = generate_ticket_signer(directory, "newkey")
            key_file = directory / "ticket-public-keys.txt"
            ticket_opts = ("--ticket-key-file", str(key_file), "--ticket-issuer", ISSUER, "--node-id", NODE)
            key_file.write_bytes(old_public)
            deploy(ticket_options=ticket_opts)
            with ExitStack() as stack:
                read_message(connect(stack, "info"), "nodeInfo")
                host = connect(stack, "register", with_access=False, ticket=old_sign("host"), ownerKey=owner)
                registered = read_message(host, "registered")
                require("ticket" in registered["capabilities"], "Ticket registration omitted authentication capability")
                viewer = connect(stack, "connect", with_access=False, ticket=old_sign("viewer"))
                circuit = read_message(host, "incoming")["circuitID"]
                accepted = connect(stack, "accept", with_access=False, ticket=old_sign("host"),
                                   circuitID=circuit, registration=registered["registration"])
                read_message(viewer, "ready")
                read_message(accepted, "ready")
                viewer.sendall(b"synthetic ticket circuit")
                require(receive(accepted, len(b"synthetic ticket circuit")) == b"synthetic ticket circuit",
                        "Ticket circuit did not forward the original data")

            key_file.write_bytes(old_public + new_public)
            deploy(ticket_options=(*ticket_opts, "--no-access-key"))
            compose("exec", "-T", "relay", "sh", "-c", "test ! -e /var/lib/quietdesk-relay/access.key")
            require(compose("exec", "-T", "relay", "cat", "/var/lib/quietdesk-relay/access.key.disabled").strip() == access,
                    "Ticket-only transition replaced the legacy access key")
            require(compose("exec", "-T", "relay", "cat", "/var/lib/quietdesk-relay/devices.json") == state,
                    "Ticket-only transition changed the legacy registry")
            with ExitStack() as stack:
                require(read_message(connect(stack, "info"), "error").get("error") == "unauthorized",
                        "Ticket-only node accepted the former access key")
                for sign in (old_sign, new_sign):
                    read_message(connect(stack, "info", with_access=False, ticket=sign("viewer")), "nodeInfo")

            key_file.write_bytes(new_public)
            deploy(ticket_options=ticket_opts)
            with ExitStack() as stack:
                require(read_message(connect(stack, "info", with_access=False, ticket=old_sign("viewer")), "error").get("error") == "unauthorized",
                        "Retired signing key remained authorized")
                read_message(connect(stack, "info", with_access=False, ticket=new_sign("viewer")), "nodeInfo")
                require(read_message(connect(stack, "info"), "error").get("error") == "unauthorized",
                        "Rotation re-enabled access key authentication")
            current = compose("ps", "-q", "relay")
            key_file.write_bytes(b"invalid ticket material\n")
            deploy(success=False, ticket_options=ticket_opts)
            require(compose("ps", "-q", "relay") == current, "Invalid key file replaced the running node")
            with ExitStack() as stack:
                read_message(connect(stack, "info", with_access=False, ticket=new_sign("viewer")), "nodeInfo")
            print("Docker checks passed: legacy TLS/TCP/UDP, dual authentication, ticket-only deployment and key rotation.")
        finally:
            # Only this randomly named fixture project may have its volumes removed.
            compose("--profile", "tools", "down", "--volumes", "--remove-orphans")
            if not arguments.image:
                subprocess.run(["docker", "image", "rm", project + ":test"], check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


if __name__ == "__main__":
    main()
