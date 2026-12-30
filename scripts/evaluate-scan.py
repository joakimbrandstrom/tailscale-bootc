"""Validate scanner evidence and apply the release policy (no CVE exceptions)."""
import json
import sys
from pathlib import Path


def load(path):
    with open(path, encoding="utf-8") as file:
        return json.load(file)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def validate_sbom(path):
    sbom = load(path)
    distro = sbom["distro"]
    require(distro["id"] == "fedora" and bool(distro["versionID"]),
            "Syft did not identify a versioned Fedora OS")
    rpms = [artifact for artifact in sbom["artifacts"] if artifact["type"] == "rpm"]
    require(len(rpms) > 0, "Syft catalogued no RPM packages")
    print(f"Fedora {distro['versionID']}: {len(rpms)} RPM packages catalogued")
    return distro["versionID"]


def validate_grype(path, version):
    report = load(path)
    distro = report["distro"]
    require(distro["name"].lower() == "fedora" and distro["version"] == version,
            "Grype did not match the detected Fedora distribution")
    matches = report["matches"]
    require(isinstance(matches, list), "Missing Grype matches")
    require(not report.get("ignoredMatches"), "Grype unexpectedly ignored matches")
    for match in matches:
        vulnerability = match["vulnerability"]
        require(bool(vulnerability["id"]) and bool(vulnerability["severity"]),
                "Incomplete vulnerability result")
        require(isinstance(match["artifact"]["locations"], list), "Missing artifact locations")
    return matches


def blocking(matches):
    return [match for match in matches
            if match["vulnerability"]["severity"].lower() in {"high", "critical"}
            and match["vulnerability"]["fix"]["state"] == "fixed"]


def identity(match):
    vulnerability, artifact = match["vulnerability"], match["artifact"]
    return vulnerability["id"], artifact["name"], artifact["version"]


def evaluate(directory, go_status):
    require(go_status in {0, 23}, "Invalid Govulncheck exit status")
    candidate_version = validate_sbom(directory / "sbom.syft.json")
    base_version = validate_sbom(directory / "base-sbom.syft.json")
    require(candidate_version == base_version, "Candidate changed Fedora major version")
    base = validate_grype(directory / "base-vulnerabilities.json", base_version)
    final = validate_grype(directory / "vulnerabilities.json", candidate_version)
    for name in ("sbom.cdx.json", "rpm-inventory.tsv", "scan-coverage.txt",
                 "govulncheck-tailscale.txt", "govulncheck-tailscaled.txt", "tailscale-build.txt", "fedora-go-diagnostics.txt"):
        require((directory / name).stat().st_size > 0, f"Empty evidence: {name}")
    blocked = blocking(final)
    base_keys = {identity(match) for match in blocking(base)}
    print(f"Baseline: {len(blocking(base))} fixable HIGH/CRITICAL Grype matches")
    print(f"Candidate: {len(blocked)} fixable HIGH/CRITICAL Grype matches")
    print(f"Candidate matches also in baseline: {sum(identity(m) in base_keys for m in blocked)}")
    for match in blocked:
        v, a = match["vulnerability"], match["artifact"]
        paths = ", ".join(item.get("path", "?") for item in a["locations"])
        print(f"{v['id']} {v['severity']} {a['name']} {a['version']} -> {v['fix']['versions']} [{paths}]")
    print("Govulncheck: " + ("blocking findings" if go_status else "no blocking findings"))
    with open(directory / "blocking-vulnerabilities.json", "w", encoding="utf-8") as file:
        json.dump({"matches": blocked, "govulncheck_blocked": go_status == 23,
                   "base_blocking_matches": len(blocking(base)),
                   "policy": "fixable HIGH/CRITICAL Grype matches or Govulncheck findings"},
                  file, indent=2)
        file.write("\n")
    return 23 if blocked or go_status else 0


if __name__ == "__main__":
    try:
        if sys.argv[1] == "validate-sbom":
            validate_sbom(Path(sys.argv[2]))
        elif sys.argv[1] == "evaluate":
            sys.exit(evaluate(Path(sys.argv[2]), int(sys.argv[3])))
        else:
            raise ValueError("Unknown scanner evaluation command")
    except (ValueError, KeyError, TypeError, OSError) as exc:
        print(f"Scan evidence invalid: {exc}", file=sys.stderr)
        sys.exit(1)
