import importlib.util
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location("policy", "scripts/evaluate-scan.py")
policy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(policy)

OBJECT = "/sysroot/ostree/repo/objects/aa/" + "b" * 62 + ".file"
OWNER = "podman\t5:6.2.1-1.fc45.x86_64\tFedora Project"


def match(severity, fix, paths=("/test",), kind="go-module", name="example", version="1"):
    return {
        "vulnerability": {"id": "CVE-fixture", "severity": severity,
                          "fix": {"state": fix, "versions": ["2"]}},
        "artifact": {"name": name, "version": version, "type": kind,
                     "locations": [{"path": path} for path in paths]},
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
        self.grype("base-vulnerabilities.json", [match("High", "fixed", (OBJECT,))])
        self.grype("vulnerabilities.json", [])
        for name in ("sbom.cdx.json", "scan-coverage.txt", "govulncheck-tailscale.txt",
                     "govulncheck-tailscaled.txt", "tailscale-build.txt", "fedora-go-diagnostics.txt"):
            (self.directory / name).write_text("fixture")
        (self.directory / "rpm-inventory.tsv").write_text(OWNER + "\n")
        (self.directory / "rpm-file-owners.tsv").write_text("path\tname\tversion\tvendor\n/usr/bin/podman\t" + OWNER + "\n")
        (self.directory / "rpm-update-check.txt").write_text("DNF_EXIT_STATUS=0\n")

    def write(self, name, data):
        (self.directory / name).write_text(json.dumps(data))

    def grype(self, name, matches, distro="fedora"):
        self.write(name, {"distro": {"name": distro, "version": "45"}, "matches": matches})

    def test_pass(self):
        self.assertEqual(policy.evaluate(self.directory, 0), 0)

    def test_current_fedora_dependency_accepted(self):
        self.grype("vulnerabilities.json", [match("High", "fixed", ("/usr/bin/podman",))])
        self.assertEqual(policy.evaluate(self.directory, 0), 0)
        accepted = policy.load(self.directory / "accepted-upstream-vulnerabilities.json")["matches"]
        self.assertEqual(len(accepted), 1)
        self.assertIn("podman", accepted[0]["evidence"][0]["rpms"][0])

    def test_current_fedora_rpm_accepted(self):
        self.grype("vulnerabilities.json", [match("Critical", "fixed", ("/rpmdb",),
                   kind="rpm", name="podman", version="5:6.2.1-1.fc45")])
        self.assertEqual(policy.evaluate(self.directory, 0), 0)

    def test_inherited_ostree_object_accepted(self):
        self.grype("vulnerabilities.json", [match("High", "fixed", (OBJECT,))])
        self.assertEqual(policy.evaluate(self.directory, 0), 0)

    def test_same_dependency_different_path_blocks(self):
        self.grype("vulnerabilities.json", [match("High", "fixed", ("/usr/sbin/tailscaled",))])
        self.assertEqual(policy.evaluate(self.directory, 0), 23)

    def test_mixed_ownership_blocks(self):
        self.grype("vulnerabilities.json", [match("High", "fixed", ("/usr/bin/podman", "/test"))])
        self.assertEqual(policy.evaluate(self.directory, 0), 23)

    def test_available_update_or_repo_error_blocks(self):
        for status in (100, 1):
            with self.subTest(status=status):
                (self.directory / "rpm-update-check.txt").write_text(f"DNF_EXIT_STATUS={status}\n")
                with self.assertRaises(ValueError):
                    policy.evaluate(self.directory, 0)

    def test_missing_update_check_blocks(self):
        (self.directory / "rpm-update-check.txt").unlink()
        with self.assertRaises(OSError):
            policy.evaluate(self.directory, 0)

    def test_unknown_owner_blocks(self):
        (self.directory / "rpm-file-owners.tsv").write_text("path\tname\tversion\tvendor\n/usr/bin/podman\tbad\t0:1-1.x86_64\tFedora Project\n")
        with self.assertRaises(ValueError):
            policy.evaluate(self.directory, 0)

    def test_govulncheck_blocks(self):
        self.assertEqual(policy.evaluate(self.directory, 23), 23)

    def test_unfixed_and_medium_are_reported_but_not_blocked(self):
        self.grype("vulnerabilities.json", [match("High", "not-fixed"), match("Medium", "fixed")])
        self.assertEqual(policy.evaluate(self.directory, 0), 0)

    def test_missing_distro_fails_closed(self):
        self.grype("vulnerabilities.json", [], "")
        with self.assertRaises(ValueError):
            policy.evaluate(self.directory, 0)

    def test_ignored_matches_fail_closed(self):
        self.write("vulnerabilities.json", {"distro": {"name": "fedora", "version": "45"},
                   "matches": [], "ignoredMatches": [match("High", "fixed")]})
        with self.assertRaises(ValueError):
            policy.evaluate(self.directory, 0)

    def test_empty_rpm_catalog_fails_closed(self):
        self.write("sbom.syft.json", {"distro": {"id": "fedora", "versionID": "45"}, "artifacts": []})
        with self.assertRaises(ValueError):
            policy.evaluate(self.directory, 0)

    def run_cli(self, *args, data=""):
        return subprocess.run(
            [sys.executable, str(Path(policy.__file__).resolve()), *args],
            cwd=self.directory, input=data, text=True, capture_output=True,
            check=False,
        )

    def test_validate_sbom_reads_stdin(self):
        report = (self.directory / "sbom.syft.json").read_text()
        result = self.run_cli("validate-sbom", data=report)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Fedora 45", result.stdout)

    def test_invalid_stdin_fails_closed(self):
        result = self.run_cli("validate-sbom", data="not json")
        self.assertEqual(result.returncode, 1)
        self.assertIn("Scan evidence invalid", result.stderr)

    def test_finding_paths_reads_stdin_and_filters_paths(self):
        report = {"matches": [
            match("High", "fixed", ("/usr/bin/podman", "/../etc/passwd", "relative")),
            match("Medium", "fixed", ("/ignored",)),
        ]}
        result = self.run_cli("finding-paths", data=json.dumps(report))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "/usr/bin/podman\n")

    def test_cli_rejects_file_and_directory_arguments(self):
        for args in (
            ("validate-sbom", "../other.json"),
            ("finding-paths", "../other.json"),
            ("evaluate", "../other-directory", "0"),
        ):
            with self.subTest(args=args):
                result = self.run_cli(*args)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn("Expected validate-sbom", result.stderr)

    def test_cli_writes_fixed_reports_and_returns_blocked_status(self):
        result = self.run_cli("evaluate", "0")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.directory / "accepted-upstream-vulnerabilities.json").is_file())
        self.grype("vulnerabilities.json", [match("High", "fixed")])
        self.assertEqual(self.run_cli("evaluate", "0").returncode, 23)
        self.assertEqual(self.run_cli("evaluate", "1").returncode, 1)

    def test_scanner_error_fails_closed(self):
        with self.assertRaises(ValueError):
            policy.evaluate(self.directory, 1)


if __name__ == "__main__":
    unittest.main()
