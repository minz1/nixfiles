ORIGIN = "/minz1/nixfiles.git"
WORK = "/root/nixfiles"
TAGS = "broker-release"
API = "https://minz-broker-0.internal:8443/v1"


def api(identity: str, arguments: str) -> tuple[int, str]:
    cert = f"{LAB['fixtures']}/{identity}"
    shown = stub.succeed(
        f"curl -sS --max-time 90 --cacert {LAB['fixtures']}/root.crt --interface {LAB['desktop']}"
        f" --cert {cert}.crt --key {cert}.key -H 'Content-Type: application/json'"
        f" -w '\\n%{{http_code}}' {arguments}"
    )
    body, status = shown.rsplit("\n", 1)
    print(f"{identity} {arguments}: {status} {body}")
    return int(status), body


def ask_deploy(host: str, digest: str) -> tuple[int, str]:
    asked = {
        "action": "deploy.activate",
        "reason": "lab: deploy a release",
        "params": {"host": host, "manifest_sha256": digest},
    }
    return api("agent", f"-d {shlex.quote(json.dumps(asked))} {API}/requests")


def git(arguments: str) -> str:
    return str(stub.succeed(f"git -C {WORK} {arguments}")).strip()


def create_repository() -> None:
    stub.succeed(
        f"git init --quiet --bare --initial-branch=main {ORIGIN}",
        f"chown -R git:git {ORIGIN}",
        f"git init --quiet --initial-branch=main {WORK}",
    )
    git("config user.name lab")
    git("config user.email lab@lab.invalid")
    git("config core.sshCommand 'ssh -i /root/keys/ssh-client -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new'")
    git(f"remote add origin ssh://git@git.minz1.com{ORIGIN}")


def write(name: str, text: str) -> None:
    stub.succeed(f"mkdir -p $(dirname {WORK}/{name})", f"printf %s {shlex.quote(text)} > {WORK}/{name}")


def commit(subject: str) -> str:
    git("add --all")
    git(f"commit --quiet -m {shlex.quote(subject)}")
    return git("rev-parse HEAD")


def push(refs: str) -> None:
    git(f"push --quiet {refs}")


def sign_tag(seq: int, target: str, hosts: list[str], key: str = "ssh-release") -> str:
    said = {"seq": seq, "commit": target, "hosts": hosts, "allow_older": False}
    message = json.dumps(said, sort_keys=True, separators=(",", ":"))
    git(
        f"-c gpg.format=ssh -c user.signingKey=/root/keys/{key} tag --force --sign --cleanup=verbatim --file=-"
        f" {TAGS}/{seq} {target} <<< {shlex.quote(message)}"
    )
    return git(f"rev-parse refs/tags/{TAGS}/{seq}")
