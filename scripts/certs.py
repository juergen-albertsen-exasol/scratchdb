# /// script
# requires-python = ">=3.10"
# dependencies = ["cryptography==51.0.1"]
# ///
"""Writes the TLS test certificates and keys into the directory given as argument.

Run by hand (uv run scripts/certs.py testdata/tls) and commit the result; not
part of `zig build fixtures`, because new keys change every file on each run
(change tls-serve, design D8). Every file is described in testdata/README.md.
"""

import datetime
import ipaddress
import pathlib
import sys

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, ed25519, rsa
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID

UTC = datetime.timezone.utc
VALID = (datetime.datetime(2026, 1, 1, tzinfo=UTC), datetime.datetime(2126, 1, 1, tzinfo=UTC))
EXPIRED = (datetime.datetime(2000, 1, 1, tzinfo=UTC), datetime.datetime(2001, 1, 1, tzinfo=UTC))
LOCAL = [x509.DNSName("localhost"), x509.IPAddress(ipaddress.ip_address("127.0.0.1"))]


def name(common: str) -> x509.Name:
    return x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, common)])


def certificate(subject, key, issuer, issuer_key, *, ca=False, sans=None, validity=VALID, serial=1):
    builder = (
        x509.CertificateBuilder()
        .subject_name(name(subject))
        .issuer_name(name(issuer))
        .public_key(key.public_key())
        .serial_number(serial)
        .not_valid_before(validity[0])
        .not_valid_after(validity[1])
        .add_extension(x509.BasicConstraints(ca=ca, path_length=None), critical=True)
    )
    if ca:
        builder = builder.add_extension(
            x509.KeyUsage(False, False, False, False, False, True, True, False, False), critical=True
        )
    else:
        builder = builder.add_extension(x509.SubjectAlternativeName(sans), critical=False)
        builder = builder.add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.SERVER_AUTH]), critical=False)
    algorithm = None if isinstance(issuer_key, ed25519.Ed25519PrivateKey) else hashes.SHA256()
    return builder.sign(issuer_key, algorithm)


def pem(cert) -> bytes:
    return cert.public_bytes(serialization.Encoding.PEM)


def key_pem(key, form=serialization.PrivateFormat.PKCS8, encryption=None) -> bytes:
    return key.private_bytes(serialization.Encoding.PEM, form, encryption or serialization.NoEncryption())


def main(out: pathlib.Path) -> None:
    out.mkdir(parents=True, exist_ok=True)

    def write(file: str, data: bytes) -> None:
        (out / file).write_bytes(data)

    ca_key = ec.generate_private_key(ec.SECP256R1())
    ca = certificate("scratchdb test CA", ca_key, "scratchdb test CA", ca_key, ca=True)
    write("ca.pem", pem(ca))
    write("ca.key", key_pem(ca_key))

    inter_key = ec.generate_private_key(ec.SECP256R1())
    inter = certificate("scratchdb test intermediate", inter_key, "scratchdb test CA", ca_key, ca=True, serial=2)
    write("intermediate.pem", pem(inter))

    # Server pairs issued by the root for localhost and 127.0.0.1. EC keys in
    # SEC 1 form, the others in PKCS #8, so both PEM forms are read.
    ec_key = ec.generate_private_key(ec.SECP256R1())
    ec_cert = certificate("localhost", ec_key, "scratchdb test CA", ca_key, sans=LOCAL, serial=10)
    write("server-ec.pem", pem(ec_cert))
    write("server-ec.key", key_pem(ec_key, serialization.PrivateFormat.TraditionalOpenSSL))

    rsa_key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    write("server-rsa.pem", pem(certificate("localhost", rsa_key, "scratchdb test CA", ca_key, sans=LOCAL, serial=11)))
    write("server-rsa.key", key_pem(rsa_key))
    write("server-rsa-pkcs1.key", key_pem(rsa_key, serialization.PrivateFormat.TraditionalOpenSSL))

    ed_key = ed25519.Ed25519PrivateKey.generate()
    write("server-ed25519.pem", pem(certificate("localhost", ed_key, "scratchdb test CA", ca_key, sans=LOCAL, serial=12)))
    write("server-ed25519.key", key_pem(ed_key))

    chain_key = ec.generate_private_key(ec.SECP256R1())
    chain_cert = certificate("localhost", chain_key, "scratchdb test intermediate", inter_key, sans=LOCAL, serial=13)
    write("server-chain.pem", pem(chain_cert) + pem(inter))
    write("server-chain.key", key_pem(chain_key))

    wrong_key = ec.generate_private_key(ec.SECP256R1())
    wrong = certificate("db.example", wrong_key, "scratchdb test CA", ca_key, sans=[x509.DNSName("db.example")], serial=14)
    write("wronghost.pem", pem(wrong))
    write("wronghost.key", key_pem(wrong_key))

    old_key = ec.generate_private_key(ec.SECP256R1())
    old = certificate("localhost", old_key, "scratchdb test CA", ca_key, sans=LOCAL, validity=EXPIRED, serial=15)
    write("expired.pem", pem(old))
    write("expired.key", key_pem(old_key))

    write("other-ec.key", key_pem(ec.generate_private_key(ec.SECP256R1())))

    p521_key = ec.generate_private_key(ec.SECP521R1())
    write("p521.pem", pem(certificate("localhost", p521_key, "scratchdb test CA", ca_key, sans=LOCAL, serial=16)))
    write("p521.key", key_pem(p521_key))

    write(
        "encrypted.key",
        key_pem(ec_key, encryption=serialization.BestAvailableEncryption(b"scratchdb")),
    )

    # The EC server certificate followed by distinct intermediates (a bundle
    # keeps one certificate per subject) until the chain passes 16,000 bytes
    # of DER.
    chain = [ec_cert]
    size = len(ec_cert.public_bytes(serialization.Encoding.DER))
    n = 0
    while size <= 16000:
        n += 1
        k = ec.generate_private_key(ec.SECP256R1())
        c = certificate(f"scratchdb filler {n}", k, "scratchdb test CA", ca_key, ca=True, serial=100 + n)
        chain.append(c)
        size += len(c.public_bytes(serialization.Encoding.DER))
    write("long-chain.pem", b"".join(pem(c) for c in chain))


if __name__ == "__main__":
    main(pathlib.Path(sys.argv[1]))
