#!/usr/bin/env python3
"""Generates SRP / binary-plist fixtures with an implementation independent of the Swift one."""
import hashlib, json, plistlib, sys

def pi_floor(bits):
    # floor(pi * 2**bits), Machin's formula with guard bits
    guard = 64
    one = 1 << (bits + guard)
    def atan_inv(x):
        total = term = one // x
        n, sign = 3, -1
        while term:
            term //= x * x
            total += sign * (term // n)
            n += 2
            sign = -sign
        return total
    return (4 * (4 * atan_inv(5) - atan_inv(239))) >> guard

# RFC 3526 group 15, derived from its definition instead of copied.
N = 2**3072 - 2**3008 - 1 + 2**64 * (pi_floor(2942) + 1690314)
def probably_prime(n):
    d, r = n - 1, 0
    while d % 2 == 0: d //= 2; r += 1
    for a in (2, 3, 5, 7, 11, 13):
        x = pow(a, d, n)
        if x in (1, n - 1): continue
        for _ in range(r - 1):
            x = x * x % n
            if x == n - 1: break
        else: return False
    return True
assert probably_prime(N) and probably_prime((N - 1) // 2)

g = 5
H = lambda *p: hashlib.sha512(b"".join(p)).digest()
I = lambda b: int.from_bytes(b, "big")
pad = lambda n: n.to_bytes(384, "big")
user, pin = b"Pair-Setup", b"1234"
salt = bytes.fromhex("beb25379d1a8581eb5a727673a2441ee")
a = bytes.fromhex("60975527035cf2ad1989806f0407210bc81edc04e2762a56afd529ddda2d4393")
b = bytes.fromhex("e487cb59d31ac550471e81f00f6928e01dda08e974a004f49e61f5d105284d20")
k = I(H(pad(N), pad(g)))
x = I(H(salt, H(user + b":" + pin)))
v = pow(g, x, N)
trim = lambda n: n.to_bytes((n.bit_length() + 7) // 8, "big")
public_a = lambda a: pow(g, I(a), N)
public_b = lambda b: (k * v + pow(g, I(b), N)) % N

def premaster(a, b):
    A, B = public_a(a), public_b(b)
    u = I(H(pad(A), pad(B)))
    return A, B, u, pow(A * pow(v, u, N), I(b), N)

def exchange(a, b):
    A, B, u, S = premaster(a, b)
    assert S == pow(B - k * v, I(a) + u * x, N)
    # Like Apple's HomeKit ADK: leading zeros are dropped from S, and from A and B in M1 only.
    K = H(trim(S))
    hn, hg = H(pad(N)), H(b"\x05")
    M1 = H(bytes(p ^ q for p, q in zip(hn, hg)), H(user), salt, trim(A), trim(B), K)
    return {"a": a, "A": pad(A), "B": pad(B), "K": K, "M1": M1, "M2": H(pad(A), M1, K)}

short = lambda n: n >> 3064 == 0
seeds = lambda label: (hashlib.sha256(b"%s %d" % (label, i)).digest() for i in range(100000))
plain = exchange(a, b)
# One in 256 values starts with a zero byte, so look for exchanges where that happens.
short_keys = exchange(next(s for s in seeds(b"a") if short(public_a(s))), next(s for s in seeds(b"b") if short(public_b(s))))
short_secret = exchange(a, next(s for s in seeds(b"S") if short(premaster(a, s)[3])))
vectors = {"N": pad(N), "salt": salt, **plain}
vectors.update({"shortKeys." + name: value for name, value in short_keys.items()})
vectors.update({"shortSecret." + name: value for name, value in short_secret.items()})

U = plistlib.UID
archive = plistlib.dumps({"$version": 100000, "$archiver": "RTIKeyedArchiver",
    "$top": {"sessionUUID": U(1), "documentState": U(2)},
    "$objects": ["$null", b"0123456789abcdef", {"docSt": U(3)}, {"contextBeforeInput": U(4)}, "Caf\u00e9 \U0001F37F"]},
    fmt=plistlib.FMT_BINARY, sort_keys=False)
vectors["archive"] = archive
json.dump({name: value.hex() for name, value in vectors.items()}, sys.stdout, indent=1)
