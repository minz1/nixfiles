import base64
import datetime
import http.client
import json
import os
import pathlib
import signal
import socket
import ssl
import subprocess
import sys
import tempfile
import time
import uuid

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, ed25519, utils
from cryptography.hazmat.primitives.serialization import ssh

ISSUER = "broker-ssh"
CHAIN = "c" * 64
DIGEST = "d" * 64
VERSION = "27.05.20261216.23bf328"
HASH = "0123456789abcdfghijklmnpqrsvwxyz"
SYSTEMS = {
    "minz-media-0": f"/nix/store/{HASH}-nixos-system-minz-media-0-lxc-{VERSION}",
    "minz-obs-0": f"/nix/store/{HASH}-nixos-system-minz-obs-0-{VERSION}",
    "minz-vultr-nix-0": f"/nix/store/{HASH}-nixos-system-minz-vultr-nix-0-{VERSION}",
}


def b64(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def request_id():
    alphabet = "0123456789abcdefghjkmnpqrstvwxyz"
    return "req_" + "".join(alphabet[b % 32] for b in os.urandom(26))


def pem(key):
    return key.private_bytes(
        serialization.Encoding.PEM,
        serialization.PrivateFormat.PKCS8,
        serialization.NoEncryption(),
    )


def certificate(name, public, issuer, signer, path_length):
    now = datetime.datetime.now(datetime.timezone.utc)
    subject = x509.Name([x509.NameAttribute(x509.NameOID.COMMON_NAME, name)])
    usage = {
        "digital_signature": False,
        "content_commitment": False,
        "key_encipherment": False,
        "data_encipherment": False,
        "key_agreement": False,
        "key_cert_sign": True,
        "crl_sign": True,
        "encipher_only": False,
        "decipher_only": False,
    }
    return (
        x509.CertificateBuilder()
        .subject_name(subject)
        .issuer_name(issuer or subject)
        .public_key(public)
        .serial_number(x509.random_serial_number())
        .not_valid_before(now - datetime.timedelta(hours=1))
        .not_valid_after(now + datetime.timedelta(days=1))
        .add_extension(x509.BasicConstraints(ca=True, path_length=path_length), True)
        .add_extension(x509.KeyUsage(**usage), True)
        .add_extension(x509.SubjectKeyIdentifier.from_public_key(public), False)
        .add_extension(
            x509.AuthorityKeyIdentifier.from_issuer_public_key(signer.public_key()), False
        )
        .sign(signer, hashes.SHA256())
    )


class Authority:
    def __init__(self, directory, settings, template):
        self.directory = directory
        self.key = ec.generate_private_key(ec.SECP256R1())
        self.dns = settings["dnsNames"][-1]
        root_key = ec.generate_private_key(ec.SECP256R1())
        middle_key = ec.generate_private_key(ec.SECP256R1())
        root = certificate("root", root_key.public_key(), None, root_key, 1)
        middle = certificate("middle", middle_key.public_key(), root.subject, root_key, 0)
        user_ca = ed25519.Ed25519PrivateKey.generate()
        self.user_ca = user_ca.public_key().public_bytes_raw()
        openssh = user_ca.private_bytes(
            serialization.Encoding.PEM,
            serialization.PrivateFormat.OpenSSH,
            serialization.NoEncryption(),
        )
        files = {
            "root.crt": root.public_bytes(serialization.Encoding.PEM),
            "middle.crt": middle.public_bytes(serialization.Encoding.PEM),
            "middle.key": pem(middle_key),
            "user_ca": openssh,
            "broker-ssh.tpl": template.encode(),
        }
        for name, data in files.items():
            (directory / name).write_bytes(data)
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            self.port = probe.getsockname()[1]
        point = self.key.public_key().public_numbers()
        settings = json.loads(json.dumps(settings))
        settings |= {
            "address": f"127.0.0.1:{self.port}",
            "root": str(directory / "root.crt"),
            "crt": str(directory / "middle.crt"),
            "key": str(directory / "middle.key"),
        }
        settings["db"]["dataSource"] = str(directory / "db")
        settings["ssh"]["userKey"] = str(directory / "user_ca")
        (provisioner,) = [
            p for p in settings["authority"]["provisioners"] if p["name"] == ISSUER
        ]
        provisioner["key"] |= {
            "x": b64(point.x.to_bytes(32)),
            "y": b64(point.y.to_bytes(32)),
        }
        provisioner["options"]["ssh"]["templateFile"] = str(directory / "broker-ssh.tpl")
        self.kid = provisioner["key"]["kid"]
        (directory / "ca.json").write_text(json.dumps(settings))
        self.log = directory / "log"
        self.process = subprocess.Popen(
            ["step-ca", str(directory / "ca.json")],
            stdout=self.log.open("wb"),
            stderr=subprocess.STDOUT,
            env=os.environ | {"HOME": str(directory), "STEPPATH": str(directory)},
        )
        self.wait()

    def wait(self):
        for _ in range(300):
            if self.process.poll() is not None:
                break
            try:
                if self.call("GET", "/health")[0] == 200:
                    return
            except ConnectionRefusedError:
                time.sleep(0.1)
        raise SystemExit("step-ca didn't start:\n" + self.log.read_text())

    def call(self, method, path, body=None):
        context = ssl.create_default_context(cafile=self.directory / "root.crt")
        context.check_hostname = False
        connection = http.client.HTTPSConnection(
            "127.0.0.1", self.port, context=context, timeout=30
        )
        try:
            connection.request(method, path, json.dumps(body) if body else None)
            response = connection.getresponse()
            return response.status, json.loads(response.read())
        finally:
            connection.close()

    def token(self, path, claims):
        now = int(time.time())
        payload = {
            "iss": ISSUER,
            "aud": f"https://{self.dns}/1.0{path}",
            "iat": now,
            "nbf": now - 5,
            "exp": now + 60,
            "jti": uuid.uuid4().hex,
        } | claims
        header = {"alg": "ES256", "kid": self.kid, "typ": "JWT"}
        signed = ".".join(b64(json.dumps(part).encode()) for part in (header, payload))
        der = self.key.sign(signed.encode(), ec.ECDSA(hashes.SHA256()))
        r, s = utils.decode_dss_signature(der)
        return f"{signed}.{b64(r.to_bytes(32) + s.to_bytes(32))}"

    def reason(self, offset):
        for _ in range(50):
            lines = self.log.read_bytes()[offset:].decode().splitlines()
            entries = [json.loads(line) for line in lines if line.startswith("{")]
            errors = [str(e["error"]) for e in entries if "error" in e]
            if errors:
                return errors[-1]
            time.sleep(0.05)
        return ""


class Suite:
    def __init__(self, authority, allow_ops, allow_activate):
        self.ca = authority
        self.allow_ops = allow_ops
        self.allow_activate = allow_activate
        self.rows = 0
        self.problems = []
        self.minted = []
        self.revoked = 0

    def claims(self, profile, host, command, broker=None, options=None, subject=None):
        request = request_id()
        body = {
            "sub": subject or request,
            "broker": {
                "request": request,
                "chain": CHAIN,
                "profile": profile,
                "host": host,
                "command": command,
            }
            | (broker or {}),
            "step": {
                "ssh": {
                    "certType": "user",
                    "keyID": request,
                    "principals": [f"broker-{profile}-{host}"],
                    "validBefore": "5m",
                }
                | (options or {})
            },
        }
        for part in (body["broker"], body["step"]["ssh"]):
            for name in [n for n, value in part.items() if value is None]:
                del part[name]
        return request, body

    def sign(self, token, extra=None):
        public = ed25519.Ed25519PrivateKey.generate().public_key()
        wire = public.public_bytes(
            serialization.Encoding.OpenSSH, serialization.PublicFormat.OpenSSH
        ).split()[1]
        body = {"publicKey": wire.decode(), "ott": token} | (extra or {})
        offset = self.ca.log.stat().st_size
        status, answer = self.ca.call("POST", "/1.0/ssh/sign", body)
        if status == 201:
            return answer["crt"], ""
        return None, self.ca.reason(offset) or f"status {status}: {answer}"

    def expect(self, name, said, want):
        self.rows += 1
        if want not in said:
            self.problems.append(f"{name}: got {said!r}, want {want!r}")

    def refused(self, name, claims, want, extra=None):
        crt, reason = self.sign(self.ca.token("/ssh/sign", claims[1]), extra)
        self.expect(name, "issued" if crt else reason, want)

    def issued(self, name, profile, host, command, extra=None):
        self.rows += 1
        request, body = self.claims(profile, host, command)
        token = self.ca.token("/ssh/sign", body)
        crt, reason = self.sign(token, extra)
        if not crt:
            self.problems.append(f"{name}: refused with {reason!r}")
            return
        cert = ssh.load_ssh_public_identity(
            b"ssh-ed25519-cert-v01@openssh.com " + crt.encode()
        )
        cert.verify_cert_signature()
        routed = host.startswith("minz-vultr-")
        got = {
            "ca": cert.signature_key().public_bytes_raw(),
            "type": cert.type,
            "id": cert.key_id,
            "principals": cert.valid_principals,
            "critical": cert.critical_options,
            "extensions": cert.extensions,
        }
        want = {
            "ca": self.ca.user_ca,
            "type": ssh.SSHCertificateType.USER,
            "id": request.encode(),
            "principals": [f"broker-{profile}-{host}".encode()],
            "critical": {
                b"force-command": f"broker-gate {request} {command}".encode(),
                b"source-address": b"10.8.0.5/32" if routed else b"10.10.0.16/32",
            },
            "extensions": {},
        }
        if got != want:
            self.problems.append(f"{name}: got {got}, want {want}")
        lifetime = cert.valid_before - cert.valid_after
        if not 359 <= lifetime <= 360:
            self.problems.append(f"{name}: lasts {lifetime} seconds, want 359 or 360")
        if abs(cert.valid_before - time.time() - 300) > 30:
            self.problems.append(f"{name}: doesn't end in 5 minutes")
        self.minted.append({"request_id": request, "serial": str(cert.serial)})
        self.expect(f"{name}, the same token again", self.sign(token)[1], "already used")

    def either(self, allowed, reason, name, profile, host, command):
        if allowed:
            self.issued(name, profile, host, command)
        else:
            self.refused(name, self.claims(profile, host, command), reason)

    def commands(self):
        for host, system in SYSTEMS.items():
            self.issued(f"status of {host}", "deploy", host, "status")
            activate = f"activate {system} {system} {DIGEST}"
            for command in (activate, "confirm"):
                self.either(
                    self.allow_activate, "bad deploy command", command, "deploy", host, command
                )
            for command in ("unit-start a.service", "unit-restart restic-x@y.service"):
                self.either(
                    self.allow_ops,
                    "bad ops command" if self.allow_ops else "unknown profile",
                    command,
                    "ops",
                    host,
                    command,
                )
        host, system = "minz-obs-0", SYSTEMS["minz-obs-0"]
        other = SYSTEMS["minz-vultr-nix-0"]
        container = system.replace(host, f"{host}-lxc")
        activate = f"activate {system} {system} {DIGEST}"
        for command in (
            f"activate {container} {container} {DIGEST}",
            f"activate {system} {container} {DIGEST}",
            f"activate {system} {DIGEST}",
            f"activate {system} {system}",
            f"activate {other} {system} {DIGEST}",
            f"activate {system} {other} {DIGEST}",
            f"activate {system} {system} {DIGEST}\n",
            f"activate {system}/../x {system} {DIGEST}",
            f" {activate}",
            "unit-start a.service",
            "status; id",
            "status\n",
            "status\nid",
            "status ",
            "",
            "confirm x",
        ):
            self.refused(
                f"deploy {command!r}", self.claims("deploy", host, command), "bad deploy command"
            )
        for command in (
            activate,
            "status",
            "confirm",
            "unit-stop a.service",
            "unit-start -a.service",
            "unit-start a.service b.service",
            "unit-start a.service\n",
            "unit-start a.socket",
            "unit-start a.service;id",
        ):
            self.refused(
                f"ops {command!r}",
                self.claims("ops", host, command),
                "bad ops command" if self.allow_ops else "unknown profile",
            )

    def tokens(self):
        host = "minz-obs-0"

        def status(broker=None, options=None, subject=None):
            return self.claims("deploy", host, "status", broker, options, subject)

        def named(name):
            return {"principals": name}

        good = f"broker-deploy-{host}"
        for name, claims, want in (
            ("another subject", status(subject=request_id()), "key id is not the request id"),
            (
                "another key ID",
                status(options={"keyID": request_id()}),
                "key id is not the request id",
            ),
            ("15 minutes", status(options={"validBefore": "15m"}), "validity must be 5m"),
            ("60 minutes", status(options={"validBefore": "60m"}), "validity must be 5m"),
            ("300 seconds", status(options={"validBefore": "300s"}), "validity must be 5m"),
            ("no validBefore", status(options={"validBefore": None}), "validity must be 5m"),
            ("a validAfter", status(options={"validAfter": "1m"}), "validAfter not allowed"),
            ("a host certificate", status(options={"certType": "host"}), "user certificates only"),
            (
                "another host's principal",
                status(options=named(["broker-deploy-minz-media-0"])),
                "principal mismatch",
            ),
            (
                "the other profile's principal",
                status(options=named([f"broker-ops-{host}"])),
                "principal mismatch",
            ),
            ("the owner's principal", status(options=named(["minz1"])), "principal mismatch"),
            ("root", status(options=named(["root"])), "principal mismatch"),
            (
                "two principals",
                status(options=named([good, "minz1"])),
                "exactly one principal",
            ),
            ("no principal", status(options=named(None)), "principal mismatch"),
            ("no chain", status(broker={"chain": None}), "expected string"),
            ("a short chain", status(broker={"chain": "c" * 63}), "bad chain head"),
            ("a request that isn't one", status(broker={"request": "own_1"}), "bad request id"),
            ("no request", status(broker={"request": None}), "expected string"),
            ("an unknown profile", self.claims("admin", host, "status"), "unknown profile"),
            (
                "a control-plane host",
                self.claims("deploy", "minz-pki-0", "status"),
                "host not brokered",
            ),
            ("the broker", self.claims("deploy", "minz-broker-0", "status"), "host not brokered"),
            ("an unknown host", self.claims("deploy", "x", "status"), "host not brokered"),
        ):
            self.refused(name, claims, want)
        for part, want in (("broker", "expected string"), ("step", "must be an SSH provisioning token")):
            _, body = status()
            del body[part]
            self.refused(f"no {part} claims", (None, body), want)
        for extra in ({"validBefore": "15m"}, {"principals": ["minz1"]}, {"certType": "host"}):
            self.refused(f"a request for {extra}", status(), "does not match", extra)

        _, body = status()
        forged = self.ca.token("/ssh/sign", body).rsplit(".", 1)[0]
        self.expect("a broken signature", self.sign(f"{forged}.{b64(bytes(64))}")[1], "error in cryptographic primitive")

    def other_calls(self):
        key = ec.generate_private_key(ec.SECP256R1())
        name = "minz-vultr-nix-1.internal"
        csr = (
            x509.CertificateSigningRequestBuilder()
            .subject_name(x509.Name([x509.NameAttribute(x509.NameOID.COMMON_NAME, name)]))
            .add_extension(x509.SubjectAlternativeName([x509.DNSName(name)]), False)
            .sign(key, hashes.SHA256())
            .public_bytes(serialization.Encoding.PEM)
            .decode()
        )
        _, plain = self.claims("deploy", "minz-obs-0", "status")
        cert, _ = self.sign(self.ca.token("/ssh/sign", plain))
        self.minted.append(
            {
                "request_id": plain["sub"],
                "serial": str(
                    ssh.load_ssh_public_identity(
                        b"ssh-ed25519-cert-v01@openssh.com " + cert.encode()
                    ).serial
                ),
            }
        )
        for path, body, claims, want in (
            ("/sign", {"csr": csr}, {"sub": name, "sans": [name]}, "x509 disabled"),
            ("/ssh/renew", {}, {"sub": "1", "sshpop": cert}, "not implemented"),
            ("/ssh/rekey", {"publicKey": cert}, {"sub": "1"}, "not implemented"),
        ):
            offset = self.ca.log.stat().st_size
            token = self.ca.token(path, claims)
            status, answer = self.ca.call("POST", f"/1.0{path}", body | {"ott": token})
            self.expect(path, "issued" if status < 300 else self.ca.reason(offset), want)
        for path in ("/revoke", "/ssh/revoke"):
            token = self.ca.token(path, {"sub": "123456789"})
            body = {"serial": "123456789", "ott": token, "passive": True}
            status, answer = self.ca.call("POST", f"/1.0{path}", body)
            self.revoked += status == 200
            self.expect(path, f"{status} {answer}", "200 {'status': 'ok'}")

    def evidence(self):
        directory = self.ca.directory
        lines = self.ca.log.read_text().splitlines()
        records = [
            json.dumps(
                {
                    "__CURSOR": f"c{number}",
                    "__REALTIME_TIMESTAMP": "1798000000000000",
                    "_STREAM_ID": "s",
                    "MESSAGE": line,
                }
            )
            for number, line in enumerate(lines)
        ]
        (directory / "journal").write_text("\n".join(records) + "\n")
        reader = directory / "journalctl"
        reader.write_text(
            f"#!{sys.executable}\nimport sys, time\n"
            f"sys.stdout.write(open({str(directory / 'journal')!r}).read())\n"
            "sys.stdout.flush()\ntime.sleep(600)\n"
        )
        reader.chmod(0o755)
        state, runtime = directory / "state", directory / "runtime"
        state.mkdir()
        runtime.mkdir()
        service = subprocess.Popen(
            ["broker-evidence", "--journalctl", str(reader)],
            env=os.environ
            | {"STATE_DIRECTORY": str(state), "RUNTIME_DIRECTORY": str(runtime)},
            stdout=subprocess.DEVNULL,
            start_new_session=True,
        )
        log, entries = state / "log.jsonl", []
        for _ in range(200):
            entries = log.read_text().splitlines() if log.exists() else []
            if len(entries) >= len(self.minted) + self.revoked:
                break
            time.sleep(0.05)
        time.sleep(0.5)
        os.killpg(service.pid, signal.SIGKILL)
        service.wait()
        entries = [json.loads(line) for line in log.read_text().splitlines()]
        kinds = [e["kind"] for e in entries]
        self.rows += 1
        if (kinds.count("mint"), kinds.count("revoke")) != (len(self.minted), self.revoked):
            self.problems.append(f"the evidence holds {kinds}, not {len(self.minted)} mints")
        head = json.loads((runtime / "head.json").read_text())
        got = [{name: e[name] for name in ("request_id", "serial")} for e in head]
        if got != self.minted[::-1][:32] or any(e["chain"] != CHAIN for e in head):
            self.problems.append(f"head.json is {head}, want {self.minted[::-1]}")

    def run(self):
        self.commands()
        self.tokens()
        self.other_calls()
        self.evidence()


def main():
    given = json.loads(pathlib.Path(sys.argv[1]).read_text())
    with tempfile.TemporaryDirectory() as directory:
        authority = Authority(pathlib.Path(directory), given["settings"], given["template"])
        try:
            suite = Suite(authority, given["allowOps"], given["allowActivate"])
            suite.run()
        finally:
            authority.process.terminate()
            authority.process.wait()
    for problem in suite.problems:
        print(problem, file=sys.stderr)
    print(f"{suite.rows} rows, {len(suite.problems)} problems")
    sys.exit(bool(suite.problems))


main()
