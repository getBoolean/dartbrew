import base64
import hashlib
import json
import pathlib
import re
import tempfile
import unittest

import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent))
import generate_root_certs  # noqa: E402


def _fake_der_cert(tag_byte: int = 0x30, length: int = 48) -> str:
    payload = bytes([tag_byte]) + bytes(range(1, length))
    encoded = base64.b64encode(payload).decode("ascii")
    return (
        "-----BEGIN CERTIFICATE-----\n"
        f"{encoded}\n"
        "-----END CERTIFICATE-----\n"
    )


def _decode_cc_byte_array(cc_source: str) -> bytes:
    match = re.search(
        r"const unsigned char kCtrRootCertificatesPem\[\] = \{(.*?)\};",
        cc_source,
        re.DOTALL,
    )
    if match is None:
        raise AssertionError("kCtrRootCertificatesPem array not found")
    return bytes(int(tok, 16) for tok in re.findall(r"0x[0-9a-fA-F]{2}", match.group(1)))


class GenerateRootCertsTest(unittest.TestCase):
    def test_extracts_valid_certificates_and_strips_comments(self) -> None:
        raw = "# Comment line\n\n" + _fake_der_cert() + "# Second\n" + _fake_der_cert(length=64)
        extracted = generate_root_certs.extract_pem_certificates(raw)
        self.assertEqual(extracted.count(b"-----BEGIN CERTIFICATE-----"), 2)
        self.assertNotIn(b"# Comment", extracted)

    def test_rejects_truncated_and_malformed_blocks(self) -> None:
        with self.assertRaises(ValueError):
            generate_root_certs.extract_pem_certificates("-----BEGIN CERTIFICATE-----\nAAAA\n")
        with self.assertRaisesRegex(ValueError, "Nested"):
            generate_root_certs.extract_pem_certificates(
                "-----BEGIN CERTIFICATE-----\n"
                "-----BEGIN CERTIFICATE-----\n"
                "-----END CERTIFICATE-----\n"
            )
        with self.assertRaisesRegex(ValueError, "Unexpected"):
            generate_root_certs.extract_pem_certificates("-----END CERTIFICATE-----\n")
        with self.assertRaisesRegex(ValueError, "Empty"):
            generate_root_certs.extract_pem_certificates(
                "-----BEGIN CERTIFICATE-----\n\n-----END CERTIFICATE-----\n"
            )
        with self.assertRaises(ValueError):
            generate_root_certs.extract_pem_certificates(
                "-----BEGIN CERTIFICATE-----\nnot*valid*base64!\n-----END CERTIFICATE-----\n"
            )
        with self.assertRaises(ValueError):
            generate_root_certs.extract_pem_certificates(_fake_der_cert(tag_byte=0x04))
        with self.assertRaises(ValueError):
            generate_root_certs.extract_pem_certificates(_fake_der_cert(length=31))
        self.assertIn(
            b"-----BEGIN CERTIFICATE-----",
            generate_root_certs.extract_pem_certificates(_fake_der_cert(length=32)),
        )
        with self.assertRaises(ValueError):
            generate_root_certs.extract_pem_certificates("# no certs here\n")

    def test_generate_enforces_pinned_sha256_is_deterministic_and_decodes_exact_bytes(self) -> None:
        cert1 = _fake_der_cert()
        cert2 = _fake_der_cert(length=52)
        raw_text = "# header comment\n\n" + cert1 + "# mid\n" + cert2
        raw = raw_text.encode("utf-8")
        expected_pem = (cert1 + cert2).encode("utf-8")
        digest = hashlib.sha256(raw).hexdigest()
        with tempfile.TemporaryDirectory() as tmp:
            tmp_dir = pathlib.Path(tmp)
            bundle = tmp_dir / "roots.crt"
            bundle.write_bytes(raw)
            out1 = tmp_dir / "out1.cc"
            out2 = tmp_dir / "out2.cc"

            with self.assertRaises(ValueError):
                generate_root_certs.generate(
                    bundle,
                    out1,
                    expected_sha256="0" * 64,
                    source_name="test-ca (1.0)",
                )

            count = generate_root_certs.generate(
                bundle,
                out1,
                expected_sha256=digest,
                source_name="test-ca (1.0)",
            )
            generate_root_certs.generate(
                bundle,
                out2,
                expected_sha256=digest,
                source_name="test-ca (1.0)",
            )
            self.assertEqual(count, 2)
            text = out1.read_text(encoding="utf-8")
            self.assertEqual(text, out2.read_text(encoding="utf-8"))
            self.assertIn("const unsigned char* root_certificates_pem", text)
            self.assertIn(
                f"unsigned int root_certificates_pem_length = {len(expected_pem)}u;",
                text,
            )
            decoded = _decode_cc_byte_array(text)
            self.assertEqual(decoded, expected_pem + b"\x00")

    def test_main_reads_pin_from_versions_json(self) -> None:
        cert = _fake_der_cert(length=40)
        raw_text = "# bundled\n" + cert
        raw = raw_text.encode("utf-8")
        expected_pem = cert.encode("utf-8")
        digest = hashlib.sha256(raw).hexdigest()
        with tempfile.TemporaryDirectory() as tmp:
            tmp_dir = pathlib.Path(tmp)
            bundle = tmp_dir / "ca-certificates.crt"
            bundle.write_bytes(raw)
            versions_path = tmp_dir / "versions.json"
            versions_path.write_text(
                json.dumps(
                    {
                        "dependencies": {
                            "root_certificates": {
                                "package": "ca-certificates",
                                "version": "20260101",
                                "sha256": digest,
                            }
                        }
                    }
                ),
                encoding="utf-8",
            )
            output = tmp_dir / "root_certificates_ctr.cc"
            rc = generate_root_certs.main(
                [
                    "--versions",
                    str(versions_path),
                    "--input",
                    str(bundle),
                    "--output",
                    str(output),
                ]
            )
            self.assertEqual(rc, 0)
            text = output.read_text(encoding="utf-8")
            self.assertIn("// Source: ca-certificates (20260101)", text)
            self.assertIn(f"// Source SHA-256: {digest}", text)
            self.assertEqual(_decode_cc_byte_array(text), expected_pem + b"\x00")


if __name__ == "__main__":
    unittest.main()
