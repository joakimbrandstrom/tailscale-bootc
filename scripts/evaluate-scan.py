"""Validate scans and distinguish current upstream packages from local fixes."""
import json
import re
import sys
from pathlib import Path


def load(path):
    with open(path, encoding="utf-8") as file:
        return json.load(file)


def write(path, data):
    path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")


def require(condition, message):
    if not condition:
        raise ValueError(message)


def validate_sbom(sbom):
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


def high_risk(matches):
    return [match for match in matches
            if match["vulnerability"]["severity"].lower() in {"high", "critical"}]


def identity(match):
    vulnerability, artifact = match["vulnerability"], match["artifact"]
    return vulnerability["id"], artifact["type"], artifact["name"], artifact["version"]


def paths(match):
    return [location.get("path", "") for location in match["artifact"]["locations"]]


def valid_path(path):
    return (isinstance(path, str) and path.startswith("/")
            and not any(char in path for char in "\t\r\n\0")
            and ".." not in path.split("/"))


def finding_paths(report):
    """Emit only valid exact paths for RPM ownership checks."""
    matches = high_risk(report["matches"])
    return sorted({path for match in matches for path in paths(match) if valid_path(path)})


def read_inventory(directory):
    inventory = set()
    for line in (directory / "rpm-inventory.tsv").read_text().splitlines():
        name, version, vendor = line.split("\t")
        inventory.add((name, version, vendor))
    require(inventory, "No installed RPM inventory")
    return inventory


def read_owners(directory, inventory):
    owners = {}
    lines = (directory / "rpm-file-owners.tsv").read_text().splitlines()
    require(lines and lines[0] == "path\tname\tversion\tvendor", "Missing RPM ownership evidence")
    for line in lines[1:]:
        path, name, version, vendor = line.split("\t")
        require(valid_path(path), "Invalid RPM owner path")
        require((name, version, vendor) in inventory, "RPM owner is absent from candidate inventory")
        if vendor == "Fedora Project":
            owners.setdefault(path, set()).add(f"{name} {version}")
    return owners


def rpm_versions(nevra):
    # Inventory is epoch:version-release.arch; scanners may omit epoch/arch.
    evr = nevra.rsplit(".", 1)[0]
    return {nevra, evr, evr.removeprefix("0:")}


def upstream_evidence(match, base_paths, owners, inventory):
    artifact = match["artifact"]
    # Native RPM findings may point to the RPM database rather than payload
    # paths. Require the exact installed Fedora package version instead.
    if artifact["type"] == "rpm":
        for name, version, vendor in inventory:
            if (vendor == "Fedora Project" and name == artifact["name"]
                    and artifact["version"] in rpm_versions(version)):
                return [{"reason": "current Fedora RPM", "rpm": f"{name} {version}"}]
    evidence = []
    for path in paths(match):
        if not valid_path(path):
            return []
        if path in owners:
            evidence.append({"path": path, "reason": "current Fedora RPM",
                             "rpms": sorted(owners[path])})
        elif (re.fullmatch(r"/sysroot/ostree/repo/objects/[0-9a-f]{2}/[0-9a-f]{62}\.file", path)
              and (identity(match), path) in base_paths):
            evidence.append({"path": path, "reason": "exact inherited content-addressed OSTree object"})
        else:
            return []
    return evidence


def evaluate(directory, go_status):
    require(go_status in {0, 23}, "Invalid Govulncheck exit status")
    candidate_version = validate_sbom(load(directory / "sbom.syft.json"))
    base_version = validate_sbom(load(directory / "base-sbom.syft.json"))
    require(candidate_version == base_version, "Candidate changed Fedora major version")
    base = validate_grype(directory / "base-vulnerabilities.json", base_version)
    final = validate_grype(directory / "vulnerabilities.json", candidate_version)
    for name in ("sbom.cdx.json", "rpm-inventory.tsv", "scan-coverage.txt",
                 "govulncheck-tailscale.txt", "govulncheck-tailscaled.txt",
                 "tailscale-build.txt", "fedora-go-diagnostics.txt", "rpm-update-check.txt",
                 "rpm-file-owners.tsv"):
        require((directory / name).stat().st_size > 0, f"Empty evidence: {name}")
    freshness = (directory / "rpm-update-check.txt").read_text().splitlines()
    require(freshness[-1] == "DNF_EXIT_STATUS=0",
            "Fedora packages are not confirmed current; refresh/rebuild or resolve repository errors")
    inventory = read_inventory(directory)
    owners = read_owners(directory, inventory)
    base_paths = {(identity(match), path) for match in high_risk(base) for path in paths(match)}
    accepted, blocked = [], []
    for match in high_risk(final):
        evidence = upstream_evidence(match, base_paths, owners, inventory)
        if evidence:
            accepted.append({"match": match, "evidence": evidence})
        elif match["vulnerability"]["fix"]["state"] == "fixed":
            blocked.append(match)
    print(f"Baseline: {len(high_risk(base))} HIGH/CRITICAL Grype matches")
    print(f"Accepted upstream: {len(accepted)} HIGH/CRITICAL Grype matches")
    print(f"Blocking: {len(blocked)} fixable HIGH/CRITICAL Grype matches outside verified upstream packages")
    for entry in accepted:
        v, a = entry["match"]["vulnerability"], entry["match"]["artifact"]
        print(f"ACCEPTED UPSTREAM RISK: {v['id']} {v['severity']} {a['name']} {a['version']}")
    for match in blocked:
        v, a = match["vulnerability"], match["artifact"]
        print(f"BLOCKED: {v['id']} {v['severity']} {a['name']} {a['version']} -> {v['fix']['versions']} {paths(match)}")
    print("Govulncheck: " + ("blocking findings" if go_status else "no blocking findings"))
    write(directory / "accepted-upstream-vulnerabilities.json", {
        "policy": "Accept known risks in fully updated Fedora RPMs and exact inherited OSTree objects",
        "warning": "Accepted does not mean safe, not exploitable, or patched. DNF only checks available repository updates.",
        "matches": accepted,
    })
    write(directory / "blocking-vulnerabilities.json", {
        "matches": blocked, "govulncheck_blocked": go_status == 23,
        "accepted_upstream_matches": len(accepted),
        "policy": "Fixable HIGH/CRITICAL findings outside verified current Fedora packages, or Tailscale Govulncheck findings block",
    })
    return 23 if blocked or go_status else 0


def main(args):
    # The scanner passes JSON via stdin or runs in its designated evidence
    # directory. Never take a filename or directory from CLI arguments.
    if args == ["validate-sbom"]:
        validate_sbom(json.load(sys.stdin))
        return 0
    if args == ["finding-paths"]:
        for path in finding_paths(json.load(sys.stdin)):
            print(path)
        return 0
    if len(args) == 2 and args[0] == "evaluate":
        return evaluate(Path.cwd(), int(args[1]))
    raise ValueError("Expected validate-sbom, finding-paths, or evaluate GO_STATUS")


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (ValueError, KeyError, TypeError, OSError) as exc:
        print(f"Scan evidence invalid: {exc}", file=sys.stderr)
        sys.exit(1)
