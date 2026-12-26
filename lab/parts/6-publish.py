import itertools

nodes = [minz_attic_0, minz_broker_0, minz_pki_0, minz_unifi_0, stub]
attic = minz_attic_0
broker = minz_broker_0
pki = minz_pki_0
target = minz_unifi_0
HOST = "minz-unifi-0"
SYSTEM = LAB["system"]
STATE = "/var/lib/closure-publisher"
STORE = f"{STATE}/nix"
CACHE = "https://minz-attic-0.internal"
PHONE = f"--source {LAB['phone']}"
UI = "https://broker.minz1.com"
NIX = "nix --extra-experimental-features 'nix-command flakes'"
UNIT = "closure-publisher.service"
AS_PUBLISHER = (
    f"setpriv --reuid=904 --regid=904 --clear-groups env HOME={STATE}/home XDG_CONFIG_HOME={STATE}/config"
    f" NIX_REMOTE='local?root={STORE}'"
)
sessions = itertools.count()


def fetch_certificate(node: Any) -> None:
    unit = f"acme-order-renew-{node.name.replace('_', '-')}.internal.service"
    node.wait_until_succeeds(f"systemctl reset-failed {unit}; systemctl start {unit}", timeout=WAIT)


def read_target(after: str = "") -> None:
    def read(_last: bool) -> bool:
        return any(event["host"] == HOST for event in events(broker, "target_read", after))

    with broker.nested(f"waiting for the broker to read {HOST}"):
        retry(read, timeout=WAIT)


def publish() -> tuple[bool, list[dict[str, Any]]]:
    cursor = log_end(stub)
    code, _ = stub.execute(f"systemctl start {UNIT}", timeout=900)
    shown = stub.succeed("journalctl --sync", f"journalctl -u {UNIT} -o cat --after-cursor {shlex.quote(cursor)}")
    print(shown)
    return code == 0, [json.loads(line) for line in shown.splitlines() if line.startswith("{")]


def named(name: str, found: list[dict[str, Any]]) -> list[dict[str, Any]]:
    return [event for event in found if event["event"] == name]


def refused(found: list[dict[str, Any]], reasons: dict[int, str]) -> None:
    said = {event["tag"]: event["error"] for event in named("release_refused", found)}
    assert set(said) == {f"{TAGS}/{seq}" for seq in reasons}, said
    for seq, reason in reasons.items():
        assert reason in said[f"{TAGS}/{seq}"], said
    assert named("release_started", found) == [], found


def manifests() -> int:
    return int(sql(broker, "SELECT count(*) FROM manifests"))


def published(seq: int) -> tuple[str, dict[str, Any]]:
    shown = broker.succeed(f"broker-release-manifest {HOST} {seq}")
    digest, envelope = shown.split("\n", 1)
    found: dict[str, Any] = json.loads(envelope)["manifest"]
    return digest, found


def path_named(document: dict[str, Any], name: str) -> dict[str, Any]:
    found = [item for item in document["closure"] if item["path"].endswith(f"-{name}")]
    assert len(found) == 1, f"{name}: {found}"
    return dict(found[0])


def upstream_paths(document: dict[str, Any]) -> set[str]:
    return {item["path"] for item in document["closure"] if item["origin"] == "cache.nixos.org"}


def running() -> str:
    return str(target.succeed("readlink /run/current-system")).strip()


def default() -> str:
    return str(target.succeed("readlink -f /nix/var/nix/profiles/system")).strip()


def runs(document: dict[str, Any], text: str) -> None:
    assert (running(), default()) == (document["toplevel"],) * 2, (running(), default())
    assert target.succeed("cat /etc/lab-release") == text


def signed_in() -> str:
    session = f"{PHONE} --state /tmp/session-{next(sessions)}"
    stub.wait_until_succeeds(f"labctl sign-in {session}", timeout=WAIT)
    return session


def review(request: str) -> str:
    state = json.loads(stub.succeed(f"cat {signed_in().split()[-1]}"))
    cookies = "; ".join(f"{cookie['name']}={cookie['value']}" for cookie in state["cookies"])
    shown = stub.succeed(
        f"curl -sS --fail --max-time 30 --cacert {LAB['fixtures']}/ui-ca.crt --interface {LAB['phone']}"
        f" -H {shlex.quote(f'Cookie: {cookies}')} {UI}/r/{request}"
    )
    return str(shown)


def ended(request: str) -> dict[str, Any]:
    found: dict[str, Any] = {}

    def settled(_last: bool) -> bool:
        status, body = api("agent", f"{API}/requests/{request}")
        assert status == 200, body
        found.clear()
        found.update(json.loads(body))
        return bool(found.get("outcome") not in (None, "", "running", "unknown") and found["anchored"])

    with stub.nested(f"waiting for {request} to end"):
        retry(settled, timeout=5 * WAIT)
    return found


pki.start()

with subtest("the broker, the CA, the cache and the target start with the switches of phase 6"):
    pki.wait_for_unit("step-ca.service", timeout=WAIT)
    pki.wait_for_unit("broker-evidence.service", timeout=WAIT)
    fetch_certificate(pki)
    start_all()
    for node in (attic, broker, target, stub):
        node.wait_for_unit("multi-user.target", timeout=3 * WAIT)
    stub.wait_for_unit("idp.service", timeout=WAIT)
    everywhere([attic, broker, target], fetch_certificate)
    attic.wait_for_unit("atticd.service", timeout=2 * WAIT)
    attic.wait_until_succeeds(f"curl -sS --fail {CACHE}/ > /dev/null", timeout=WAIT)
    broker.wait_for_unit("broker.service", timeout=WAIT)
    wait_said(broker, "anchored")
    read_target()
    stub.succeed("systemctl is-active closure-publisher.timer", "systemctl stop closure-publisher.timer")

with subtest("the owner sets up the caches, the publisher's keys and the repository"):
    rights = " ".join(f"--{right} '*'" for right in ("pull", "push", "create-cache", "configure-cache"))
    token = attic.succeed(f"atticd-atticadm make-token --sub lab --validity 1d {rights}").strip()
    attic.succeed(
        f"attic login lab {CACHE}/ {token}",
        "attic cache create --public homelab",
        "attic cache create --public broker-deploy",
    )
    narrow = attic.succeed(
        "atticd-atticadm make-token --sub closure-publisher --validity 1d --push broker-deploy --pull broker-deploy"
    ).strip()
    keys = {"git-key": "ssh-client", "client.crt": "publisher.crt", "client.key": "publisher.key", "manifest.key": "manifest.key"}
    for name, fixture in keys.items():
        stub.succeed(f"install -o closure-publisher -g closure-publisher -m 0400 {LAB['fixtures']}/{fixture} {STATE}/{name}")
    stub.succeed(
        f"printf %s {shlex.quote(narrow)} > /root/token",
        f"install -o closure-publisher -g closure-publisher -m 0400 /root/token {STATE}/attic-token",
    )
    stub.wait_for_open_port(22, timeout=WAIT)
    create_repository()
    stub.succeed(f"cp --no-preserve=mode {LAB['flake']} {WORK}/flake.nix")
    write("lab.json", json.dumps(SYSTEM, sort_keys=True, indent=2))
    write("common/release-signers", stub.succeed(f"cat {LAB['signers']}"))
    write("common/topology.nix", "{ }")
    write("release", "zero")
    commit("lab: a flake that builds offline")
    push("origin main")

with subtest("T13 a tag by the wrong key and a commit that isn't on main build nothing"):
    on_main = git("rev-parse HEAD")
    sign_tag(1, on_main, [HOST], key="ssh-release-wrong")
    git("checkout --quiet -b side")
    write("release", "side")
    aside = commit("lab: not on main")
    sign_tag(2, aside, [HOST])
    git("checkout --quiet main")
    push(f"origin {TAGS}/1 {TAGS}/2")
    ok, found = publish()
    assert not ok, found
    refused(found, {1: "tag is signed by a key that may not sign releases", 2: "commit is not on main"})
    assert manifests() == 0
    stub.fail(f"test -e {STORE}/nix/store/*-lab-random")
    push(f"origin --delete {TAGS}/1 {TAGS}/2")
    git(f"tag --delete {TAGS}/1 {TAGS}/2")

with subtest("a signed release is built in the private store, pushed and uploaded"):
    write("release", "one")
    first_commit = commit("lab: the first release")
    push("origin main")
    other_build = stub.succeed(f"{NIX} build --no-link --print-out-paths 'git+file://{WORK}#random'").strip()
    stub.succeed(f"cd {WORK} && RELEASE_KEY=/root/keys/ssh-release release {HOST}")
    ok, found = publish()
    assert ok, found
    assert len(named("check_built", found)) == len(SYSTEM["checks"]), found
    first_digest, first = published(1)
    assert [event["manifest_sha256"] for event in named("manifest_published", found)] == [first_digest], found
    assert (first["commit"], first["tag_object"]) == (first_commit, git(f"rev-parse refs/tags/{TAGS}/1")), first
    assert first["nixpkgs_rev"] == SYSTEM["revision"] and first["toplevel"] != SYSTEM["toplevel"], first
    assert first["toplevel"].endswith(f"-{SYSTEM['name']}"), first["toplevel"]
    built = {item["path"][44:] for item in first["closure"] if item["origin"] == "built"}
    assert built == {SYSTEM["name"], "etc", "lab-random"}, built
    assert len(upstream_paths(first)) == len(first["closure"]) - 3 > 100, len(first["closure"])

with subtest("T15 a path that the machine's own store has with other content comes from the private store"):
    random = path_named(first, "lab-random")
    assert random["path"] == other_build, (random, other_build)
    private = stub.succeed(f"cat {STORE}{other_build}")
    assert private != stub.succeed(f"cat {other_build}"), private
    cached = json.loads(
        stub.succeed(f"{NIX} path-info --store {CACHE}/broker-deploy --json --json-format 1 {other_build}")
    )
    assert cached[other_build]["narHash"] == random["nar_sha256"], (cached, random)
    own = json.loads(stub.succeed(f"{NIX} path-info --json --json-format 1 {other_build}"))
    assert own[other_build]["narHash"] != random["nar_sha256"], (own, random)

with subtest("T14 the publisher's token can't push to homelab, and the same command works for its own cache"):
    stub.succeed(f"curl -sS --fail {CACHE}/homelab/nix-cache-info")
    code, said = stub.execute(f"{AS_PUBLISHER} attic push homelab --no-closure {other_build} 2>&1")
    print(f"attic push homelab: exit {code}: {said}")
    assert code != 0 and "User does not have permission to complete this action" in said, said
    stub.fail(f"{NIX} --option narinfo-cache-negative-ttl 0 path-info --store {CACHE}/homelab {other_build}")
    stub.succeed(f"{AS_PUBLISHER} attic push broker-deploy --no-closure {other_build}")

with subtest("T13 a tag that was moved after its release is refused"):
    original = git(f"rev-parse refs/tags/{TAGS}/1")
    sign_tag(1, on_main, [HOST])
    push(f"--force origin {TAGS}/1")
    ok, found = publish()
    assert not ok, found
    refused(found, {1: "tag was moved after it had been accepted"})
    push(f"--force origin {original}:refs/tags/{TAGS}/1")
    git(f"update-ref refs/tags/{TAGS}/1 {original}")
    ok, found = publish()
    assert ok and named("release_started", found) == [], found
    assert manifests() == 1

with subtest("the first release needs the owner, who adopts it"):
    status, body = ask_deploy(HOST, first_digest)
    assert status == 409 and "the owner has to adopt a release first" in body, (status, body)
    public = stub.succeed("ssh-keygen -y -f /root/keys/ssh-client").strip()
    for node in (broker, target):
        node.succeed(
            "install -d -o minz1 -g users -m 0700 /home/minz1/.ssh",
            f"printf '%s\\n' {shlex.quote(public)} > /home/minz1/.ssh/authorized_keys",
            "chown minz1:users /home/minz1/.ssh/authorized_keys",
        )
    before = running()
    assert before == default() == SYSTEM["toplevel"], (before, default())
    stub.succeed(f"cd {WORK} && deploy-adopt {HOST} 1 >&2")
    runs(first, "one")
    assert target.succeed("cat /etc/lab-random") == private
    target.fail("test -e /var/lib/deploy-txn/current.json")

with subtest("T13 a path signed by the fleet's cache in the private store stops the next release"):
    write("release", "two")
    write("common/topology.nix", "{ lab = 2; }")
    second_commit = commit("lab: the second release")
    push("origin main")
    stub.succeed(f"cd {WORK} && RELEASE_KEY=/root/keys/ssh-release release {HOST}")
    stub.succeed(
        "echo foreign > /tmp/foreign",
        "nix-store --generate-binary-cache-key homelab /tmp/homelab.key /tmp/homelab.pub",
        "chmod 0644 /tmp/homelab.key",
    )
    foreign = stub.succeed(f"{AS_PUBLISHER} nix-store --add /tmp/foreign").strip()
    stub.succeed(f"{AS_PUBLISHER} {NIX} store sign --key-file /tmp/homelab.key {foreign}")
    ok, found = publish()
    failed = named("release_failed", found)
    assert not ok and len(failed) == 1, found
    assert f"path is signed by a cache that may not be used: {foreign}" in failed[0]["error"], failed
    assert named("check_built", found) == [] and manifests() == 1, found
    stub.succeed(f"{AS_PUBLISHER} nix-store --delete {foreign}")

with subtest("the second release goes through the broker: approved, switched and committed"):
    ok, found = publish()
    assert ok, found
    second_digest, second = published(2)
    assert second["commit"] == second_commit, second
    status, body = ask_deploy(HOST, second_digest)
    assert status == 201, body
    request = str(json.loads(body)["id"])
    page = review(request)
    for wanted in ("lab: the second release", "Fleet topology and network", "a release the owner adopted"):
        assert wanted in page, f"{wanted!r} isn't on the review page: {page}"
    accepted(stub, f"approve {signed_in()} {request}")
    said = ended(request)
    assert (said["state"], said["outcome"]) == ("executed", "ok"), said
    runs(second, "two")
    entry = json.loads(target.succeed(f"cat /var/lib/deploy-txn/journal/{request}.json"))
    assert (entry["outcome"], entry["release_seq"]) == ("committed", 2), entry
    assert entry["manifest_sha256"] == second_digest, entry
    managers = target.succeed("journalctl -b -o cat -u 'user@1102.service' -u 'user@1103.service'")
    assert managers == "", f"a login of the broker started a user manager: {managers}"

with subtest("the committed release is what the host boots"):
    cursor = journal_end(broker, "broker.service")
    target.shutdown()
    target.start()
    target.wait_for_unit("multi-user.target", timeout=3 * WAIT)
    runs(second, "two")
    assert target.succeed("readlink /run/booted-system").strip() == second["toplevel"]
    restart_broker(broker)
    wait_said(broker, "anchored", cursor)
    read_target(cursor)
    status, body = ask_deploy(HOST, second_digest)
    assert status == 409 and "the release may not follow the running system" in body, (status, body)

with subtest("C1 the CA issues complete activate commands for the target and nothing less"):
    ACTIVATE = f"activate {second['toplevel']} {first['toplevel']} {second_digest}"

    def issued(command: str) -> None:
        broker.succeed("rm -f /root/lab /root/lab-cert.pub")
        ok, said = mint(
            broker,
            f"--host {HOST} --command {shlex.quote(command)} --key-out /root/lab --cert-out /root/lab-cert.pub",
        )
        assert ok and not said.get("error"), f"mint {command}: {said}"
        shown = broker.succeed("ssh-keygen -L -f /root/lab-cert.pub")
        assert f"broker-deploy-{HOST}\n" in shown, shown
        assert f"force-command broker-gate {said['request_id']} {command}\n" in shown, shown

    def not_issued(command: str, reason: str, profile: str = "deploy") -> None:
        cursor = log_end(pki)
        ok, said = mint(broker, f"--host {HOST} --profile {profile} --command {shlex.quote(command)}")
        assert not ok and said.get("error"), f"mint {command} wasn't refused: {said}"
        pki.succeed("journalctl --sync")
        told = said["error"] + pki.succeed(f"journalctl -u step-ca -o cat --after-cursor {shlex.quote(cursor)}")
        assert reason in told, f"mint {command}: {said['error']}, want {reason!r}"

    for command in (ACTIVATE, "confirm", "status"):
        issued(command)
    elsewhere = second["toplevel"].replace(HOST, "minz-runner-0")
    for command in (
        f"activate {second['toplevel']} {second_digest}",
        f"activate {second['toplevel']} {first['toplevel']}",
        f"activate {elsewhere} {first['toplevel']} {second_digest}",
        f"activate {second['toplevel']} {elsewhere} {second_digest}",
        "unit-start drift-metrics.service",
    ):
        not_issued(command, "bad deploy command")
    not_issued(ACTIVATE, "bad ops command", profile="ops")
