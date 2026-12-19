#!/usr/bin/env python3
"""Run the private Vision Capture Store suite with the cached project Kotlin compiler.

Invoke with ~/.local/bin/android-dev python3 tool/qa/test_vision_capture_store.py.
Use --android-compile to compile only the store against the installed Android SDK.
No Gradle execution, network, Android device or real captures are used.
"""
import argparse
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
QA = ROOT / "tool/qa"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--android-compile", action="store_true")
    mode.add_argument("--case", help="Run one JVM contract case by its exact printed name")
    args = parser.parse_args()
    settings = (ROOT / "android/settings.gradle.kts").read_text()
    match = re.search(r'id\("org.jetbrains.kotlin.android"\) version "([^"]+)"', settings)
    if not match:
        raise SystemExit("Cannot resolve the project's Kotlin compiler version")
    version = match[1]
    group, compiler = "org.jetbrains.kotlin", "kotlin-compiler-embeddable"
    dependencies = [artifact(group, compiler, version)]
    pom = ET.parse(artifact(group, compiler, version, "pom"))
    ns = {"m": "http://maven.apache.org/POM/4.0.0"}
    for dependency in pom.findall("m:dependencies/m:dependency", ns):
        dependencies.append(artifact(*(dependency.findtext(f"m:{key}", namespaces=ns) for key in (
            "groupId", "artifactId", "version",
        ))))
    annotations = sorted((CACHE / "org.jetbrains" / "annotations").glob("*/*/annotations-*.jar"))
    if not annotations:
        raise SystemExit("Missing cached JetBrains annotations")
    classpath = os.pathsep.join(map(str, dependencies + annotations[-1:]))
    java_home = os.environ.get("JAVA_HOME")
    java = str(Path(java_home) / "bin/java") if java_home else shutil.which("java")
    if not java:
        raise SystemExit("Set JAVA_HOME to an existing JDK; no installation attempted")
    sources = [VISION / f"{name}.kt" for name in (
        "VisionCaptureStore", "VisionObjectLibrary", "VisionObjectLibraryWriteLease", "VisionObjectMatching",
    )]
    if args.android_compile:
        sdk = os.environ.get("ANDROID_HOME") or os.environ.get("ANDROID_SDK_ROOT")
        app_config = (ROOT / "android/app/build.gradle.kts").read_text()
        api = re.search(r"\bcompileSdk\s*=\s*(\d+)", app_config)
        if not sdk or not api:
            raise SystemExit("Cannot resolve the installed Android SDK and project's compile SDK")
        android_jar = Path(sdk) / "platforms" / f"android-{api[1]}" / "android.jar"
        if not android_jar.is_file():
            raise SystemExit(f"Missing installed SDK API {api[1]}; no installation attempted")
        compile_classpath = classpath + os.pathsep + str(android_jar)
    else:
        compile_classpath = classpath
        sources += [QA / "VisionObjectLibraryContextStub.kt", QA / "VisionCaptureStoreContractTest.kt"]
    with tempfile.TemporaryDirectory(prefix="vision-capture-jvm-") as output:
        subprocess.run([
            java, "-cp", classpath, "org.jetbrains.kotlin.cli.jvm.K2JVMCompiler",
            "-no-stdlib", "-no-reflect", "-jvm-target", "17", "-classpath", compile_classpath,
            "-d", output, *map(str, sources),
        ], check=True)
        if args.android_compile:
            print(f"VisionCaptureStore compiled against Android SDK API {api[1]}")
            return
        subprocess.run([
            java, "-Djava.io.tmpdir=" + output,
            "-cp", output + os.pathsep + classpath,
            "com.hermesagent.hermes_android.vision.VisionCaptureStoreContractTestKt",
            *(["--case", args.case] if args.case is not None else []),
        ], check=True)


if __name__ == "__main__":
    main()
