#!/usr/bin/env python3
"""Run production object-library code against disposable files on the host JVM.

Invoke with ~/.local/bin/android-dev python3 tool/qa/test_vision_object_library.py.
The only Android stub supplies Context.noBackupFilesDir; file I/O and scoring are real.
"""
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import xml.etree.ElementTree as ET

from test_app_lock_commit import CACHE, artifact

ROOT = Path(__file__).resolve().parents[2]
VISION = ROOT / "android/app/src/main/kotlin/com/hermesagent/hermes_android/vision"


def main():
    settings = (ROOT / "android/settings.gradle.kts").read_text()
    match = re.search(r'id\("org.jetbrains.kotlin.android"\) version "([^"]+)"', settings)
    if match is None:
        raise SystemExit("Cannot resolve the project's Kotlin compiler version")
    version = match[1]
    group = "org.jetbrains.kotlin"
    name = "kotlin-compiler-embeddable"
    dependencies = [artifact(group, name, version)]
    pom = ET.parse(artifact(group, name, version, "pom"))
    ns = {"m": "http://maven.apache.org/POM/4.0.0"}
    for dep in pom.findall("m:dependencies/m:dependency", ns):
        dependencies.append(artifact(*(dep.findtext(f"m:{key}", namespaces=ns) for key in (
            "groupId", "artifactId", "version"
        ))))
    annotations = sorted((CACHE / "org.jetbrains" / "annotations").glob("*/*/annotations-*.jar"))
    if not annotations:
        raise SystemExit("Missing cached JetBrains annotations")
    dependencies.append(annotations[-1])
    java_home = os.environ.get("JAVA_HOME")
    java = str(Path(java_home) / "bin/java") if java_home else shutil.which("java")
    if not java:
        raise SystemExit("Set JAVA_HOME to an existing JDK; no installation attempted")
    cp = os.pathsep.join(map(str, dependencies))
    sources = sorted(VISION.glob("VisionObjectLibrary*.kt")) + sorted(VISION.glob("VisionObjectMatch*.kt"))
    with tempfile.TemporaryDirectory(prefix="vision-object-library-jvm-") as output:
        subprocess.run([
            java, "-cp", cp, "org.jetbrains.kotlin.cli.jvm.K2JVMCompiler",
            "-no-stdlib", "-no-reflect", "-classpath", cp, "-d", output,
            *map(str, sources),
            str(ROOT / "tool/qa/VisionObjectLibraryContextStub.kt"),
            str(ROOT / "tool/qa/VisionObjectLibraryContractTest.kt"),
        ], check=True)
        subprocess.run([
            java, "-Djava.io.tmpdir=" + output, "-cp", output + os.pathsep + cp,
            "com.hermesagent.hermes_android.vision.VisionObjectLibraryContractTestKt",
        ], check=True)


if __name__ == "__main__":
    main()
