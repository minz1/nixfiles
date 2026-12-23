import datetime
import json
import os
import stat
import sys
import tempfile
import xml.etree.ElementTree as ET

ROOT = "NetworkConfiguration"


class UnsafeFile(Exception):
    pass


def log(msg):
    print("jellyfin-network-xml: " + msg, flush=True)


def xml_text(value):
    return str(value).lower() if isinstance(value, bool) else str(value)


def set_element(root, name, value):
    found = root.find(name)
    if isinstance(value, list):
        wanted = [xml_text(v) for v in value]
        if found is not None and not found.attrib and not (found.text or "").strip():
            have = [(c.tag, len(c), bool(c.attrib), c.text or "", (c.tail or "").strip()) for c in found]
            if have == [("string", 0, False, w, "") for w in wanted]:
                return False
        if found is None:
            found = ET.SubElement(root, name)
        found.attrib.clear()
        for child in list(found):
            found.remove(child)
        found.text = None
        for item in wanted:
            ET.SubElement(found, "string").text = item
        return True
    if found is not None and not found.attrib and len(found) == 0 and (found.text or "") == xml_text(value):
        return False
    if found is None:
        found = ET.SubElement(root, name)
    found.attrib.clear()
    for child in list(found):
        found.remove(child)
    found.text = xml_text(value)
    return True


def open_regular(path):
    try:
        mode = os.lstat(path).st_mode
    except FileNotFoundError:
        return None
    if not stat.S_ISREG(mode):
        raise UnsafeFile(f"{path} is not a regular file, refusing to touch it")
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    fh = os.fdopen(fd, "rb")
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        fh.close()
        raise UnsafeFile(f"{path} is not a regular file, refusing to touch it")
    return fh


def load_root(path):
    fh = open_regular(path)
    if fh is None:
        return ET.Element(ROOT)
    with fh:
        try:
            root = ET.parse(fh).getroot()
            problem = None if root.tag == ROOT else "has an unexpected root element"
        except ET.ParseError:
            problem = "is not valid XML"
    if problem is None:
        return root
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%S.%fZ")
    backup = f"{path}.corrupt.{stamp}"
    os.link(path, backup, follow_symlinks=False)
    log(f"network.xml {problem}, kept a copy as {os.path.basename(backup)}")
    return ET.Element(ROOT)


def atomic_write(path, prefix, writer):
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=prefix)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "wb") as fh:
            writer(fh)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, path)
    except BaseException:
        os.unlink(tmp)
        raise


def write_network_xml(path, declared):
    root = load_root(path)
    changed = [name for name, value in declared.items() if set_element(root, name, value)]
    if not changed:
        return False
    atomic_write(path, ".network.xml.", lambda fh: ET.ElementTree(root).write(fh, encoding="utf-8", xml_declaration=True))
    log(f"set {', '.join(sorted(changed))} before start")
    return True


def write_json_file(src, dst):
    with open(src, "rb") as fh:
        payload = fh.read()
    existing = open_regular(dst)
    if existing is not None:
        with existing:
            if existing.read() == payload and (os.fstat(existing.fileno()).st_mode & 0o777) == 0o600:
                return False
    atomic_write(dst, f".{os.path.basename(dst)}.", lambda fh: fh.write(payload))
    log(f"wrote {os.path.basename(dst)} before start")
    return True


def main(argv):
    if len(argv) == 4 and argv[1] == "--json":
        try:
            write_json_file(argv[2], argv[3])
        except UnsafeFile as exc:
            log(f"error: {exc}")
            return 1
        return 0
    if len(argv) != 3:
        print("usage: jellyfin-network-xml [--json] SOURCE TARGET", file=sys.stderr)
        return 2
    with open(argv[1], encoding="utf-8") as fh:
        declared = json.load(fh)
    try:
        write_network_xml(argv[2], declared)
    except UnsafeFile as exc:
        log(f"error: {exc}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
