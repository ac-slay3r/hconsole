#!/usr/bin/env python3
"""Run the bundled model with local ai-edge-litert, numpy and Pillow on CPU.

Pass a local copy of MediaPipe's public `business-person.png`. No downloads
are made by this test; it does not exercise Android's bitmap or JNI path.
"""
import argparse
import hashlib
from pathlib import Path
import zipfile

ASSETS = Path(__file__).resolve().parents[2] / "android/app/src/main/assets/vision"
MODEL = ASSETS / "efficientdet_lite0_detection.tflite"
SHA256 = "33a3b622c7cac0762f96089353cd61495f3e993968d133af7871bfc2d5396704"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("public_person_image", type=Path)
    fixture = parser.parse_args().public_person_image
    assert MODEL.is_file(), "Pinned detector asset is missing"
    assert hashlib.sha256(MODEL.read_bytes()).hexdigest() == SHA256, "Model hash mismatch"
    assert not zipfile.is_zipfile(MODEL), "Expected the raw model, without associated files"
    from ai_edge_litert.interpreter import Interpreter
    import numpy as np
    from PIL import Image

    interpreter = Interpreter(model_path=str(MODEL), num_threads=2)
    interpreter.allocate_tensors()
    inputs = interpreter.get_input_details()
    outputs = interpreter.get_output_details()
    def spec(tensor):
        return tensor["name"], list(tensor["shape"]), tensor["dtype"]

    assert [spec(t) for t in inputs] == [("serving_default_images:0", [1, 320, 320, 3], np.uint8)]
    assert [spec(t) for t in outputs] == [
        ("StatefulPartitionedCall:3", [1, 25, 4], np.float32),
        ("StatefulPartitionedCall:2", [1, 25], np.float32),
        ("StatefulPartitionedCall:1", [1, 25], np.float32),
        ("StatefulPartitionedCall:0", [1], np.float32),
    ]

    def infer(image):
        interpreter.set_tensor(inputs[0]["index"], np.asarray(image, dtype=np.uint8)[None, ...])
        interpreter.invoke()
        return [interpreter.get_tensor(t["index"])[0] for t in outputs]

    blank = Image.new("RGB", (320, 320))
    _, blank_classes, blank_scores, blank_count = infer(blank)
    assert np.isfinite(blank_count) and blank_count == int(blank_count) and 0 <= blank_count <= 25
    assert not any(blank_classes[i] == 0 and blank_scores[i] >= 0.5 for i in range(int(blank_count))), (
        "Blank negative unexpectedly produced a Person above threshold"
    )
    with Image.open(fixture) as source:
        image = source.convert("RGB")
        scale = 320 / max(image.size)
        width, height = (max(1, int(dim * scale + 0.5)) for dim in image.size)
        blank.paste(image.resize((width, height), Image.Resampling.BILINEAR),
                    ((320 - width) // 2, (320 - height) // 2))
    boxes, classes, scores, count = infer(blank)
    assert np.isfinite(count) and count == int(count) and 1 <= count <= 25
    person = [i for i in range(int(count)) if classes[i] == 0 and scores[i] >= 0.5]
    assert person, "The public positive did not contain class 0 above threshold"
    box = boxes[person[0]]
    assert np.isfinite(box).all() and box[0] < box[2] and box[1] < box[3]
    print(f"PASS: pinned model SHA-256, CPU tensor contract, blank=0 Persons ({int(blank_count)} raw candidates), "
          f"positive Person score={scores[person[0]]:.3f}")


if __name__ == "__main__":
    main()
