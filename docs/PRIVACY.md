# hconsole privacy — development build

hconsole is an Android downstream of Hermes Console. It does **not** use XPeta Lab's privacy policy as its own; [the upstream policy](PRIVACY_POLICY.md) describes the upstream app and developer, not hconsole.

Current source sends conversation content and attachments to the Hermes server you configure; optional speech/model/catalog services can contact their selected providers. Connection credentials use Android secure storage. The inherited code includes microphone, camera, notifications, local files, and network features. Transport to DNS names requires HTTPS/WSS; cleartext is limited to literal private IP destinations.

Tools → Live Vision is a device-local prototype. It opens the rear camera only
after you start it, runs object and person detection with a model bundled in the
app, and stops when its screen leaves the foreground. Live Vision does not use
the microphone, record video, or send frames or detections to Hermes or an
external service. It doesn't need a paired instance or a model download.

Capture, a preview tap, and Check center request a still and display it for you
to review. Detection runs on that still, which may be newer than the frame
visible before you tapped. Only crops you select and explicitly save are kept. Library
shows these crops and existing saved object references together. Type is a
filter, not a separate save destination. Saved crops can include a detection
label, capture time, and the label, notes, and tags you enter. These stay in
private app storage excluded from backup; full frames, video, and unsaved crops
are not retained or added to the device gallery.

An eligible non-person object crop can explicitly become a recognition
reference. Reference views include the selected crop and a numerical visual
reference. Matching runs on request, not continuously against the live feed.
Person crops and crops flagged as overlapping a detected person are not used
as recognition references. Live Vision does not perform face recognition,
identity matching, or background capture.

An optional, self-hosted GlitchTip reliability collector can be configured only at build time. It is absent from builds without `DAEROH_DIAGNOSTICS_DSN`, defaults off, and cannot send until the person using the app opts in under Settings → Data. DSNs with a secret key are rejected. When active, it sends only a fixed source label (`flutter` or `platform`) and a truncated one-way stack-shape hash. The GlitchTip/Sentry envelope necessarily carries the fixed collector route, project public key, SDK name/version, protocol trace context (including a random trace ID), ephemeral event ID, and timestamp; it never includes a user-configured Hermes endpoint, exception text, prompts, messages, attachments, credentials, request data, user/device identifiers, breadcrumbs, or logs. The transport connects directly, accepts only that exact ingestion route, rejects redirects and proxies, and closes outstanding connections when the setting is turned off.

This is not product analytics, advertising, or tracking. An hconsole maintainer may configure the collector; it is not an XPeta Lab service. This statement is not a published release privacy policy; behavior and permissions still require on-device verification before any public distribution. Do not assume the upstream developer receives, supports, or maintains this downstream's data or releases.
