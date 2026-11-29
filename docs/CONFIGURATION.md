# Configure a Hermes server

Hermes Console connects directly to the server configured by the user. XPeta
Lab does not proxy conversations or operate a conversation backend.

## Before you start

- Install Hermes Agent and make its Gateway reachable from Android.
- Prefer HTTPS for remote access or a private network such as Tailscale/LAN.
- Do not expose Gateway, Dashboard, or Mobile Bridge directly to the public
  internet without TLS, authentication, and an appropriate network policy.
- Have the Gateway `API_SERVER_KEY` available. It is not a model-provider API
  key.

## Recommended pairing flow

1. In Daeroh, choose **Connect server → Prepare server**. The wizard explains
   what you need before it offers any commands. If you already have a QR code
   or pairing link, skip straight to **Pair and check**.
2. For a Linux host with Hermes and Tailscale already running, choose
   **Automatic setup** or **Guided setup**. Copy the displayed command and run
   it yourself in a trusted terminal. Automatic setup asks you to type `yes`
   before making changes. It binds the API to the host's Tailscale address,
   preserves an existing API key or creates one, and only restarts the existing
   Gateway if needed. It also sets up a separate password-protected Dashboard
   on Tailscale when the installed Hermes supports native password sign-in and
   has prebuilt Dashboard files. If that check fails, it explains why and still
   offers Gateway-only pairing. Guided setup does not change the server.
3. Connect your phone to the same Tailscale network. Scan the private QR code,
   paste the `hermes://pair` link directly into Daeroh, or enter your existing
   Gateway URL and API key manually. Review the connection, run the Gateway
   check, then save. Send one message to check that the model answers.

The wizard does not install Hermes, sign in to Tailscale, or configure a model
provider. hconsole connects directly to Hermes. The Gateway provides chat and
sessions; the Dashboard enables administration. The legacy Mobile Bridge is
not bundled or needed by hconsole. Features that required the Bridge, including
app-managed Termux setup, are unavailable in this build. You can still connect
to a separately configured Hermes Gateway.

hconsole uses English for its interface and Android widgets, regardless of the
device language. Speech and recognition settings remain separate. Existing
messages and content supplied by the server are not translated.

Decline the prompt or run `sh scripts/hermes-mobile-setup.sh --guide` from a
checkout for a step-by-step walkthrough that makes no changes. A
non-interactive invocation cannot approve changes or emit pairing secrets.
For an already-configured API, run `sh scripts/hermes-mobile-setup.sh --show-link`
in a private terminal to pair without changing configuration. The separate
`hermes-pair.sh` command is read-only as well.

The copied command contains the reviewed Linux helper bundled with the app.
Copy it in full, review it, and run it in a trusted interactive terminal.
It verifies the helper's SHA-256 before running it and does not fetch the
helper from GitHub. For a shorter transfer, use the script paths above from
a checkout of this app.

Maintainers: after changing either Linux helper, run
`python3 tool/generate_setup_payload.py` and commit the generated Dart file.
`python3 tool/generate_setup_payload.py --check` detects drift.

Review setup commands and run them only in a terminal you control. Do not ask an
LLM or agent to execute them, inspect their output, retrieve files or pairing
data, or treat a help request as authorization to repair the server.

The QR code and `hermes://pair` URI can contain reusable credentials. Treat the
whole pairing artifact as a secret: keep it between the trusted terminal and
Hermes Console, and never put it in a model prompt or transcript, publish it,
attach it to an issue, or include it in a screenshot.

If you copy the optional agent-help text from the app, it requests read-only,
high-level guidance only. It contains no setup command and explicitly forbids
tools, server reads, changes, and retrieval or return of pairing data. It is not
an alternative execution path; the owner still performs setup in the trusted
terminal.

## Manual configuration

If pairing is unavailable, enter the relevant values manually:

- **Gateway URL**: the address reachable from the phone, preferably over HTTPS.
- **Gateway token**: the `API_SERVER_KEY` for this Hermes instance.
- **Dashboard/Admin URL**: optional; enables administrative features exposed by
  the server.
- **Dashboard authentication**: use the username and password configured for
  the Dashboard. Automatic setup includes them in the private pairing data.

Credentials are stored through Android Keystore. Do not reuse sample tokens or
paste OpenAI, OpenRouter, or other provider keys into the Gateway token field.

## Verify the connection

After saving the instance:

1. Open it and run the connection/capability check.
2. Confirm that Gateway responds and that the expected profile and model are
   shown.
3. If you use Dashboard, verify it separately from the Gateway.
4. Enable read-only mode when the phone must not make remote changes.
5. Configure App Lock before storing additional credentials or using
   administrative actions.

## Common failures

- **Connection refused**: Gateway is stopped, listens only on loopback, or its
  port is blocked.
- **Timeout**: the phone has no route to the server; check Wi-Fi, VPN, or
  Tailscale.
- **Host not found**: check DNS or MagicDNS.
- **Invalid TLS**: use a trusted certificate or a private network; do not turn
  off device-wide security.
- **401/403**: the `API_SERVER_KEY` does not match, or Dashboard requires its
  own authentication.

For data destinations and optional services, read the
[privacy policy](PRIVACY_POLICY.md).
