"""Ephemeral loopback certificates. All generated files must live under the OS temp directory."""

from __future__ import annotations

import argparse
import ipaddress
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import rsa
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID


def temporary_path(value: str | Path) -> Path:
    target = Path(value).resolve()
    temp_root = Path(tempfile.gettempdir()).resolve()
    if not target.is_relative_to(temp_root) or target == temp_root:
        raise ValueError("state directory must be a child of the OS temporary directory")
    return target


def generate_certificates(directory: str | Path) -> dict[str, Path]:
    target = temporary_path(directory)
    target.mkdir(parents=True, exist_ok=True)
    ca_key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    ca_name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "Godot Fixture CA")])
    ca = _builder(ca_name, ca_name, ca_key.public_key(), 1).add_extension(
        x509.BasicConstraints(ca=True, path_length=0), critical=True
    ).add_extension(
        x509.KeyUsage(True, False, False, False, False, True, True, False, False), critical=True
    ).add_extension(
        x509.SubjectKeyIdentifier.from_public_key(ca_key.public_key()), critical=False
    ).sign(ca_key, hashes.SHA256())
    paths = {name: target / filename for name, filename in {
        "ca": "ca.pem", "cert": "server.pem", "key": "server-key.pem",
        "untrusted_cert": "untrusted.pem", "untrusted_key": "untrusted-key.pem",
    }.items()}
    paths["ca"].write_bytes(ca.public_bytes(serialization.Encoding.PEM))
    for prefix, issuer, signer, serial in (("", ca_name, ca_key, 2), ("untrusted_", None, None, 3)):
        key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
        name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "127.0.0.1")])
        cert = _builder(name, issuer or name, key.public_key(), serial).add_extension(
            x509.BasicConstraints(ca=False, path_length=None), critical=True
        ).add_extension(
            x509.SubjectAlternativeName([x509.IPAddress(ipaddress.ip_address("127.0.0.1"))]), critical=False
        ).add_extension(
            x509.ExtendedKeyUsage([ExtendedKeyUsageOID.SERVER_AUTH]), critical=False
        ).add_extension(
            x509.SubjectKeyIdentifier.from_public_key(key.public_key()), critical=False
        ).add_extension(
            x509.AuthorityKeyIdentifier.from_issuer_public_key((signer or key).public_key()), critical=False
        ).sign(signer or key, hashes.SHA256())
        paths[prefix + "cert"].write_bytes(cert.public_bytes(serialization.Encoding.PEM))
        paths[prefix + "key"].write_bytes(key.private_bytes(
            serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()
        ))
    return paths


def _builder(
    subject: x509.Name, issuer: x509.Name, public_key: rsa.RSAPublicKey, serial: int
) -> x509.CertificateBuilder:
    return x509.CertificateBuilder().subject_name(subject).issuer_name(issuer).public_key(public_key).serial_number(
        serial
    ).not_valid_before(datetime(2020, 1, 1, tzinfo=timezone.utc)).not_valid_after(
        datetime(2040, 1, 1, tzinfo=timezone.utc)
    )


def account_material(key_path: Path) -> tuple[str, int, int, int]:
    key = serialization.load_pem_private_key(key_path.read_bytes(), password=None)
    if not isinstance(key, rsa.RSAPrivateKey):
        raise ValueError("fixture requires an RSA certificate key")
    numbers = key.private_numbers()
    pem = key.public_key().public_bytes(
        serialization.Encoding.PEM, serialization.PublicFormat.SubjectPublicKeyInfo
    ).decode("ascii")
    return pem, numbers.public_numbers.n, numbers.public_numbers.e, numbers.d


def main() -> int:
    sys.stdout.reconfigure(encoding="utf-8")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", required=True)
    args = parser.parse_args()
    paths = generate_certificates(args.out)
    ca = x509.load_pem_x509_certificate(paths["ca"].read_bytes())
    server = x509.load_pem_x509_certificate(paths["cert"].read_bytes())
    untrusted = x509.load_pem_x509_certificate(paths["untrusted_cert"].read_bytes())
    server.verify_directly_issued_by(ca)
    assert server.extensions.get_extension_for_class(x509.SubjectAlternativeName).value.get_values_for_type(
        x509.IPAddress
    ) == [ipaddress.ip_address("127.0.0.1")]
    try:
        untrusted.verify_directly_issued_by(ca)
    except (ValueError, TypeError):
        pass
    else:
        raise AssertionError("untrusted certificate unexpectedly chains to fixture CA")
    for name in ("tls_ca_chain", "tls_loopback_san", "tls_untrusted_chain"):
        print("PASS " + name, flush=True)
    print("CA=" + str(paths["ca"]), flush=True)
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as error:
        print(f"FAIL tls_certificates: {error}", flush=True)
        raise SystemExit(1)
