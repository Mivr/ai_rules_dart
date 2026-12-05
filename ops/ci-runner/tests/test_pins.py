"""pins.json must pin every download, and the validator must refuse anything unpinned."""
import copy
import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import pins  # noqa: E402


class PinsTest(unittest.TestCase):
    def good(self) -> dict:
        return pins.load()

    def test_checked_in_pins_are_valid(self):
        pins.check(self.good())

    def test_every_download_in_the_dockerfile_is_pinned(self):
        dockerfile = (Path(pins.PINS).parent / "Dockerfile").read_text()
        for name, prefix in pins.SHELL_PREFIX.items():
            if name == "ubuntu":
                continue
            self.assertIn(f"ARG {prefix}_SHA256", dockerfile, name)
            self.assertIn(f"{prefix}_SHA256:-}}", dockerfile, f"{name}: no empty/UNPINNED guard")

    def test_dockerfile_base_digest_equals_the_pin(self):
        dockerfile = (Path(pins.PINS).parent / "Dockerfile").read_text()
        self.assertIn(f"FROM ubuntu@sha256:{self.good()['ubuntu']['sha256']}\n", dockerfile)

    def test_unpinned_is_refused(self):
        bad = copy.deepcopy(self.good())
        bad["yq"]["sha256"] = "UNPINNED"
        with self.assertRaisesRegex(pins.PinError, "yq.sha256 is UNPINNED"):
            pins.check(bad)

    def test_missing_checksum_is_refused(self):
        bad = copy.deepcopy(self.good())
        del bad["gh"]["sha256"]
        with self.assertRaisesRegex(pins.PinError, "gh.sha256 must be 64"):
            pins.check(bad)

    def test_uppercase_and_short_checksums_are_refused(self):
        for value in ("A" * 64, "ab12", ""):
            bad = copy.deepcopy(self.good())
            bad["bazelisk"]["sha256"] = value
            with self.assertRaises(pins.PinError, msg=value):
                pins.check(bad)

    def test_http_url_is_refused(self):
        bad = copy.deepcopy(self.good())
        bad["gh"]["url"] = "http://example.com/gh.tgz"
        with self.assertRaisesRegex(pins.PinError, "must be https"):
            pins.check(bad)

    def test_unknown_and_missing_artifacts_are_named(self):
        bad = copy.deepcopy(self.good())
        del bad["actionlint"]
        bad["extra"] = {}
        with self.assertRaisesRegex(pins.PinError, "missing: actionlint; unknown: extra"):
            pins.check(bad)

    def test_unreadable_and_malformed_files_name_the_file(self):
        with tempfile.TemporaryDirectory() as d:
            with self.assertRaisesRegex(pins.PinError, "cannot read"):
                pins.load(Path(d) / "nope.json")
            broken = Path(d) / "broken.json"
            broken.write_text("{")
            with self.assertRaisesRegex(pins.PinError, "not valid JSON"):
                pins.load(broken)
            arr = Path(d) / "arr.json"
            arr.write_text(json.dumps([1]))
            with self.assertRaisesRegex(pins.PinError, "must hold an object"):
                pins.load(arr)

    def test_shell_output_quotes_every_value(self):
        text = pins.shell(self.good())
        self.assertIn("YQ_SHA256=", text)
        self.assertEqual(text.count("_SHA256="), len(pins.SHELL_PREFIX))


if __name__ == "__main__":
    unittest.main()
