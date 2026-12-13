# Clone My Voice (Android)

Open **Voice settings → My Voices**, or choose **Manage voices** from a Chat reply's voice picker. Download the English model there, then choose **New profile** to record your own voice or import a mono 16-bit PCM WAV of up to 30 seconds. Compare and tune the voice before saving. **Save preset** does not change which voice speaks. **Use for Read Aloud** explicitly activates the saved profile.

The optional download retrieves model data only. hconsole records or reads the voice sample into memory, removes WAV metadata, and stores a reference when you save it in Android's app-private, no-backup directory. Generated speech stays in memory during playback; on-device playback failures never fall back to cloud TTS. Files selected from another app remain owned by their original provider; hconsole does not delete the source. Replies already on the phone can be spoken offline. New Hermes replies still require the configured connection, and the model's playback language is English.

## Voice Profiles

Keep multiple versions of your voice in **My Voices**. If you already have a Clone My Voice recording, **Import Clone My Voice reference** copies it to a new draft without changing the old recording or your selection. **Remove saved clone** is separate and does not delete any profiles you already saved from that recording. The model stays installed. Removing an inactive profile deletes its stored copy, not the source file.

**Guided recording** checks for clipping, quiet speech, and excessive silence. Record takes A and B, then audition both clones saying the same new text. The matched preview levels are only for listening. Choose a take and save it explicitly; only the chosen original is kept, and it is not activated.

Enter the words in your reference if you know them. **Use the original words** copies them into the audition field; otherwise, try any text. **Compare voices** generates one clone and produces a tuned version of that same take. Listen to **Original**, **Clone**, and **Tuned**. The display measures duration, internal pauses, signal level and pitch when sufficiently reliable. Script-based words per minute appears only when the original and audition text match; it does not confirm what you said. The metrics are not a voice match or identity score. Matching preview levels only attenuates louder auditions and never changes the measurements or save.

Adjust pace, pitch, pauses and output level, then compare again before saving. Chat shows the active voice beside reply speed; select it to switch voices or open My Voices. **Use previous voice** clears the studio selection, and **Reset to neutral** clears modulation for the draft. Reply speed remains a separate playback setting. Original reference audio is never tuned in place; generated previews and replies are not saved to the profile.

When the scripts match and the clips contain enough measurable speech, **Try closer timing and pitch** offers small draft-only corrections to speaking pace, median pitch, and pauses. The timing estimate excludes the clip edges and measured internal gaps. Recompare and listen before saving. This helps match delivery, not identity. **Tone** offers **Neutral**, **Warm**, **Clear**, and **Soft S sounds**; it shapes generated playback without changing the reference.

**Use profile for Auto Read** and **Use profile for Live Voice replies** are separate and off by default. Auto Read still requires automatic reading to be enabled in Chat. Supported handset Voice mode speaks only after it receives the final reply. Paired Hermes server voice does not play reply audio while the Live Voice profile option is on. If an enabled mode has no available profile, it does not fall back to standard or cloud speech. Dictation, the microphone recognition route, and Hermes pairing do not change. The original standalone clone remains manual-only; save its copied reference as a profile to use the additional modes.

Choose independent saved profiles under **Read Aloud voice**, **Auto Read voice**, and **Live Voice reply voice**. **Use shared voice** keeps the existing preference for that mode. **Restore shared Read Aloud voice** removes only the manual override; the shared profile stays selected. **Use previous voice** clears the shared selection itself. Choosing a profile does not turn Auto Read or Live Voice narration on.

**Say it like this** edits pronunciations for all saved voice profiles. **Profile pronunciation** on a profile card edits just that voice. An exact profile rule takes priority over an identical shared phrase. Listen to a draft without saving or selecting a voice; saving changes only synthesized speech. Chat text, dictation, other TTS providers, and the original comparison recording do not change. Compare raw voice fidelity separately from pronunciation auditions.

## Model attribution

The download is Kyutai's **Pocket TTS**, converted and packaged for [sherpa-onnx Pocket TTS](https://k2-fsa.github.io/sherpa/onnx/tts/pocket.html). The exact [INT8 release asset](https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/sherpa-onnx-pocket-tts-int8-2026-01-26.tar.bz2) is 98,337,865 bytes (SHA-256 `f4da7c7bd465f7b91e89191487fe90504396a51d6f0bcf94d0787633e2657293`). The app verifies the archive and each installed file, preserves the distributed license/attribution files, and does not install the upstream speaker example WAVs. The converted weights are licensed [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/); see the [upstream attribution correction](https://github.com/k2-fsa/sherpa-onnx/pull/4250).

## Device acceptance

On an Android ARM64 QA install, import your own or a synthetic fixture, preview and save, then cold-launch and use Chat Read Aloud on a reply already available locally with airplane mode on. Check timing and audible output at `1×` and another playback speed, Stop during generation, verify that no late sound plays, and confirm the voice disappears on removal. Test denied mic permission, background/Back during capture, and Android's document picker separately. Host-generated samples and build verification do not substitute for those checks.
