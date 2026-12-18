#!/usr/bin/env python3
"""Compile the embedder against the real Android SDK and LiteRT AARs, without Gradle.

Run with ~/.local/bin/android-dev python3 tool/qa/test_vision_object_embedder_android.py.
Execute only the production pixel packing and vector math on a host JVM; Android
Bitmap/Canvas, asset loading and LiteRT JNI require a device test.
"""
import os
from pathlib import Path
import re
import subprocess
import tempfile
from xml.etree import ElementTree
from zipfile import ZipFile

from test_app_lock_commit import CACHE, ROOT, artifact

VISION = ROOT / "android/app/src/main/kotlin/com/hermesagent/hermes_android/vision"


def main():
    settings = (ROOT / "android/settings.gradle.kts").read_text()
    kotlin_match = re.search(r'id\("org.jetbrains.kotlin.android"\) version "([^"]+)"', settings)
    build = (ROOT / "android/app/build.gradle.kts").read_text()
    sdk_match = re.search(r"\bcompileSdk\s*=\s*(\d+)", build)
    assert kotlin_match and sdk_match, "Unable to resolve the checkout's Kotlin or SDK version"
    version, compile_sdk = kotlin_match[1], sdk_match[1]
    assert re.search(r'noCompress\s*\+=\s*"tflite"', build)
    group, compiler = "org.jetbrains.kotlin", "kotlin-compiler-embeddable"
    pom = ElementTree.parse(artifact(group, compiler, version, "pom"))
    ns = {"m": "http://maven.apache.org/POM/4.0.0"}
    kotlin = [artifact(group, compiler, version)]
    kotlin.extend(artifact(*(dep.findtext(f"m:{key}", namespaces=ns) for key in (
        "groupId", "artifactId", "version"
    ))) for dep in pom.findall("m:dependencies/m:dependency", ns))
    kotlin.append(sorted((CACHE / "org.jetbrains/annotations").glob("*/*/annotations-*.jar"))[-1])
    java = str(Path(os.environ["JAVA_HOME"]) / "bin/java")
    android = Path(os.environ["ANDROID_HOME"]) / f"platforms/android-{compile_sdk}/android.jar"
    assert android.is_file(), android
    with tempfile.TemporaryDirectory(prefix="vision-object-embedder-") as output:
        litert = []
        for name in ("litert", "litert-api"):
            with ZipFile(artifact("com.google.ai.edge.litert", name, "1.4.2", "aar")) as aar:
                jar = Path(output) / f"{name}.jar"
                jar.write_bytes(aar.read("classes.jar"))
                litert.append(jar)
        cp = os.pathsep.join(map(str, kotlin))
        result = str(Path(output) / "classes")
        subprocess.run([
            java, "-cp", cp, "org.jetbrains.kotlin.cli.jvm.K2JVMCompiler", "-no-stdlib", "-no-reflect",
            "-classpath", os.pathsep.join(map(str, [*kotlin, android, *litert])), "-d", result,
            str(VISION / "VisionObjectEmbedder.kt"), str(VISION / "VisionObjectEmbedderMath.kt"),
            str(ROOT / "tool/qa/VisionObjectEmbedderContractTest.kt"),
        ], check=True)
        print(f"PASS: compiled with Kotlin {version}, Android SDK {compile_sdk}, LiteRT 1.4.2", flush=True)
        subprocess.run([java, "-cp", result + os.pathsep + cp,
                        "com.hermesagent.hermes_android.vision.VisionObjectEmbedderContractTestKt"], check=True)


if __name__ == "__main__":
    main()
