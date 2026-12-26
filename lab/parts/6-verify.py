LEAF = path_named("lab-leaf")
BLOB = path_named("lab-blob")
BALLAST = path_named("lab-ballast", "base")
FAKE_ROOT = "/root/fake"


def refused(sealed: Sealed, code: int, reason: str, expected: str = BASE, digest: str = "") -> None:
    before = switches()
    request = new_request()
    reply = activate(request, sealed, expected, digest)
    assert reply.code == code and reason in reply.errors, f"{reply}, want {code} {reason!r}"
    assert recorded(request) == {}, recorded(request)
    nothing_left()
    assert (switches(), running(), default()) == (before, BASE, BASE), (switches(), running(), default())


def aborted(request: str, reason: str) -> None:
    said = ended(request, "aborted")
    assert reason in said["reason"], f"{said}, want {reason!r}"
    assert (running(), default()) == (BASE, BASE), (running(), default())


def fails(sealed: Sealed, reason: str) -> None:
    before = switches()
    request = new_request()
    reply = activate(request, sealed)
    assert reply.code == 0, reply
    aborted(request, reason)
    assert switches() == before, switches()


def rewrite(path: str, content: str) -> None:
    target.succeed(
        "mount -o remount,bind,rw /nix/store",
        f"chmod u+w {path}",
        f"printf %s {shlex.quote(content)} > {path}",
        f"chmod 0444 {path}",
        f"touch -d @1 {path}",
        "mount -o remount,bind,ro /nix/store",
    )


def free(folder: str) -> int:
    return int(target.succeed(f"stat -f -c '%a %S' {folder} | awk '{{ print $1 * $2 }}'"))


def crowded(folder: str, leaving: int, where: str) -> None:
    ballast = f"{folder}/lab-crowd"
    target.succeed(f"fallocate -l {free(folder) - leaving} {ballast}")
    fails(good, f"not enough free space on {where}: ")
    target.succeed(f"rm {ballast}")


boot_all()
good = seal(manifest("one", 1))

with subtest("T1 a manifest that is missing, altered, for another host or incomplete is refused at once"):
    refused(good._replace(file="/dev/null"), 65, "approved one for this host: at byte 0: invalid JSON syntax")
    refused(seal(manifest("one", 1), "--tamper-sig"), 65, "signature does not match")
    refused(seal(manifest("one", 1), "--tamper-field release_seq=9"), 65, "signature does not match")
    refused(seal(manifest("one", 1), "--key-id lab-publisher-2"), 65, "signature is by an unknown key")
    refused(good, 65, "manifest has another digest", digest="0" * 64)
    other = json.loads(json.dumps(manifest("one", 1)).replace(HOST, "minz-runner-0"))
    refused(seal(other)._replace(toplevel=ONE), 65, "manifest is for another host: minz-runner-0")
    incomplete = manifest("one", 1)
    incomplete["checks"] = [check for check in incomplete["checks"] if check["name"] != "sops-policy"]
    refused(seal(incomplete), 65, "a required check is not in the manifest: sops-policy")

with subtest("T2 a closure list with a missing or an extra path is refused at once"):
    short = manifest("one", 1)
    short["closure"] = [item for item in short["closure"] if item["path"] != LEAF]
    refused(seal(short), 65, f"refers to {LEAF}, which is not listed")
    long = manifest("one", 1)
    stray = copy.deepcopy(entry(long, LEAF)) | {"path": f"/nix/store/{'z' * 32}-stray"}
    long["closure"] = [*long["closure"], stray]
    refused(seal(long), 65, "-stray is not reachable from the toplevel")

with subtest("T7 a baseline that changed between review and approval is refused at once"):
    refused(good, 77, "the running system or the system profile is not the expected one", expected=ONE)

with subtest("T2 a path that the cache doesn't have aborts before the switch"):
    push([path for path in ADDED if path != LEAF])
    fails(good, LEAF)
    assert not valid(LEAF)

with subtest("T3 a fake path with a valid signature of the cache is refused in staging"):
    attic.succeed(
        f"mkdir -p {FAKE_ROOT}/nix/store",
        f"printf 'faked!\\n' > {FAKE_ROOT}{LEAF}",
        f"chmod 0444 {FAKE_ROOT}{LEAF}",
        f"touch -d @1 {FAKE_ROOT}{LEAF}",
        f"printf '%s\\n' {LEAF} \"$(nix-hash --type sha256 {FAKE_ROOT}{LEAF})\""
        f" \"$(nix-store --dump {FAKE_ROOT}{LEAF} | wc -c)\" '' 0"
        f" | nix-store --store 'local?root={FAKE_ROOT}' --load-db",
    )
    push([LEAF], f"NIX_REMOTE='local?root={FAKE_ROOT}'")
    key = attic.succeed(
        "attic cache info broker-deploy 2>&1 | sed -n 's/^ *Public Key: *//p'"
    ).strip()
    assert key.startswith("broker-deploy:"), key
    attic.succeed(
        f"nix --extra-experimental-features nix-command copy --from {CACHE} --to 'local?root=/root/trusting'"
        f" --option trusted-public-keys {key} {LEAF}",
        f"grep -x 'faked!' /root/trusting{LEAF}",
    )
    fails(good, f"{LEAF} has another hash")
    assert not valid(LEAF)
    target.fail(f"grep -x 'faked!' {LEAF}")

with subtest("T3 the owner's copy of the honest path works afterwards"):
    attic.succeed("attic cache destroy --no-confirm broker-deploy")
    create_cache()
    push(ADDED)
    target.succeed(
        f"nix --extra-experimental-features nix-command copy --no-check-sigs --from {CACHE} {LEAF}",
        f"grep -x honest {LEAF}",
    )
    forget_next()

with subtest("T2 a wrong hash or reference in a signed manifest aborts before the switch"):
    wrong = manifest("one", 1)
    entry(wrong, BLOB)["nar_sha256"] = entry(wrong, LEAF)["nar_sha256"]
    fails(seal(wrong), f"{BLOB} has another hash")
    wrong = manifest("one", 1)
    entry(wrong, BALLAST)["references"] = [LEAF]
    fails(seal(wrong), f"a store path differs from the manifest: {BALLAST}")
    assert not valid(ONE)

with subtest("T8 too little room aborts and names the filesystem"):
    margin = 2 << 30
    needed = sum(entry(manifest("one", 1), path)["nar_size"] for path in ADDED)
    assert needed > 64 << 20, needed
    crowded("/nix", margin + needed // 2, "/nix")
    crowded("/persist", margin + needed // 2, STATE)
    target.succeed(f"umount {STATE}", f"mkdir -p {STATE}/journal")
    crowded("/nix", margin + needed + needed // 2, f"/nix and {STATE}")
    target.succeed(f"rm -r {STATE}/journal {STATE}/staging {STATE}/mutex", f"systemctl restart $(systemd-escape -p --suffix=mount {STATE})")
    assert not valid(ONE)

with subtest("T4 a manifest changed after prepared aborts, and so does a failure in prepared or verifying"):
    hold_prepared()
    before = switches()
    asked = new_request()
    assert activate(asked, good).code == 0
    held("prepared")
    state = current()
    assert (state["state"], state["new_toplevel"]) == ("prepared", ONE), state
    assert target.succeed(f"readlink {PINS}/next {PINS}/previous").split() == [ONE, BASE]
    stub.succeed(f"cp {seal(manifest('one', 2)).file} /root/swapped")
    swapped = stub.succeed("base64 -w0 /root/swapped").strip()
    for start in range(0, len(swapped), 100_000):
        end = start + 100_000
        target.succeed(f"printf %s {swapped[start:end]} >> /run/lab-swapped")
    target.succeed(f"base64 -d /run/lab-swapped > {STATE}/staging/{asked}/envelope.json")
    release("prepared")
    aborted(asked, "manifest has another digest")
    hold("prepared")
    asked = new_request()
    assert activate(asked, good).code == 0
    held("prepared")
    target.succeed(f"systemctl kill -s KILL deploy-txn@{asked}.service")
    aborted(asked, "or the deployment unit failed")
    release("prepared")
    hold_verifying()
    asked = new_request()
    assert activate(asked, good).code == 0
    held("verifying")
    assert current()["state"] == "verifying", current()
    target.succeed(f"systemctl kill -s KILL deploy-txn@{asked}.service")
    release("verifying")
    aborted(asked, "or the deployment unit failed")
    assert switches() == before, switches()

with subtest("T2 one byte changed on disk in a path the host already has aborts before the switch"):
    rewrite(BALLAST, "ballasT\n")
    fails(good, "a store path does not match the database")
    rewrite(BALLAST, "ballast\n")
    forget_next()

with subtest("the same manifest switches and commits on an intact host"):
    before = switches()
    asked = new_request()
    assert activate(asked, good).code == 0
    wait_state(asked, "awaiting_confirm")
    assert (running(), default()) == (ONE, BASE), (running(), default())
    assert switches() == [*before, "one test"], switches()
    reply = confirm(asked)
    assert reply.code == 0, reply
    ended(asked, "committed")
    assert (running(), default()) == (ONE, ONE), (running(), default())
    assert switches() == [*before, "one test", "one boot"], switches()

with subtest("T1 a release that isn't newer than the committed one is refused"):
    asked = new_request()
    reply = activate(asked, seal(manifest("base", 1)), ONE)
    assert reply.code == 77 and "release is not newer than" in reply.errors, reply
    assert recorded(asked) == {}, recorded(asked)
    nothing_left()

with subtest("T6 adoption replaces a path that differs, and the inventory matches afterwards"):
    push([BALLAST])
    rewrite(BALLAST, "another build\n")
    target.succeed(
        f"printf '%s\\n' {BALLAST} \"$(nix-hash --type sha256 {BALLAST})\""
        f" \"$(nix-store --dump {BALLAST} | wc -c)\" '' 0 | nix-store --register-validity --reregister --hash-given"
    )
    release_two = seal(manifest("base", 2))
    asked = new_request()
    assert activate(asked, release_two, ONE).code == 0
    said = ended(asked, "aborted")
    assert f"a store path differs from the manifest: {BALLAST}" in said["reason"], said
    owned = json.loads(target.succeed("deploy-txn begin --owner"))["id"]
    envelope = stub.succeed(f"base64 -w0 {release_two.file}").strip()
    target.succeed("rm -f /run/lab-adopt")
    for start in range(0, len(envelope), 100_000):
        end = start + 100_000
        target.succeed(f"printf %s {envelope[start:end]} >> /run/lab-adopt")
    adopted = json.loads(target.succeed(f"base64 -d /run/lab-adopt | deploy-txn adopt {owned} {release_two.digest}"))
    assert adopted == {"id": owned, "toplevel": BASE, "repaired": [BALLAST]}, adopted
    target.succeed(f"grep -x ballast {BALLAST}")
    live = json.loads(
        target.succeed(
            "nix --extra-experimental-features nix-command path-info --offline --json --json-format 1 --recursive"
            f" {BASE}"
        )
    )
    wanted = {item["path"]: (item["nar_sha256"], item["references"]) for item in closures["base"]}
    assert {path: (info["narHash"], sorted(info["references"])) for path, info in live.items()} == wanted
    code, out = target.execute(f"deploy-txn end {owned}")
    assert code != 0, f"end before the switch: {out}"
    target.succeed(
        f"nix-env --profile /nix/var/nix/profiles/system --set {BASE}",
        f"DEPLOY_TXN_ID={owned} {BASE}/bin/switch-to-configuration switch",
        f"deploy-txn end {owned}",
    )
    said = recorded(owned)
    assert (said["outcome"], said["release_seq"]) == ("committed", 2), said
    nothing_left()
    assert (running(), default()) == (BASE, BASE), (running(), default())
