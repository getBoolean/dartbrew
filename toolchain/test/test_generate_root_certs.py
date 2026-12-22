import base64
import hashlib
import pathlib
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


class GenerateRootCertsTest(unittest.TestCase):
    def test_extracts_valid_certificates_and_strips_comments(self) -> None:
        raw = "# Comment line\n\n" + _fake_der_cert() + "# Second\n" + _fake_der_cert(length=64)
        extracted = generate_root_certs.extract_pem_certificates(raw)
        self.assertEqual(extracted.count(b"-----BEGIN CERTIFICATE-----"), 2)
        self.assertNotIn(b"# Comment", extracted)

    def test_rejects_truncated_and_malformed_blocks(self) -> None:
        with self.assertRaises(ValueError):
            generate_root_certs.extract_pem_certificates("-----BEGIN CERTIFICATE-----\nAAAA\n")
        with self.assertRaises(ValueError):
            generate_root_certs.extract_pem_certificates(
                "-----BEGIN CERTIFICATE-----\nnot*valid*base64!\n-----END CERTIFICATE-----\n"
            )
        with self.assertRaises(ValueError):
            generate_root_certs.extract_pem_certificates(_fake_der_cert(tag_byte=0x04))
        with self.assertRaises(ValueError):
            generate_root_certs.extract_pem_certificates("# no certs here\n")

    def test_generate_enforces_pinned_sha256_and_is_deterministic(self) -> None:
        raw = (_fake_der_cert() + _fake_der_cert(length=52)).encode("utf-8")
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
            self.assertIn(f"unsigned int root_certificates_pem_length = {len(raw)}u;", text)


if __name__ == "__main__":
    unittest.main()
