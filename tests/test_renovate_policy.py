"""Regression checks for the dependency-update policy and custom extractors."""

import json
from pathlib import Path
import re
import unittest


ROOT = Path(__file__).resolve().parents[1]
CONFIG = json.loads((ROOT / "renovate.json").read_text())


class RenovatePolicyTests(unittest.TestCase):
    def test_merge_requires_pr_and_passing_checks(self):
        for key, expected in {
            "automerge": False,
            "automergeType": "pr",
            "platformAutomerge": False,
            "ignoreTests": False,
            "ignoreUnstable": True,
            "rebaseWhen": "behind-base-branch",
            "prCreation": "immediate",
        }.items():
            self.assertEqual(CONFIG[key], expected, key)

    def test_only_allowlisted_version_updates_automerge(self):
        allowed = {
            "tailscale/tailscale", "golang", "library/golang",
            "docker.io/library/golang", "golang.org/x/net", "github.com/pkg/sftp",
            "anchore/syft", "docker.io/anchore/syft", "anchore/grype",
            "docker.io/anchore/grype", "golang.org/x/vuln",
            "actions/checkout", "actions/upload-artifact", "sigstore/cosign-installer",
        }
        seen = set()
        for rule in CONFIG["packageRules"]:
            if rule.get("automerge"):
                self.assertEqual(set(rule["matchUpdateTypes"]), {"minor", "patch"})
                self.assertTrue(rule.get("groupName"))
                seen.update(rule["matchPackageNames"])
        self.assertEqual(seen, allowed)
        self.assertFalse(CONFIG["packageRules"][-1]["automerge"])
        self.assertTrue(CONFIG["packageRules"][-1]["dependencyDashboardApproval"])
        self.assertIn("digest", CONFIG["packageRules"][-1]["matchUpdateTypes"])

    def test_custom_extraction_and_paired_tailscale_pin(self):
        expected = {
            "tailscale/tailscale", "golang.org/x/net", "github.com/pkg/sftp",
            "docker.io/anchore/syft", "docker.io/anchore/grype",
            "docker.io/library/golang", "golang.org/x/vuln",
        }
        seen = set()
        for manager in CONFIG["customManagers"]:
            for path in manager["managerFilePatterns"]:
                source = (ROOT / path).read_text()
                for pattern in manager["matchStrings"]:
                    # Renovate uses JS/RE2 named capture syntax; Python uses (?P<.
                    for match in re.finditer(pattern.replace("(?<", "(?P<"), source):
                        data = match.groupdict()
                        name = data.get("depName") or manager["depNameTemplate"]
                        seen.add(name)
                        self.assertRegex(data["currentValue"], r"^v?\d+\.\d+\.\d+$")
                        if name == "tailscale/tailscale":
                            self.assertRegex(data["currentDigest"], r"^[a-f0-9]{40}$")
                            replacement = manager["autoReplaceStringTemplate"]
                            self.assertEqual(
                                replacement,
                                "ARG TAILSCALE_VERSION={{{newValue}}}\n"
                                "ARG TAILSCALE_COMMIT={{{newDigest}}}",
                            )
        self.assertEqual(seen, expected)

    def test_stable_tailscale_tags_only(self):
        rule = next(
            rule for rule in CONFIG["packageRules"]
            if rule.get("matchPackageNames") == ["tailscale/tailscale"]
            and "allowedVersions" in rule
        )
        self.assertTrue(rule["pinDigests"])
        pattern = rule["allowedVersions"][1:-1]
        for tag in ("v1.106.6", "v1.108.0", "v2.0.0"):
            self.assertRegex(tag, pattern)
        for tag in ("v1.107.0", "v1.108.0-rc.1", "v1.108.0-pre"):
            self.assertNotRegex(tag, pattern)


if __name__ == "__main__":
    unittest.main()
