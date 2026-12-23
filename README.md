# hconsole

**An Android app for the Hermes Agent you host.**

Resume a chat, review a pending approval, check a scheduled job, or open an SSH terminal from your phone. hconsole connects directly to Hermes Gateway and uses supported Dashboard features for administration. No Mobile Bridge is required.

[Install](#install-on-android) · [Connect](#connect-your-server) · [Updates](#updates-through-0154) · [Screenshots](#screenshots) · [Capabilities](#what-you-can-do) · [Build](#build-from-source)

**Source: 0.1.54 (4064).** The signed APKs on [GitHub Releases](https://github.com/ac-slay3r/hconsole/releases) are still **0.1.19**. The updates below describe the source, not those downloads.

## Updates through 0.1.54

### Analytics & Insights

Open **Mission Control → Analytics & Insights** to see when sessions started and which models, profiles, and sources account for usage. Filter the loaded sessions to the last 7 or 30 days, or use **All loaded**. Explore the activity heatmap, agents, costs, cache, tools, and performance. The Costs panel separates actual and estimated amounts. Missing data is not a zero, and the loaded history is not a bill or a complete server audit.

### Voice Studio

Open **Voice settings → My Voices** and download the English speech model. Record your own voice, import a WAV, or start with **Field Notes** without recording. Trim a take on the waveform, compare two versions reading the same line, and tune pace, pitch, pauses, and pronunciation. Saving a version doesn't switch voices. Choose voices separately for Read Aloud, Auto Read, and supported Live Voice replies. [Voice Studio guide](docs/CLONE_MY_VOICE.md)

### Live Vision

Open **Tools → Live Vision** and tap **Start**. Tap the preview or **Capture** to inspect a still. Review the detections, select the crops you want, and save them to **Library** with labels, notes, or tags. The Library also holds object references for matching on demand.

Detection runs on the phone without a Hermes pairing. Live Vision keeps only the crops you explicitly save, not full frames or video. It doesn't upload camera images, identify people, or use person crops as recognition references. [Camera and storage details](docs/PRIVACY.md)

### Chat, approvals, and activity

- **Resume after a disconnect.** hconsole checks saved receipts and the conversation before retrying a send. An uncertain delivery is not a reason to resend. Follow-ups can wait on the phone while the app checks what Hermes received.
- **Follow a run.** Recover pending approvals and run status where supported. Open or share recorded Activity History when the Dashboard authorizes that session and profile. Live activity can be available even when history isn't.
- **Share files and check sources.** Send images and documents over a compatible Shared Gateway. Follow supported web citations directly from replies.

### Paired server controls

In **Manage instances**, open an instance's menu and choose **Server controls**. Use the saved pairing to inspect a profile and, where Hermes supports it, confirm a new default model for future chats. This doesn't change running chats. `SOUL.md`, skills, and scheduled jobs are view-only on this screen. It doesn't request MCP or toolset inventories because those reads can create server files.

### Startup and connection fixes

The Beacon launcher artwork and Snark startup animation replace the previous visuals. The animation respects reduced motion. Connection fixes cover Dashboard sign-in through the Gateway Webapp, first messages in new chats, and stale warnings after recovery.

## Screenshots

These inherited Hermes Console demo screenshots use fictional data. They illustrate the interfaces hconsole builds on; current hconsole branding, menus, and available tools may differ.

<table>
  <tr>
    <th>Conversations</th>
    <th>Kanban</th>
    <th>Tools</th>
  </tr>
  <tr>
    <td><img src="docs/screenshots/1.2.10-9008/chat.png" width="230" alt="Streaming chat interface showing a formatted project summary" /></td>
    <td><img src="docs/screenshots/1.2.10-9008/workspace.png" width="230" alt="Kanban board showing work in progress, queued tasks, and completed work" /></td>
    <td><img src="docs/screenshots/1.2.10-9008/tools.png" width="230" alt="Tools menu for server and app settings" /></td>
  </tr>
  <tr>
    <th>SSH terminal</th>
    <th>Scheduled tasks</th>
    <th>Documents</th>
  </tr>
  <tr>
    <td><img src="docs/screenshots/1.2.10-9008/terminal.png" width="230" alt="SSH terminal showing Git output for a fictional project" /></td>
    <td><img src="docs/screenshots/1.2.10-9008/automation.png" width="230" alt="Cron screen listing scheduled, paused, and running jobs" /></td>
    <td><img src="docs/screenshots/1.2.10-9008/documents.png" width="230" alt="In-app PDF preview of a fictional product brief" /></td>
  </tr>
</table>

## What you can do

hconsole is the client. [Hermes Agent](https://github.com/NousResearch/hermes-agent) runs on your server, not on your phone. The `full` build uses the capabilities your server exposes. Hermes enforces permissions. **Read-only** is an extra safeguard on this device, not a server role. Some actions require separate credentials or confirmation.

### Conversations, voice, and files

| Capability | What it does |
| --- | --- |
| Chat and sessions | Start or resume conversations with streaming Markdown and code. Search, pin, or archive sessions; use slash commands and model controls; see tool and subagent activity. Drafts and queued follow-ups can survive leaving the chat. A queued message is not confirmation that Hermes received it. |
| Voice | Dictate a draft, use hands-free Voice Mode, or have a reply read aloud. Use supported phone speech routes, downloadable speech models, or speech services on a compatible Hermes server. Continuing a voice session with the screen locked is opt-in. |
| Attachments and artifacts | Attach photos or files from Android. Open the conversation’s artifacts to find generated images and documents, preview supported files such as PDFs, and export or download eligible results. Binary uploads depend on server support. |
| Checkpoints | In supported sessions, inspect checkpoints and their diffs, then choose a checkpoint to restore. |

### Projects, bots, and automation

| Capability | What it does |
| --- | --- |
| Projects | Browse the server’s project tree, repositories, and branch lanes, then open a conversation from its lane. This view is read-only. |
| Kanban | Browse and filter boards; create, edit, assign, move, or archive cards. Open a card for comments, attachments, logs, or worker runs when available. |
| Bots | Organize bots into app-local workspaces, open bot conversations, and see bot activity and hosted rooms where supported. Bot workspaces are separate from server Projects. |
| Scheduled tasks | Create and edit Cron jobs, pause or resume them, run them on demand, and inspect run history. |
| Task Center and approvals | Start prompt runs from scratch or from templates, follow live output, respond to approval requests, and stop supported runs. The app’s run history covers runs launched from hconsole, not every run on the server. |
| Analytics & Insights | Compare activity and reported usage across [loaded sessions](#analytics--insights). |

### Server and agent tools

| Capability | What it does |
| --- | --- |
| Instances | Save multiple Hermes connections, switch between them, choose a default, and check Gateway and Dashboard health. [Paired server controls](#paired-server-controls) offer a narrower set of actions than the dedicated tools below. |
| Models and providers | Browse and select models, configure supported providers, and manage auxiliary or fallback models where available. |
| Profiles and SOUL | Create, edit, and switch Hermes profiles. Use templates or local drafts to edit a profile’s `SOUL.md` and apply changes through the Dashboard. |
| Skills and extensions | Discover and manage supported skills, plugins, MCP servers, toolsets, and account connectors. Where the server exposes them, inspect or manage admin integrations such as webhooks. |
| Memory | Inspect memory providers and built-in file metadata, keep local drafts, and export a metadata snapshot. The snapshot is not a full memory backup. |
| Logs | Browse, filter, and copy visible server logs. |
| SSH and SFTP | Open an interactive terminal with SSH credentials, save commonly used commands, and browse or transfer files over SFTP. Uploads and deletes require write access. |

### Android features

| Capability | What it does |
| --- | --- |
| Pairing and diagnostics | Connect with a QR code, pairing link, or manual setup. Check Gateway and Dashboard connectivity separately. |
| Notifications | Opt into background checks for available reply, approval, run, Cron, and Kanban events. These are app-side checks, not a push service. |
| Widgets and sharing | Use home-screen widgets and the New Chat launcher shortcut. Share text or images from other Android apps into hconsole as drafts; sharing does not send a prompt. |
| App Lock | Protect the app with an optional lock, including biometrics on supported devices. Credentials use Android secure storage. |
| Appearance and pets | Change themes and customize the interface. Choose a companion, browse Petdex, or import a compatible pet ZIP. |
| Live Vision | Use the rear camera with permission to [inspect and save selected crops](#live-vision) on the device. No server or extra model download is needed. |

## Install on Android

You need **Android 10 or later**. In [GitHub Releases](https://github.com/ac-slay3r/hconsole/releases), choose a signed `full` APK for your device. `arm64-v8a` is the right choice for most modern Android phones. Check the download against the release's `SHA256SUMS` before installing. GitHub access to this repository is required while it's private. hconsole is not available on Google Play.

**Upgrading:** Install a newer signed `full` APK over the existing hconsole app (`cool.n0thing.hcon`). Don't uninstall or clear app data first. A different Android package is a separate install and won't transfer its pairing or data automatically.

## Connect your server

1. Make sure your phone can reach your Hermes Gateway over a trusted local network, a private VPN such as Tailscale, or HTTPS.
2. Open hconsole. Scan your server's pairing QR code, paste the pairing link, or use manual setup.
3. Verify the Gateway connection for chat and Dashboard access for tools that need it. If you built **0.1.54** from source, you can also open **Server controls** on the saved instance. That menu isn't in the **0.1.19** APK.

Pairing links and QR codes can contain credentials. Keep them out of screenshots, chat messages, and issue reports.

## Build from source

Use Flutter `3.47.7`, JDK 17, and Android SDK 36. From the repository root:

```sh
flutter pub get
flutter build apk --debug --flavor full \
  --dart-define=HERMES_FLAVOR=full \
  --dart-define=HERMES_LOCAL_AGENT=false
```

This produces a debug APK for development. See [release and distribution](docs/RELEASE_DISTRIBUTION.md) for signed builds and [downstream maintenance](DOWNSTREAM.md) for upstream sync policy.

## License and credits

hconsole is licensed under [GPL-3.0-only](LICENSE) and builds on [Hermes Console](https://github.com/xP3ta/hermes-console). See [NOTICE](NOTICE) and [third-party notices](THIRD_PARTY_NOTICES.md) for attribution and licensing details.
