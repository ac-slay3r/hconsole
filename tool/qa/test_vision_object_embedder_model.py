#!/usr/bin/env python3
"""Verify the exact bundled model and run the offline CPU inference calibration.

Pass the four original Wikimedia Commons JPEGs listed below. This test never
fetches files and does not exercise the Android Bitmap, mmap or JNI path.
"""
import argparse
import hashlib
from pathlib import Path
import struct

MODEL = (Path(__file__).resolve().parents[2]
         / "android/app/src/main/assets/vision/object_embedder.tflite")
MODEL_SHA256 = "bbbb4c51a55a53905af1daec995ca1aae355046f8839bb8c9f5ce9271394bc40"
# CC0: https://commons.wikimedia.org/wiki/File:Coffee_in_a_mug.jpg (Kurt Kaiser)
REFERENCE_SHA256 = "43e8da33690c6483a50dd2e013c1153c644e7d7ee7e09b7998e6b870df21fcaf"
# CC0: https://commons.wikimedia.org/wiki/File:Coffee_cup_seen_from_above.jpg (Pixel.la)
NEGATIVE_SHA256 = "351eb4ccac402eb1f683c741248b80f1efa195c85a247bd9abcdd15fb93ac681"
# CC BY-SA 4.0 (F. Riedelio):
# https://commons.wikimedia.org/wiki/File:Gray_espresso_cup_with_amaretto.jpg
ESPRESSO_EMPTY_SHA256 = "49e17d40128281dea6ce18b666febd817c1f1febf9e042d8daa78d583f7ad773"
# CC BY-SA 4.0 (F. Riedelio):
# https://commons.wikimedia.org/wiki/File:Gray_espresso_cup_with_amaretto_1.jpg
ESPRESSO_FILLED_SHA256 = "3fa9ecb2d2122a38bfa4b4601351aed22b2bb249709bed636b7fb0ebeab4231b"


class Table:
    """Read the fields used here from the pinned TFLite and TFLite Metadata schemas."""

    def __init__(self, data, pos=None):
        self.data = data
        self.pos = self.read("I", 0) if pos is None else pos

    def read(self, format_, pos):
        return struct.unpack_from("<" + format_, self.data, pos)[0]

    def field(self, index):
        vtable = self.pos - self.read("i", self.pos)
        slot = 4 + 2 * index
        offset = self.read("H", vtable + slot) if slot < self.read("H", vtable) else 0
        return self.pos + offset if offset else None

    def scalar(self, index, format_):
        pos = self.field(index)
        return self.read(format_, pos) if pos is not None else 0

    def vector(self, index):
        pos = self.field(index)
        if pos is None:
            return 0, 0
        pos += self.read("I", pos)
        return pos + 4, self.read("I", pos)

    def bytes(self, index):
        pos, size = self.vector(index)
        return self.data[pos:pos + size]

    def floats(self, index):
        pos, size = self.vector(index)
        return struct.unpack_from(f"<{size}f", self.data, pos)

    def table(self, index):
        pos = self.field(index)
        assert pos is not None
        return Table(self.data, pos + self.read("I", pos))

    def tables(self, index):
        pos, size = self.vector(index)
        return [Table(self.data, item + self.read("I", item))
                for item in range(pos, pos + size * 4, 4)]


def verify_model():
    assert MODEL.is_file(), "Pinned object embedder asset is missing"
    data = MODEL.read_bytes()
    assert len(data) == 4_117_670 and hashlib.sha256(data).hexdigest() == MODEL_SHA256
    assert data[4:8] == b"TFL3", "Expected a directly loadable TFLite FlatBuffer"
    root = Table(data)
    metadata_record, = [entry for entry in root.tables(6) if entry.bytes(0) == b"TFLITE_METADATA"]
    metadata = root.tables(4)[metadata_record.scalar(1, "I")].bytes(0)
    assert metadata[4:8] == b"M001"
    root = Table(metadata)
    author, version, license_ = root.bytes(4), root.bytes(2), root.bytes(5)
    assert author == b"MediaPipe" and version == b"1"
    assert b"Apache License. Version 2.0" in license_
    subgraph, = root.tables(3)
    image, = subgraph.tables(2)
    feature, = subgraph.tables(3)
    assert image.bytes(0) == b"image" and feature.bytes(0) == b"feature"
    content = image.table(3)
    assert content.scalar(0, "B") == 2  # ContentProperties.ImageProperties
    image_properties = content.table(1)
    assert image_properties.scalar(0, "B") == 1  # ColorSpaceType.RGB
    normalize, = image.tables(4)
    assert normalize.scalar(0, "B") == 1  # ProcessUnitOptions.NormalizationOptions
    options = normalize.table(1)
    assert options.floats(0) == (0.0,) and options.floats(1) == (255.0,)
    print("PASS: unchanged TFL3 bytes; MediaPipe v1 Apache-2.0; RGB mean=0, std=255")


def calibrate(reference, negative, espresso_empty, espresso_filled):
    from ai_edge_litert.interpreter import Interpreter
    import numpy as np
    from PIL import Image, ImageEnhance, ImageOps

    def photo(path, expected_sha256):
        assert hashlib.sha256(path.read_bytes()).hexdigest() == expected_sha256, path
        with Image.open(path) as source:
            return ImageOps.exif_transpose(source).convert("RGB")

    reference = photo(reference, REFERENCE_SHA256)
    negative = photo(negative, NEGATIVE_SHA256)
    espresso_empty = photo(espresso_empty, ESPRESSO_EMPTY_SHA256)
    espresso_filled = photo(espresso_filled, ESPRESSO_FILLED_SHA256)
    interpreter = Interpreter(model_path=str(MODEL), num_threads=2)
    interpreter.allocate_tensors()
    input_, = interpreter.get_input_details()
    output, = interpreter.get_output_details()
    assert (input_["name"], tuple(input_["shape"]), input_["dtype"]) == (
        "serving_default_inputs:0", (1, 224, 224, 3), np.float32)
    assert (output["name"], tuple(output["shape"]), output["dtype"]) == (
        "StatefulPartitionedCall:0", (1, 1024), np.float32)

    def embed(image):
        # Point-sampled bilinear scale, rather than Pillow's resize downsample prefilter.
        image = image.transform((224, 224), Image.Transform.AFFINE,
                                (image.width / 224, 0, 0, 0, image.height / 224, 0),
                                Image.Resampling.BILINEAR)
        values = np.asarray(image, dtype=np.float32)[None, ...] / 255.0
        interpreter.set_tensor(input_["index"], values)
        interpreter.invoke()
        raw = interpreter.get_tensor(output["index"])[0]
        assert np.isfinite(raw).all()
        norm = np.linalg.norm(raw.astype(np.float64))
        assert norm > 0
        unit = raw / norm
        assert abs(np.linalg.norm(unit) - 1.0) < 1e-6
        return unit

    def distance(left, right):
        return 1.0 - float(np.clip(np.dot(left, right), -1, 1))

    # The exact real object, seen in a reframed and darker variant of its photograph.
    w, h = reference.size
    variant = reference.crop((w // 10, h // 9, w * 9 // 10, h * 9 // 10))
    variant = ImageEnhance.Brightness(variant).enhance(0.76)
    ref = embed(reference)
    repeat = distance(ref, embed(reference))
    positive_distance = distance(ref, embed(variant))
    negative_distance = distance(ref, embed(negative))
    # This is what the raw model emits; production rejects a flat-color bitmap first.
    blank_distance = distance(ref, embed(Image.new("RGB", (224, 224))))
    espresso = embed(espresso_empty)
    same_object = distance(espresso, embed(espresso_filled))
    other_object = min(distance(espresso, ref), distance(espresso, embed(negative)))
    print(f"CPU 1-cosine: repeat={repeat:.6f}, same-object variant={positive_distance:.6f}, "
          f"different coffee cup={negative_distance:.6f}, raw blank={blank_distance:.6f}")
    print(f"CPU 1-cosine: second photo of the same espresso cup={same_object:.6f}, "
          f"nearest different coffee cup={other_object:.6f}")
    assert repeat < 1e-6
    assert positive_distance < negative_distance < blank_distance
    # A fixture-specific operating point, not a measured generalization bound.
    assert max(positive_distance, same_object) < 0.30 < min(negative_distance, other_object)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reference", type=Path, nargs="?")
    parser.add_argument("negative", type=Path, nargs="?")
    parser.add_argument("espresso_empty", type=Path, nargs="?")
    parser.add_argument("espresso_filled", type=Path, nargs="?")
    args = parser.parse_args()
    fixtures = (args.reference, args.negative, args.espresso_empty, args.espresso_filled)
    if any(fixtures) and not all(fixtures):
        parser.error("Provide all four JPEGs or none (metadata-only check)")
    verify_model()
    if all(fixtures):
        calibrate(*fixtures)


if __name__ == "__main__":
    main()
