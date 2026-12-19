# hconsole privacy — development build

hconsole is an Android downstream of Hermes Console. It does **not** use XPeta Lab's privacy policy as its own; [the upstream policy](PRIVACY_POLICY.md) describes the upstream app and developer, not hconsole.

Current source sends conversation content and attachments to the Hermes server you configure; optional speech/model/catalog services can contact their selected providers. Connection credentials use Android secure storage. The inherited code includes microphone, camera, notifications, local files, and network features. Transport to DNS names requires HTTPS/WSS; cleartext is limited to literal private IP destinations.

Tools → Live Vision is a device-local prototype. It opens the rear camera only
after you start it, runs object and person detection with a model bundled in the
app, and stops when its screen leaves the foreground. Live Vision does not use
the microphone, record video, or send frames or detections to Hermes or an
external service. It doesn't need a paired instance or a model download.

Tap to Inspect processes the selected crop on the device. When you explicitly
save a reference view, My Objects stores the selected cropped image, a numerical
visual reference for matching, and the name and notes you enter. These stay in
private app storage excluded from backup. The feature does not save full camera
frames, video, or unsaved crops, or add images to your gallery. Removing an
entry removes its saved crops and visual references. Matching happens on request;
the live feed does not continuously search the library.

Save items in view freezes one frame for review. Only crops you select and
explicitly save go into the separate Saved captures gallery, which is private
app storage excluded from backup. Crops of detected people and object crops that
overlap a detected person start unselected. Overlapping object crops must be
selected individually; Include all people selects only detected Person crops.
Saved person crops have generic labels; they are not used for face recognition,
identity matching, or My Objects references. You can delete individual crops
from Saved captures. The camera does not keep running in the background.

An optional, self-hosted GlitchTip reliability collector can be configured only at build time. It is absent from builds without `DAEROH_DIAGNOSTICS_DSN`, defaults off, and cannot send until the person using the app opts in under Settings → Data. DSNs with a secret key are rejected. When active, it sends only a fixed source label (`flutter` or `platform`) and a truncated one-way stack-shape hash. The GlitchTip/Sentry envelope necessarily carries the fixed collector route, project public key, SDK name/version, protocol trace context (including a random trace ID), ephemeral event ID, and timestamp; it never includes a user-configured Hermes endpoint, exception text, prompts, messages, attachments, credentials, request data, user/device identifiers, breadcrumbs, or logs. The transport connects directly, accepts only that exact ingestion route, rejects redirects and proxies, and closes outstanding connections when the setting is turned off.

This is not product analytics, advertising, or tracking. An hconsole maintainer may configure the collector; it is not an XPeta Lab service. This statement is not a published release privacy policy; behavior and permissions still require on-device verification before any public distribution. Do not assume the upstream developer receives, supports, or maintains this downstream's data or releases.
