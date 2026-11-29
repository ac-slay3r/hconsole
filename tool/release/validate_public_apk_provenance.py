#!/usr/bin/env python3
"""Reinspect every public APK using an explicit trusted, pinned toolchain."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import platform
import re
import stat
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path, PurePosixPath
from typing import Any

import double_build_manifest
import inspect_public_apk as inspector
import play_build_binding as build_binding
import public_build_binding
import validate_evidence_archive
import verify_license_reviews

REVIEWED_ROOT = Path(__file__).resolve().parents[2]
REVIEWED_POLICY = REVIEWED_ROOT / "tool/release/release_contract.json"
REVIEWED_EXPECTATIONS_POLICY = REVIEWED_ROOT / "tool/release/full_release_policy.json"
SHA256 = re.compile(r"^[0-9a-f]{64}$")
MAX_JSON_BYTES = 2 * 1024 * 1024


class ProvenanceError(ValueError):
    pass


def exact(value: Any, keys: set[str]) -> dict[str, Any]:
    if not isinstance(value, dict) or set(value) != keys:
        raise ProvenanceError(f"schema: release_contract.json / trusted-toolchain.json / release-evidence/rebuild-comparison.json: expected object with exact keys {sorted(keys)}")
    return value


def strict_string(value: Any) -> str:
    if not isinstance(value, str) or not value or value.strip() != value:
        raise ProvenanceError("schema: release_contract.json / trusted-toolchain.json: expected nonempty trimmed string")
    return value


def is_within(path: Path, parent: Path) -> bool:
    try:
        path.relative_to(parent)
        return True
    except ValueError:
        return False


def regular_file(path: Path) -> Path:
    try:
        if stat.S_ISLNK(path.lstat().st_mode):
            raise ProvenanceError(f"file: {path}: symlink forbidden")
        result = path.resolve(strict=True)
    except OSError as error:
        raise ProvenanceError(f"file: {path}: cannot resolve existing file: {error}") from error
    if not result.is_file() or result.is_symlink():
        raise ProvenanceError(f"file: {path}: not a regular file")
    return result


def directory(path: Path) -> Path:
    try:
        if stat.S_ISLNK(path.lstat().st_mode):
            raise ProvenanceError(f"directory: {path}: symlink forbidden")
        result = path.resolve(strict=True)
    except OSError as error:
        raise ProvenanceError(f"directory: {path}: cannot resolve existing directory: {error}") from error
    if not result.is_dir():
        raise ProvenanceError(f"directory: {path}: not a directory")
    return result


def child_file(root: Path, relative: str, *, executable: bool = False) -> Path:
    path = PurePosixPath(relative)
    if path.is_absolute() or not path.parts or "." in path.parts or ".." in path.parts:
        raise ProvenanceError(f"toolchain path: {relative}: invalid relative path")
    candidate = root
    try:
        for part in path.parts:
            candidate /= part
            if stat.S_ISLNK(candidate.lstat().st_mode):
                raise ProvenanceError(f"toolchain path: {relative}: symlink forbidden")
        resolved = candidate.resolve(strict=True)
    except OSError as error:
        raise ProvenanceError(f"toolchain path: {relative}: missing or unreadable file: {error}") from error
    if not is_within(resolved, root) or not resolved.is_file():
        raise ProvenanceError(f"toolchain path: {relative}: not a contained regular file")
    if executable and not os.access(resolved, os.X_OK):
        raise ProvenanceError(f"toolchain path: {relative}: not executable")
    return resolved


def child_directory(root: Path, relative: str) -> Path:
    path = PurePosixPath(relative)
    if path.is_absolute() or not path.parts or "." in path.parts or ".." in path.parts:
        raise ProvenanceError(f"toolchain path: {relative}: invalid relative directory path")
    candidate = root
    try:
        for part in path.parts:
            candidate /= part
            if stat.S_ISLNK(candidate.lstat().st_mode):
                raise ProvenanceError(f"toolchain path: {relative}: symlink forbidden")
        resolved = candidate.resolve(strict=True)
    except OSError as error:
        raise ProvenanceError(f"toolchain path: {relative}: missing or unreadable directory: {error}") from error
    if not is_within(resolved, root) or not resolved.is_dir():
        raise ProvenanceError(f"toolchain path: {relative}: not a contained directory")
    return resolved


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    try:
        with regular_file(path).open("rb") as stream:
            for block in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(block)
    except OSError as error:
        raise ProvenanceError(f"hash: {path}: cannot read file: {error}") from error
    return digest.hexdigest()


def sha256_tree(path: Path) -> str:
    """Hash names, types, executable bits and bytes in a runtime directory."""
    root = directory(path)
    digest = hashlib.sha256()
    try:
        entries = sorted(root.rglob("*"), key=lambda entry: entry.relative_to(root).as_posix())
        for entry in entries:
            relative = entry.relative_to(root).as_posix().encode("utf-8")
            mode = entry.lstat().st_mode
            executable = b"1" if mode & 0o111 else b"0"
            if stat.S_ISDIR(mode):
                record = b"D\0" + relative + b"\0" + executable + b"\n"
            elif stat.S_ISREG(mode):
                record = (
                    b"F\0" + relative + b"\0" + executable + b"\0"
                    + hashlib.sha256(entry.read_bytes()).hexdigest().encode("ascii") + b"\n"
                )
            elif stat.S_ISLNK(mode):
                target = os.readlink(entry).encode("utf-8")
                try:
                    resolved = entry.resolve(strict=True)
                except FileNotFoundError:
                    resolved = None
                if resolved is not None and not resolved.is_file():
                    raise ProvenanceError(f"runtime tree: {entry}: link target is not a file")
                target_digest = (
                    b"missing"
                    if resolved is None
                    else hashlib.sha256(resolved.read_bytes()).hexdigest().encode("ascii")
                )
                record = b"L\0" + relative + b"\0" + target + b"\0" + target_digest + b"\n"
            else:
                raise ProvenanceError(f"runtime tree: {entry}: unsupported file type")
            digest.update(record)
    except (OSError, UnicodeError) as error:
        raise ProvenanceError(f"runtime tree: {path}: unreadable entry or invalid filename: {error}") from error
    return digest.hexdigest()


def load_json(path: Path) -> dict[str, Any]:
    path = regular_file(path)
    try:
        raw = path.read_bytes()
        if not raw or len(raw) > MAX_JSON_BYTES or b"\x00" in raw:
            raise ProvenanceError(f"JSON: {path}: empty, oversized or NUL-containing input")
        value = json.loads(raw.decode("utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        raise ProvenanceError(f"JSON: {path}: unreadable or invalid UTF-8 JSON: {error}") from error
    if not isinstance(value, dict):
        raise ProvenanceError(f"JSON: {path}: expected object")
    return value


def package_revision(root: Path, relative: str, expected: str) -> None:
    path = child_file(root, relative)
    try:
        lines = path.read_text(encoding="ascii").splitlines()
    except (OSError, UnicodeError) as error:
        raise ProvenanceError(f"toolchain revision: {path}: unreadable ASCII source.properties: {error}") from error
    matches = [line for line in lines if line.startswith("Pkg.Revision=")]
    if matches != [f"Pkg.Revision={expected}"]:
        raise ProvenanceError(f"toolchain revision: {path}: expected Pkg.Revision={expected}")


def public_tool_policy(policy_path: Path = REVIEWED_POLICY) -> dict[str, Any]:
    policy = load_json(policy_path)
    try:
        value = exact(
            policy["publicInspectionTools"],
            {
                "platform",
                "buildToolsRevision",
                "commandLineToolsRevision",
                "tools",
                "runtimeTrees",
                "provenance",
            },
        )
        tools = exact(value["tools"], {"aapt", "apkanalyzer", "apksigner"})
        result = {
            name: exact(record, {"path", "sha256"}) for name, record in tools.items()
        }
        runtime_trees = exact(
            value["runtimeTrees"],
            {"androidBuildTools", "androidCommandLineTools", "javaBinaries", "javaLibraries", "javaConfiguration"},
        )
        tree_records = {
            name: exact(record, {"root", "path", "sha256"})
            for name, record in runtime_trees.items()
        }
    except (KeyError, TypeError) as error:
        raise ProvenanceError(f"tool policy: {policy_path}: missing or malformed publicInspectionTools fields: {error}") from error
    if value["platform"] != f"{sys.platform}-{platform.machine()}":
        raise ProvenanceError(f"tool policy: {policy_path}: host platform mismatch")
    for record in result.values():
        strict_string(record["path"])
        if SHA256.fullmatch(strict_string(record["sha256"])) is None:
            raise ProvenanceError(f"tool policy: {policy_path}: invalid tool SHA-256")
    expected_roots = {
        "androidBuildTools": "android-sdk",
        "androidCommandLineTools": "android-sdk",
        "javaBinaries": "jdk",
        "javaLibraries": "jdk",
        "javaConfiguration": "jdk",
    }
    for name, record in tree_records.items():
        if record["root"] != expected_roots[name]:
            raise ProvenanceError(f"tool policy: {policy_path}: runtime root mismatch for {name}")
        strict_string(record["path"])
        if SHA256.fullmatch(strict_string(record["sha256"])) is None:
            raise ProvenanceError(f"tool policy: {policy_path}: invalid runtime SHA-256 for {name}")
    return value


def resolve_toolchain(
    manifest_path: Path,
    asset_directory: Path,
    policy_path: Path = REVIEWED_POLICY,
) -> dict[str, Path]:
    anchored = public_tool_policy(policy_path)
    tool_paths = {name: record["path"] for name, record in anchored["tools"].items()}
    manifest_file = regular_file(manifest_path)
    assets = directory(asset_directory)
    if is_within(manifest_file, assets):
        raise ProvenanceError(f"toolchain: {manifest_file}: manifest must be outside asset directory")
    manifest = exact(
        load_json(manifest_file),
        {
            "schema",
            "root",
            "javaRoot",
            "buildToolsRevision",
            "commandLineToolsRevision",
            "tools",
            "runtimeTrees",
        },
    )
    if (
        manifest["schema"] != 1
        or manifest["buildToolsRevision"] != anchored["buildToolsRevision"]
        or manifest["commandLineToolsRevision"] != anchored["commandLineToolsRevision"]
        or manifest["tools"] != anchored["tools"]
        or manifest["runtimeTrees"] != anchored["runtimeTrees"]
    ):
        raise ProvenanceError(f"toolchain: {manifest_file}: schema, revisions, tools or runtime pins differ from reviewed policy")
    raw_root = Path(strict_string(manifest["root"]))
    raw_java_root = Path(strict_string(manifest["javaRoot"]))
    if not raw_root.is_absolute() or not raw_java_root.is_absolute():
        raise ProvenanceError(f"toolchain: {manifest_file}: SDK and JDK roots must be absolute")
    root = directory(raw_root)
    java_root = directory(raw_java_root)
    if is_within(root, assets) or is_within(assets, root):
        raise ProvenanceError(f"toolchain: {manifest_file}: SDK and assets overlap")
    if is_within(java_root, assets) or is_within(assets, java_root):
        raise ProvenanceError(f"toolchain: {manifest_file}: JDK and assets overlap")
    package_revision(
        root,
        f"build-tools/{anchored['buildToolsRevision']}/source.properties",
        anchored["buildToolsRevision"],
    )
    package_revision(
        root,
        str(PurePosixPath(tool_paths["apkanalyzer"]).parents[1] / "source.properties"),
        anchored["commandLineToolsRevision"],
    )
    tools = exact(manifest["tools"], set(tool_paths))
    resolved: dict[str, Path] = {}
    for name, relative in tool_paths.items():
        entry = exact(tools[name], {"path", "sha256"})
        if entry["path"] != relative or SHA256.fullmatch(strict_string(entry["sha256"])) is None:
            raise ProvenanceError(f"toolchain: {manifest_file}: invalid path or digest for {name}")
        tool = child_file(root, relative, executable=True)
        if sha256_file(tool) != entry["sha256"]:
            raise ProvenanceError(f"toolchain hash: {tool}: digest mismatch")
        resolved[name] = tool
    roots = {"android-sdk": root, "jdk": java_root}
    for record in anchored["runtimeTrees"].values():
        runtime = child_directory(roots[record["root"]], record["path"])
        if sha256_tree(runtime) != record["sha256"]:
            raise ProvenanceError(f"toolchain runtime: {runtime}: tree digest mismatch")
    child_file(java_root, "bin/java", executable=True)
    resolved["javaHome"] = java_root
    return resolved


def canonical(value: dict[str, Any]) -> bytes:
    return (json.dumps(value, sort_keys=True, separators=(",", ":")) + "\n").encode()


def read_archive_json(archive: tarfile.TarFile, name: str) -> tuple[dict[str, Any], bytes]:
    try:
        member = archive.getmember(name)
    except KeyError as error:
        raise ProvenanceError(f"archive JSON: {name}: missing member") from error
    if not member.isfile() or member.size <= 0 or member.size > MAX_JSON_BYTES:
        raise ProvenanceError(f"archive JSON: {name}: not a regular file or invalid size")
    stream = archive.extractfile(member)
    if stream is None:
        raise ProvenanceError(f"archive JSON: {name}: cannot read member")
    raw = stream.read(member.size + 1)
    if len(raw) != member.size or b"\x00" in raw:
        raise ProvenanceError(f"archive JSON: {name}: truncated or NUL-containing member")
    try:
        value = json.loads(raw.decode("utf-8"))
    except (UnicodeError, json.JSONDecodeError) as error:
        raise ProvenanceError(f"archive JSON: {name}: invalid JSON or UTF-8: {error}") from error
    if not isinstance(value, dict) or canonical(value) != raw:
        raise ProvenanceError(f"archive JSON: {name}: not canonical JSON object")
    return value, raw


def validate_provenance(
    archive_path: Path,
    asset_directory: Path,
    expected_path: Path,
    signer: str,
    trusted_toolchain: Path,
    source_root: Path,
    tool_policy: Path = REVIEWED_POLICY,
    inspection_log: Path | None = None,
    *,
    double_build_manifest_path: Path | None = None,
) -> None:
    assets = directory(asset_directory)
    archive_file = regular_file(archive_path)
    if archive_file != regular_file(assets / "hermes-console-release-evidence.tar.gz"):
        raise ProvenanceError(f"archive selection: {archive_file}: not the public asset archive")
    expected_file = regular_file(expected_path)
    if is_within(expected_file, assets) or SHA256.fullmatch(signer) is None:
        raise ProvenanceError(f"expectations: {expected_file}: must be outside assets and signer must be SHA-256")
    validate_evidence_archive.validate(archive_file)
    tools = resolve_toolchain(trusted_toolchain, assets, tool_policy)
    expected = inspector.expected_facts(expected_file)
    contract = inspector.reviewed_contract(tool_policy)
    if signer != contract["certificateSha256"]:
        raise ProvenanceError(f"signer policy: {tool_policy}: signer policy does not match the reviewed contract")
    if expected["package"] != contract["packageId"]:
        raise ProvenanceError(f"expectations: {expected_file}: APK package expectation does not match the reviewed contract")
    if contract["displayName"] is not None and expected["label"] != contract["displayName"]:
        raise ProvenanceError(f"expectations: {expected_file}: APK label expectation does not match the reviewed contract")
    selected = None
    selected_artifacts = {}
    if double_build_manifest_path is not None:
        manifest_file = regular_file(double_build_manifest_path)
        if is_within(manifest_file, assets):
            raise ProvenanceError("selected private build manifest must be outside public assets")
        try:
            selected = double_build_manifest.validate_output(
                manifest_file, source_root, "direct-public", expected_signer_sha256=signer
            )
        except double_build_manifest.ManifestError as error:
            raise ProvenanceError("selected private build manifest or build output did not validate") from error
        source, inputs = selected["source"], selected["inputs"]
        selected_artifacts = {entry["name"]: entry for entry in selected["replicas"]["a"]["artifacts"]}
    else:
        try:
            source, inputs = build_binding.source_and_inputs(source_root)
        except build_binding.BindingError as error:
            raise ProvenanceError(f"source binding: {source_root}: source/input identity rejected: {error}") from error
    with tarfile.open(archive_file, mode="r:gz") as archive:
        rebuild, rebuild_bytes = read_archive_json(
            archive, "release-evidence/rebuild-comparison.json"
        )
        if selected is not None and hashlib.sha256(rebuild_bytes).hexdigest() != selected["comparison"]["sha256"]:
            raise ProvenanceError("archived rebuild comparison differs from selected private build")
        try:
            rebuild_artifacts = {
                exact(item, {"name", "byteIdentical", "firstSha256", "secondSha256"})[
                    "name"
                ]: item
                for item in rebuild["artifacts"]
            }
        except (KeyError, TypeError) as error:
            raise ProvenanceError(f"rebuild: {'release-evidence/rebuild-comparison.json'}: malformed artifact records: {error}") from error
        if set(rebuild_artifacts) != set(public_build_binding.PUBLIC_APKS):
            raise ProvenanceError(f"rebuild: {'release-evidence/rebuild-comparison.json'}: artifact set mismatch")
        for name, abi in public_build_binding.PUBLIC_APKS.items():
            artifact = regular_file(assets / name)
            artifact_sha256 = inspector.sha256_file(artifact)
            if selected is not None:
                selected_entry = selected_artifacts[name]
                if selected_entry["size"] != artifact.stat().st_size or selected_entry["sha256"] != artifact_sha256:
                    raise ProvenanceError(f"{name}: APK differs from replica A of selected private build")
            rebuild_artifact = rebuild_artifacts[name]
            if (
                rebuild_artifact["byteIdentical"] is not True
                or rebuild_artifact["firstSha256"] != artifact_sha256
                or rebuild_artifact["secondSha256"] != artifact_sha256
            ):
                raise ProvenanceError(f"rebuild: {'release-evidence/rebuild-comparison.json'}: {name}: not byte-identical to both recorded hashes")
            prefix = f"release-evidence/artifacts/full/{Path(name).stem}"
            archived_facts, facts_bytes = read_archive_json(
                archive, f"{prefix}/public-apk-facts.json"
            )
            try:
                environment = {
                    "HOME": "/nonexistent",
                    "JAVA_HOME": str(tools["javaHome"]),
                    "LANG": "C.UTF-8",
                    "LC_ALL": "C.UTF-8",
                    "PATH": f"{tools['javaHome'] / 'bin'}:/usr/bin:/bin",
                }
                if inspection_log is not None:
                    environment["INSPECTION_LOG"] = str(inspection_log)
                fresh = inspector.inspect(
                    artifact,
                    expected,
                    name,
                    abi,
                    signer,
                    contract["acceptedPredecessorCertificateSha256"],
                    contract["predecessorCapabilities"],
                    contract["verificationMinSdkVersion"],
                    contract["releaseFlags"],
                    tools["aapt"],
                    tools["apkanalyzer"],
                    tools["apksigner"],
                    environment=environment,
                )
            except (inspector.InspectionError, OSError, ValueError) as error:
                raise ProvenanceError(f'APK inspection: {artifact}: {str(error) or "APK inspection failed"}') from error
            if set(archived_facts) != inspector.FACT_KEYS or inspector.canonical(fresh) != facts_bytes:
                raise ProvenanceError(f"APK facts: {prefix + '/public-apk-facts.json'}: archived APK facts differ from fresh inspection")
            try:
                review, _ = read_archive_json(
                    archive, f"{prefix}/fullRelease.license-review.json"
                )
                sbom, _ = read_archive_json(archive, f"{prefix}/fullRelease.cdx.json")
                source_assets, _ = read_archive_json(
                    archive, f"{prefix}/source-assets.json"
                )
                artifact_inventory, _ = read_archive_json(
                    archive, f"{prefix}/fullRelease.artifact.json"
                )
                verify_license_reviews.validate_documents(
                    review,
                    sbom,
                    source_assets,
                    artifact_inventory,
                    expected_fingerprint=inputs["buildInputsSha256"],
                    expected_commit=source["commit"],
                    artifact=artifact,
                    artifact_sha256=artifact_sha256,
                )
            except (KeyError, verify_license_reviews.LicenseError) as error:
                raise ProvenanceError(f"license evidence: {prefix + '/fullRelease.license-review.json and companion inventories'}: {error}") from error



def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check-toolchain", action="store_true")
    parser.add_argument("--trusted-toolchain", type=Path, required=True)
    parser.add_argument("--asset-directory", type=Path, required=True)
    parser.add_argument("--archive", type=Path)
    parser.add_argument("--double-build-manifest", type=Path,
                        help="retained owner-private manifest required by the final publication gate")
    args = parser.parse_args()
    try:
        if args.check_toolchain:
            if args.archive is not None or args.double_build_manifest is not None:
                raise ProvenanceError("arguments: --archive and --double-build-manifest are forbidden with --check-toolchain")
            resolve_toolchain(args.trusted_toolchain, args.asset_directory)
            message = "Trusted Android toolchain validation passed."
        else:
            if args.archive is None:
                raise ProvenanceError(f"arguments: {'--archive'}: required for provenance validation")
            signer = inspector.reviewed_contract(REVIEWED_POLICY)["certificateSha256"]
            with tempfile.TemporaryDirectory(prefix="hermes-public-expectations-") as temporary:
                expected = Path(temporary) / "full-release-expectations.json"
                result = subprocess.run(
                    [
                        sys.executable,
                        str(REVIEWED_ROOT / "tool/release/write_full_expectations.py"),
                        "--pubspec",
                        str(REVIEWED_ROOT / "pubspec.yaml"),
                        "--gradle",
                        str(REVIEWED_ROOT / "android/app/build.gradle.kts"),
                        "--manifest",
                        str(REVIEWED_ROOT / "android/app/src/main/AndroidManifest.xml"),
                        "--policy",
                        str(REVIEWED_EXPECTATIONS_POLICY),
                        "--output",
                        str(expected),
                    ],
                    check=False,
                    capture_output=True,
                    timeout=30,
                )
                if result.returncode != 0:
                    raise ProvenanceError(f"expectations: {'pubspec.yaml / AndroidManifest.xml / full_release_policy.json'}: generation failed")
                validate_provenance(
                    args.archive,
                    args.asset_directory,
                    expected,
                    signer,
                    args.trusted_toolchain,
                    REVIEWED_ROOT,
                    double_build_manifest_path=args.double_build_manifest,
                )
            message = "Public APK provenance validation passed."
            if args.double_build_manifest is None:
                message += " Selected private build not checked; this is not the final publication gate."
    except (OSError, ProvenanceError, inspector.InspectionError, subprocess.TimeoutExpired, tarfile.TarError) as error:
        detail = str(error)
        suffix = f": {detail}" if detail else ""
        print(f"ERROR: public APK provenance validation failed{suffix}.", file=sys.stderr)
        return 1
    print(message)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
