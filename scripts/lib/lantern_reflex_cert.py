#!/usr/bin/env python3
"""Build a user's Reflex client certificate from a 32-byte seed.

Reflex reverses TLS: the client presents a certificate and the lantern-box
server admits it by the SHA-256 of its DER encoding (auth_tokens). For the
token to be the same every time a user is provisioned, the certificate has to
be byte-for-byte reproducible, which `openssl req -x509` is not (it stamps the
current time, and ECDSA signatures are randomized). So the certificate is
assembled here: an Ed25519 key taken from the seed (Ed25519 signatures are
deterministic by definition, RFC 8032), a fixed serial, subject and validity.
lantern-box only compares the fingerprint; it never checks the chain or dates.

Standard library only, so it runs wherever bundle_readme.py runs (host, admin
and bootstrap images). The Ed25519 arithmetic is the RFC 8032 section 6
reference; the signing happens once per certificate, offline, so it does not
need to be constant-time.

stdin:  the seed, 64 hex characters (never argv: `ps` shows arguments)
stdout: {"cert_pem": ..., "key_pem": ..., "token": <sha256 of the DER cert>}
"""
import base64
import hashlib
import json
import sys

# --- Ed25519 (RFC 8032, section 6) --------------------------------------------
P = 2**255 - 19
L = 2**252 + 27742317777372353535851937790883648493
D = -121665 * pow(121666, P - 2, P) % P
SQRT_M1 = pow(2, (P - 1) // 4, P)


def _add(a, b):
    A = (a[1] - a[0]) * (b[1] - b[0]) % P
    B = (a[1] + a[0]) * (b[1] + b[0]) % P
    C = 2 * a[3] * b[3] * D % P
    Dd = 2 * a[2] * b[2] % P
    E, F, G, H = B - A, Dd - C, Dd + C, B + A
    return (E * F % P, G * H % P, F * G % P, E * H % P)


def _mul(s, point):
    q = (0, 1, 1, 0)
    while s > 0:
        if s & 1:
            q = _add(q, point)
        point = _add(point, point)
        s >>= 1
    return q


def _recover_x(y, sign):
    x2 = (y * y - 1) * pow(D * y * y + 1, P - 2, P) % P
    x = pow(x2, (P + 3) // 8, P)
    if (x * x - x2) % P != 0:
        x = x * SQRT_M1 % P
    if (x & 1) != sign:
        x = P - x
    return x


_GY = 4 * pow(5, P - 2, P) % P
_GX = _recover_x(_GY, 0)
G = (_GX, _GY, 1, _GX * _GY % P)


def _compress(point):
    zinv = pow(point[2], P - 2, P)
    x, y = point[0] * zinv % P, point[1] * zinv % P
    return int.to_bytes(y | ((x & 1) << 255), 32, "little")


def _expand(seed):
    h = hashlib.sha512(seed).digest()
    a = int.from_bytes(h[:32], "little")
    a &= (1 << 254) - 8
    a |= 1 << 254
    return a, h[32:]


def public_key(seed):
    return _compress(_mul(_expand(seed)[0], G))


def sign(seed, message):
    a, prefix = _expand(seed)
    pub = _compress(_mul(a, G))
    r = int.from_bytes(hashlib.sha512(prefix + message).digest(), "little") % L
    rs = _compress(_mul(r, G))
    h = int.from_bytes(hashlib.sha512(rs + pub + message).digest(), "little") % L
    return rs + int.to_bytes((r + h * a) % L, 32, "little")


# --- DER ------------------------------------------------------------------------
def _der(tag, body):
    n = len(body)
    if n < 0x80:
        return bytes([tag, n]) + body
    size = n.to_bytes((n.bit_length() + 7) // 8, "big")
    return bytes([tag, 0x80 | len(size)]) + size + body


def _seq(*parts):
    return _der(0x30, b"".join(parts))


ED25519 = _seq(bytes.fromhex("06032b6570"))                   # OID 1.3.101.112
# A neutral subject: the certificate travels inside TLS 1.3 and only its hash
# matters, so it names nothing about the user or the server.
NAME = _seq(_der(0x31, _seq(bytes.fromhex("0603550403"), _der(0x0C, b"client"))))
# Fixed dates. 99991231235959Z is RFC 5280's "no well-defined expiration".
VALIDITY = _seq(_der(0x17, b"250101000000Z"), _der(0x18, b"99991231235959Z"))


def certificate(seed):
    spki = _seq(ED25519, _der(0x03, b"\x00" + public_key(seed)))
    tbs = _seq(
        _der(0xA0, _der(0x02, b"\x02")),                       # version 3
        _der(0x02, b"\x01"),                                   # serial 1
        ED25519, NAME, VALIDITY, NAME, spki,
    )
    return _seq(tbs, ED25519, _der(0x03, b"\x00" + sign(seed, tbs)))


def _pem(label, der):
    b64 = base64.b64encode(der).decode("ascii")
    lines = [b64[i:i + 64] for i in range(0, len(b64), 64)]
    return "-----BEGIN %s-----\n%s\n-----END %s-----\n" % (label, "\n".join(lines), label)


def main():
    text = sys.stdin.read().strip()
    try:
        seed = bytes.fromhex(text)
    except ValueError:
        seed = b""
    if len(seed) != 32:
        sys.stderr.write("lantern_reflex_cert: the seed must be 64 hex characters\n")
        return 1
    cert = certificate(seed)
    # PKCS#8 wrapping of the raw Ed25519 seed.
    key = bytes.fromhex("302e020100300506032b657004220420") + seed
    json.dump({"cert_pem": _pem("CERTIFICATE", cert),
               "key_pem": _pem("PRIVATE KEY", key),
               "token": hashlib.sha256(cert).hexdigest()}, sys.stdout)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
