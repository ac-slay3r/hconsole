#!/usr/bin/env python3
"""Check merged or decoded Android manifest XML without release signing inputs."""

import argparse
import json
import sys
from pathlib import Path

from inspect_public_apk import (
    HCONSOLE_PACKAGE,
    InspectionError,
    parse_manifest,
    validate_manifest_policy,
)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", type=Path)
    args = parser.parse_args()
    try:
        policy = json.loads(Path(__file__).with_name("full_release_policy.json").read_text(encoding="utf-8"))
        manifest = parse_manifest(args.manifest.read_text(encoding="utf-8"))
        if manifest["package"] != HCONSOLE_PACKAGE:
            raise InspectionError(f"expected Android application ID {HCONSOLE_PACKAGE}")
        validate_manifest_policy(manifest, policy)
    except (OSError, ValueError, KeyError, TypeError) as error:
        print(f"ERROR: full Android manifest check failed: {error or 'invalid manifest or policy'}", file=sys.stderr)
        return 1
    print("Full Android manifest matches the permission and foreground-service policy; no retired Termux visibility.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
