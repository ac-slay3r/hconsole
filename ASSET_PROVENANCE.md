# Asset provenance

This file records the origin, redistribution terms and reproducible SHA-256
digests for assets maintained by Hermes Console. It does not grant rights in
third-party names or trademarks.

## Voice Studio starter reference

`assets/voice_starters/field_notes.wav` is an original, machine-generated
speech reference for hconsole, distributed under the project's `GPL-3.0-only`
terms to the extent rights apply. The first-party script is:

> Morning light fell across the workbench. I checked the map, packed a blue pencil, and walked toward the river.

It was synthesized locally with the generic US English formant voice `en-us`
of [eSpeak](https://espeak.sourceforge.net/) 1.48.15, not a recording or
likeness of an identified person. No microphone, external speech service,
MBROLA voice or Pocket TTS speaker example was used.
Jonathan Duddington, eSpeak's project administrator, confirmed on July 1, 2009
that generated WAVs are outside eSpeak's GPL and may be used freely, and
confirmed on April 4, 2013 that this includes commercial use of output from
non-MBROLA voices ([upstream discussion](https://sourceforge.net/p/espeak/discussion/538920/thread/c6944a60/)).
Neither eSpeak code nor its voice data is shipped by hconsole.

Reproduction toolchain: [Ubuntu `resolute` amd64 packages](https://packages.ubuntu.com/resolute/espeak)
at `1.48.15+dfsg-4` (Ubuntu `universe`, source package `espeak`):

| Build-only package | SHA-256 |
|---|---|
| `espeak_1.48.15+dfsg-4_amd64.deb` | `227e121563ebde16c3b17bb6ebcbe629bee2d9053022dc23233ef41f9cdb6682` |
| `espeak-data_1.48.15+dfsg-4_amd64.deb` | `f0a4590a94c63ec098a2b86fc82a753f7647e76e9e851ef89884dfb75d3e7e0b` |
| `libespeak1_1.48.15+dfsg-4_amd64.deb` | `0eb341aa21e2f5f3fa6b98ec2c11e3b8123ebfd4c7c0c59b92a609709fa4fd99` |

With those packages available, reproduce and compare from the repository root:

```sh
python3 tool/generate_voice_starter.py /path/to/reproduced.wav
cmp assets/voice_starters/field_notes.wav /path/to/reproduced.wav
sha256sum assets/voice_starters/field_notes.wav
```

The generator applies an integer 2× linear interpolation from eSpeak's native
22,050 Hz to a supported reference rate. The checked-in result is mono PCM16
at 44,100 Hz, 594,284 bytes (6.74 seconds), SHA-256
`760b9296b8d1ddcb75bafe6a4edb16fe586bd0c9d1f2373c73bf4324bf131d89`.
All starter variations use this same reference and script; they change only
the pace, pitch and pause settings for generated playback.

## hconsole Live Vision

`android/app/src/main/assets/vision/efficientdet_lite0_detection.tflite` is the
unchanged 4,561,184-byte EfficientDet-Lite0 detection model from
[LiteRT Community revision `971d935f3679eabbcce7b4d3733f351d403ff2b9`](https://huggingface.co/litert-community/efficientdet/tree/971d935f3679eabbcce7b4d3733f351d403ff2b9),
which declares `Apache-2.0`. Its SHA-256 is
`33a3b622c7cac0762f96089353cd61495f3e993968d133af7871bfc2d5396704`.

`android/app/src/main/assets/vision/object_embedder.tflite` is the unchanged
Google MediaPipe MobileNetV3 Small float32 v1 image-embedding model. The source,
embedded Apache-2.0 metadata, and exact model revision are recorded in
`OBJECT-EMBEDDER-ATTRIBUTION.txt` alongside the asset. Its SHA-256 is
`bbbb4c51a55a53905af1daec995ca1aae355046f8839bb8c9f5ce9271394bc40`.

## Hermes Console identity

The project owner states that the current gold woman-and-circuit logo was
created under their direction using ChatGPT and selected by them as original
Hermes Console artwork. It was not copied from or derived from Nous Research or
Hermes Agent artwork. The owner licenses the files listed below for this
repository under `GPL-3.0-only`.

This statement is limited to copyright permission for the listed files in this
repository. It makes no broader trademark claim and grants no trademark rights.

| File | Role | Source | License | SHA-256 |
|---|---|---|---|---|
| `assets/branding/hermes_logo.webp` | Canonical dark-background in-app logo | Owner-directed ChatGPT output, selected and edited for Hermes Console | GPL-3.0-only | `400bdeabc916c7f17dfb3434acdc8064f1c5d3a5dfd5d1612834e93a08fd1359` |
| `assets/branding/hermes_logo_light.png` | Light-background in-app variant | Owner-directed ChatGPT output, selected and edited for Hermes Console | GPL-3.0-only | `75a8a05bff4bd92ab17dc2720f171e004a98f372fdaf363d27fc770fe492d98c` |
| `assets/icon/play_store_512.png` | Store/readme rendition of the current logo | Raster preparation of the owner-selected identity | GPL-3.0-only | `f6826e87e7f751b253e83efacbf2f67fd9af583b6e9ca6b19c3e8bb87f193161` |
| `assets/branding/hermes_console_hero.svg` | Editable repository hero | Project-authored vector composition using the owner-selected Hermes Console identity | GPL-3.0-only | `455f918d7fe75605831cf0e692848bf261d08ba57dafb838e9443ef6afa3e9e0` |
| `assets/branding/hermes_console_hero.png` | Raster repository hero | PNG render of `hermes_console_hero.svg` | GPL-3.0-only | `456f6743ca3bc463009bc822c06c5c042f383ad075a70e39d2d4294834659883` |

The Android launcher, adaptive-icon and splash PNGs use the project-authored
hconsole Beacon: two diagonal blocks from Conway's Game of Life, rendered in
the app's existing Amber palette. The assets are distributed under
`GPL-3.0-only`. Regenerate them with `python3 tool/generate_beacon_branding.py`.
Their file-by-file digest manifest is
[`assets/branding/android-launcher-splash.sha256`](assets/branding/android-launcher-splash.sha256).

The geometric Spark symbol is project-native artwork authored for Hermes
Console, not a Nous Research asset. `assets/branding/spark_mark.svg` is the
editable source; its PNG and WebP files are raster derivatives. These files are
also distributed under `GPL-3.0-only`:

| File | SHA-256 |
|---|---|
| `assets/branding/spark_mark.svg` | `ee080350da83301388a3548173d81638d975c27af3c4d6f98183476a418dee5c` |
| `assets/branding/spark_mark.png` | `af46285441375edeabe72db278a2e0d33a533cfac8c901d0153586a27c6d073c` |
| `assets/branding/spark_mark.webp` | `33d8cafd4d3906b4878cea0f2d87fe9dfc7a14475c497451f7fe316ef2bc9067` |

## Approved public demo screenshots

These screenshots were captured from the isolated Project Aurora demo and
were already approved for the Hermes Console website and store presentation.
They contain only fictional data and are reused here without modification.

| File | Role | License | SHA-256 |
|---|---|---|---|
| `docs/screenshots/1.2.10-9008/chat.png` | Conversations | GPL-3.0-only | `3bd993b41d10995cc36edfe711ab623d25e8145725f243679c5928bcf705e3f5` |
| `docs/screenshots/1.2.10-9008/workspace.png` | Kanban | GPL-3.0-only | `febe6102c50f9a57df801ae92f5da7ac7e26733203f3e857ade5ec1ee1686272` |
| `docs/screenshots/1.2.10-9008/tools.png` | Tools | GPL-3.0-only | `9409c85d0a154ec00a2da8e817e7846cea408c0f0359402fb61e7ceaccd749d9` |
| `docs/screenshots/1.2.10-9008/terminal.png` | Terminal | GPL-3.0-only | `50d787d860c46e775da00991a894766645e1a0bd97aeda45a4fbb832194e48ef` |
| `docs/screenshots/1.2.10-9008/automation.png` | Scheduled tasks | GPL-3.0-only | `e304c7a34f0bc0108b58133d94cc4e2ee1eeec0857e546ea706a3dab4253a754` |
| `docs/screenshots/1.2.10-9008/documents.png` | Documents | GPL-3.0-only | `e40bd6ea818ea6a95b1df355ae33a6d72c0053c4c1ee2d22ec4a01be339f4520` |

## Daeroh identity

AC's owner decision (2026-11-15) licenses the following Daeroh / ac-slay3r
artwork under `GPL-3.0-only`. This is copyright permission, not a grant of
third-party trademark rights.

| File | License | SHA-256 |
|---|---|---|
| `assets/branding/daeroh_foreground.svg` | GPL-3.0-only | `65c64e71b78e3e7eb4a1dd83ac6913d17cbfd1942d8c418c52044763173096c5` |
| `assets/branding/daeroh_launcher.svg` | GPL-3.0-only | `1f1b31acbca9067d33b89f0cbea25404ae0cb6d9b7fbc3f7d6a71587aeee06e1` |
| `assets/branding/daeroh_logo.png` | GPL-3.0-only | `2d1e914a4469d0f4bfddd82d42496864196107fb1e7afc3812446f751ef09324` |

## Inherited Bot Mode widget artwork

The fork's squashed import `98a04c8` contains the files below. All **33**
files (13 main, 20 QA; not 30) are byte-identical to their introduction in
[xP3ta/hermes-console commit b06240f4a81d5c70164c9de6516e5adca2447cc2](https://github.com/xP3ta/hermes-console/commit/b06240f4a81d5c70164c9de6516e5adca2447cc2),
"rich conversation notifications and Grok-style Bot Mode widgets" (#54).
`botw` denotes Bot Mode widgets, not Breath of the Wild artwork.

At that exact commit, `REUSE.toml` annotates `android/app/**` as copyright
2026 XPeta Lab, `GPL-3.0-only`, with override precedence. Its root `LICENSE`
is GPLv3. The source commit, annotation and byte comparison establish the
license; no inference from filenames or the fork's squashed history is used.
Verbatim evidence copies are in
`tool/sbom/license-evidence/hermes-console-b06240f-REUSE.toml` and
`tool/sbom/license-evidence/hermes-console-b06240f-LICENSE`.

All rows are `GPL-3.0-only`; file-by-file SHA-256 values are recorded in
`tool/sbom/license-evidence/widget-origin.json` (digest
`2af05378757c6eb6c012eed9c9387a786d2f75bcac4942e93f15142bbe0eb6a8`).

- `android/app/src/main/res/drawable-nodpi/botw_glowimg_done.png`
- `android/app/src/main/res/drawable-nodpi/botw_glowimg_failed.png`
- `android/app/src/main/res/drawable-nodpi/botw_glowimg_needs_you.png`
- `android/app/src/main/res/drawable-nodpi/botw_glowimg_working.png`
- `android/app/src/main/res/drawable-nodpi/botw_preview_face_builder_done.png`
- `android/app/src/main/res/drawable-nodpi/botw_preview_face_builder_idle.png`
- `android/app/src/main/res/drawable-nodpi/botw_preview_face_builder_working.png`
- `android/app/src/main/res/drawable-nodpi/botw_preview_face_lead_idle.png`
- `android/app/src/main/res/drawable-nodpi/botw_preview_face_lead_needs.png`
- `android/app/src/main/res/drawable-nodpi/botw_preview_face_review_done.png`
- `android/app/src/main/res/drawable-nodpi/botw_preview_face_review_idle.png`
- `android/app/src/main/res/drawable-nodpi/botw_preview_face_scout_idle.png`
- `android/app/src/main/res/drawable-nodpi/botw_preview_face_scout_working.png`
- `android/app/src/qa/res/drawable-nodpi/botw_sample_builder_done.png`
- `android/app/src/qa/res/drawable-nodpi/botw_sample_builder_failed.png`
- `android/app/src/qa/res/drawable-nodpi/botw_sample_builder_idle.png`
- `android/app/src/qa/res/drawable-nodpi/botw_sample_builder_needs.png`
- `android/app/src/qa/res/drawable-nodpi/botw_sample_builder_working.png`
- `android/app/src/qa/res/drawable-nodpi/botw_sample_lead_done.png`
- `android/app/src/qa/res/drawable-nodpi/botw_sample_lead_failed.png`
- `android/app/src/qa/res/drawable-nodpi/botw_sample_lead_idle.png`
- `android/app/src/qa/res/drawable-nodpi/botw_sample_lead_needs.png`
- `android/app/src/qa/res/drawable-nodpi/botw_sample_lead_working.png`
- `android/app/src/qa/res/drawable-nodpi/botw_sample_review_done.png`
- `android/app/src/qa/res/drawable-nodpi/botw_sample_review_failed.png`
- `android/app/src/qa/res/drawable-nodpi/botw_sample_review_idle.png`
- `android/app/src/qa/res/drawable-nodpi/botw_sample_review_needs.png`
- `android/app/src/qa/res/drawable-nodpi/botw_sample_review_working.png`
- `android/app/src/qa/res/drawable-nodpi/botw_sample_scout_done.png`
- `android/app/src/qa/res/drawable-nodpi/botw_sample_scout_failed.png`
- `android/app/src/qa/res/drawable-nodpi/botw_sample_scout_idle.png`
- `android/app/src/qa/res/drawable-nodpi/botw_sample_scout_needs.png`
- `android/app/src/qa/res/drawable-nodpi/botw_sample_scout_working.png`

## Local companion sprites

Nimbus, Pixel and Violet are project-owned companion artwork released by the
project owner under `CC0-1.0`. They are local Hermes Console assets and were not
downloaded from Petdex or copied from Petdex community submissions. Each
manifest repeats the license declaration. The complete CC0 legal code is in
[`assets/companions/CC0-1.0.txt`](assets/companions/CC0-1.0.txt).

| Companion | File | Provenance | License | SHA-256 |
|---|---|---|---|---|
| Nimbus | `assets/companions/nimbus/spritesheet.webp` | Created for Hermes Console by the Hermes Console team | CC0-1.0 | `3c683495dd49d552c8775552d4af73a31a3482403dcb851badb36c09feb71b9b` |
| Nimbus | `assets/companions/nimbus/pet.json` | Project-authored manifest | CC0-1.0 | `058ce99c8e51ace521f70796e27ca865dc249e2bfa2401c244b5646d739cf968` |
| Pixel | `assets/companions/pixel/spritesheet.webp` | Created for Hermes Console by the Hermes Console team | CC0-1.0 | `b3ccb5fbc29596e79071e9142d9e1167495c4b5dd6b960ab78e8c0158a7060bf` |
| Pixel | `assets/companions/pixel/pet.json` | Project-authored manifest | CC0-1.0 | `f6d534728b318f6709154e509e15ddadf6a2218faebcaa834085f0afe396dbd2` |
| Violet | `assets/companions/violet/spritesheet.webp` | Created for Hermes Console by the Hermes Console team | CC0-1.0 | `163b19c92d285e9b5c54b1d22ae9902a68af532bfd4912df0336e387b7ab918b` |
| Violet | `assets/companions/violet/pet.json` | Project-authored manifest | CC0-1.0 | `8ce3c39e29b9690b0c1a3587d38446efafbdd03fadc81b5f9a395836530d9983` |

To verify the canonical files from the repository root:

```bash
sha256sum -c assets/branding/android-launcher-splash.sha256
sha256sum assets/branding/hermes_logo.webp \
  assets/branding/hermes_logo_light.png \
  assets/branding/spark_mark.svg \
  assets/branding/spark_mark.png \
  assets/branding/spark_mark.webp \
  assets/icon/play_store_512.png \
  assets/companions/*/pet.json \
  assets/companions/*/spritesheet.webp
```
