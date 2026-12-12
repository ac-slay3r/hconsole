# Clone My Voice (Android)

In **Voice settings → My Voices → Clone My Voice**, download the English model, record your own voice or select a mono 16-bit PCM WAV of up to 30 seconds, and listen to the preview. **Use for Read Aloud** selects it. **Remove saved voice** deletes the device-local reference and restores the existing Read Aloud voice. The model stays installed. Live Voice mode, automatic reading, dictation, and the Hermes connection are unchanged.

The optional download retrieves model data only. hconsole records or reads the voice sample into memory, removes WAV metadata, and stores the reference only after selection in Android's app-private, no-backup directory. Generated speech stays in memory during playback; failures never use a cloud TTS fallback. Files selected from another app remain owned by their original provider; hconsole does not delete the source. Replies already on the phone can be spoken offline. New Hermes replies still require the configured connection, and the model's playback language is English.

## Voice Profiles

Open **Voice settings → My Voices → Voice Profiles** to keep multiple versions of your voice. If the English model isn't installed, use **Clone My Voice → Download model** first. Make a new profile by recording, importing a WAV, or copying the reference from Clone My Voice. Copying does not alter the original setup or change the currently selected voice. Saved references and their optional transcripts stay in private, no-backup storage. Removing an inactive profile deletes its stored copy, not the source file.

Enter the words in your reference if you know them. **Use the original words** copies them into the audition field; otherwise, try any text. **Compare voices** generates one clone and produces a tuned version of that same take. Listen to **Original**, **Clone**, and **Tuned**. The display measures duration, internal pauses, signal level and pitch when sufficiently reliable. Script-based words per minute appears only when the original and audition text match; it does not confirm what you said. The metrics are not a voice match or identity score. Matching preview levels only attenuates louder auditions and never changes the measurements or save.

Adjust pace, pitch, pauses and output level, and compare again before saving. **Use for Read Aloud** explicitly selects a profile for manual Chat Read Aloud. The quick speed control in Chat also applies to playback. **Use previous voice** clears the studio selection, and **Reset to neutral** clears modulation for the draft. Original WAV audio is never tuned in place; generated previews and replies are not saved to the profile. Auto Read, Live Voice, and dictation are unchanged.

## Model attribution

The download is Kyutai's **Pocket TTS**, converted and packaged for [sherpa-onnx Pocket TTS](https://k2-fsa.github.io/sherpa/onnx/tts/pocket.html). The exact [INT8 release asset](https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/sherpa-onnx-pocket-tts-int8-2026-01-26.tar.bz2) is 98,337,865 bytes (SHA-256 `f4da7c7bd465f7b91e89191487fe90504396a51d6f0bcf94d0787633e2657293`). The app verifies the archive and each installed file, preserves the distributed license/attribution files, and does not install the upstream speaker example WAVs. The converted weights are licensed [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/); see the [upstream attribution correction](https://github.com/k2-fsa/sherpa-onnx/pull/4250).

## Device acceptance

On an Android ARM64 QA install, import your own or a synthetic fixture, preview and save, then cold-launch and use Chat Read Aloud on a reply already available locally with airplane mode on. Check timing and audible output at `1×` and another playback speed, Stop during generation, verify that no late sound plays, and confirm the voice disappears on removal. Test denied mic permission, background/Back during capture, and Android's document picker separately. Host-generated samples and build verification do not substitute for those checks.
