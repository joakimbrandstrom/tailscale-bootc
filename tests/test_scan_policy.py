import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location("policy", "scripts/evaluate-scan.py")
policy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(policy)


def match(severity, fix):
    return {
        "vulnerability": {"id": "CVE-fixture", "severity": severity,
                          "fix": {"state": fix, "versions": ["2"]}},
        "artifact": {"name": "example", "version": "1", "locations": [{"path": "/test"}]},
    }


class PolicyTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.directory = Path(self.temp.name)
        sbom = {"distro": {"id": "fedora", "versionID": "45"},
                "artifacts": [{"type": "rpm"}]}
        for name in ("sbom.syft.json", "base-sbom.syft.json"):
            self.write(name, sbom)
        self.grype("base-vulnerabilities.json", [match("High", "fixed")])
        self.grype("vulnerabilities.json", [])
        for name in ("sbom.cdx.json", "rpm-inventory.tsv", "scan-coverage.txt",
                     "govulncheck-tailscale.txt", "govulncheck-tailscaled.txt", "tailscale-build.txt", "fedora-go-diagnostics.txt"):
            (self.directory / name).write_text("fixture")

    def write(self, name, data):
        (self.directory / name).write_text(json.dumps(data))

    def grype(self, name, matches, distro="fedora"):
        self.write(name, {"distro": {"name": distro, "version": "45"}, "matches": matches})

    def test_pass(self):
        self.assertEqual(policy.evaluate(self.directory, 0), 0)

    def test_fixed_high_blocks(self):
        self.grype("vulnerabilities.json", [match("High", "fixed")])
        self.assertEqual(policy.evaluate(self.directory, 0), 23)

    def test_govulncheck_blocks(self):
        self.assertEqual(policy.evaluate(self.directory, 23), 23)

    def test_unfixed_and_medium_are_reported_but_not_blocked(self):
        self.grype("vulnerabilities.json", [match("High", "not-fixed"), match("Medium", "fixed")])
        self.assertEqual(policy.evaluate(self.directory, 0), 0)

    def test_missing_distro_fails_closed(self):
        self.grype("vulnerabilities.json", [], "")
        with self.assertRaises(ValueError):
            policy.evaluate(self.directory, 0)

    def test_empty_rpm_catalog_fails_closed(self):
        self.write("sbom.syft.json", {"distro": {"id": "fedora", "versionID": "45"}, "artifacts": []})
        with self.assertRaises(ValueError):
            policy.evaluate(self.directory, 0)

    def test_scanner_error_fails_closed(self):
        with self.assertRaises(ValueError):
            policy.evaluate(self.directory, 1)


if __name__ == "__main__":
    unittest.main()
