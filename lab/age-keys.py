import hashlib
import pathlib
import sys

CHARSET = "qpzry9x8gf2tvdw0s3jn54khce6mua7l"
GENERATOR = (0x3B6A57B2, 0x26508E6D, 0x1EA119FA, 0x3D4233DD, 0x2A1462B3)
PREFIX = "age-secret-key-"


def polymod(values: list[int]) -> int:
    checksum = 1
    for value in values:
        top = checksum >> 25
        checksum = (checksum & 0x1FFFFFF) << 5 ^ value
        for bit, generator in enumerate(GENERATOR):
            if top >> bit & 1:
                checksum ^= generator
    return checksum


def bech32(prefix: str, data: bytes) -> str:
    number = int.from_bytes(data, "big") << (-len(data) * 8 % 5)
    length = (len(data) * 8 + 4) // 5
    words = [number >> 5 * shift & 31 for shift in reversed(range(length))]
    expanded = [ord(c) >> 5 for c in prefix] + [0] + [ord(c) & 31 for c in prefix]
    remainder = polymod(expanded + words + [0] * 6) ^ 1
    words += [remainder >> 5 * shift & 31 for shift in reversed(range(6))]
    return prefix + "1" + "".join(CHARSET[word] for word in words)


seed, out, *names = sys.argv[1:]
for name in names:
    scalar = hashlib.sha256(f"{seed}/age/{name}".encode()).digest()
    pathlib.Path(out, f"{name}.txt").write_text(bech32(PREFIX, scalar).upper() + "\n")
