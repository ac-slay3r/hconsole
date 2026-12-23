# hconsole

**An Android client for the Hermes Agent you host.**

Pick up a conversation on your phone, answer an approval request, or check what a scheduled job did. hconsole connects directly to Hermes Gateway and uses supported Dashboard features for administration. No Mobile Bridge is required.

[Install](#install-on-android) · [Connect](#connect-your-server) · [Screenshots](#screenshots) · [What’s new](#updates-through-0154) · [Capabilities](#what-you-can-do) · [Build](#build-from-source)

**Which version am I looking at?** The screenshots and guide below show `main` at **0.1.54 (4064)**. The latest signed Android download on [GitHub Releases](https://github.com/ac-slay3r/hconsole/releases) is **0.1.19**. To try the newer features, [build from source](#build-from-source).

## Screenshots

These hconsole 0.1.54 screens use fictional sessions, a synthetic voice, and illustrated objects on isolated Android emulators. Select any screenshot to open it at full size.

<table>
  <tr>
    <th>Analytics overview</th>
    <th>Activity heatmap</th>
    <th>Session costs</th>
  </tr>
  <tr>
    <td><a href="docs/screenshots/0.1.54-4064/overview.png"><img src="docs/screenshots/0.1.54-4064/overview.png" width="250" alt="Session totals, input and output tokens, and daily session starts for the demo profile" /></a></td>
    <td><a href="docs/screenshots/0.1.54-4064/heatmap.png"><img src="docs/screenshots/0.1.54-4064/heatmap.png" width="250" alt="Session starts by weekday and four-hour interval, with a Thursday block selected" /></a></td>
    <td><a href="docs/screenshots/0.1.54-4064/costs.png"><img src="docs/screenshots/0.1.54-4064/costs.png" width="250" alt="Actual cost by start date and model, with a separate option for estimates" /></a></td>
  </tr>
  <tr>
    <td>Tap a bar to see which sessions started that day.</td>
    <td>Select a time block to inspect its sessions.</td>
    <td>Switch between reported costs and estimates.</td>
  </tr>
  <tr>
    <th>Activity history</th>
    <th>Starter voice</th>
    <th>Voice editor</th>
  </tr>
  <tr>
    <td><a href="docs/screenshots/0.1.54-4064/activity.png"><img src="docs/screenshots/0.1.54-4064/activity.png" width="250" alt="Recorded tool, subagent, and approval events for one conversation" /></a></td>
    <td><a href="docs/screenshots/0.1.54-4064/starter.png"><img src="docs/screenshots/0.1.54-4064/starter.png" width="250" alt="Field Notes synthetic voice with Balanced, Measured, and Brisk variations" /></a></td>
    <td><a href="docs/screenshots/0.1.54-4064/waveform.png"><img src="docs/screenshots/0.1.54-4064/waveform.png" width="250" alt="Reference waveform with trim controls and optional level adjustment" /></a></td>
  </tr>
  <tr>
    <td>Review a run before sharing its recorded events.</td>
    <td>Try a voice without recording yourself.</td>
    <td>Trim a draft without changing the original.</td>
  </tr>
  <tr>
    <th>Live Vision</th>
    <th>Capture review</th>
    <th>Saved crops</th>
  </tr>
  <tr>
    <td><a href="docs/screenshots/0.1.54-4064/vision-start.png"><img src="docs/screenshots/0.1.54-4064/vision-start.png" width="250" alt="Live detection with the camera off and buttons for Start camera and Library" /></a></td>
    <td><a href="docs/screenshots/0.1.54-4064/vision-review.png"><img src="docs/screenshots/0.1.54-4064/vision-review.png" width="250" alt="Capture review with a cup and a bottle selected and an apple left unchecked" /></a></td>
    <td><a href="docs/screenshots/0.1.54-4064/vision-library.png"><img src="docs/screenshots/0.1.54-4064/vision-library.png" width="250" alt="Library with a mug, apple and bottle, and a prompt to acknowledge a previous change" /></a></td>
  </tr>
  <tr>
    <td>Open the Library without turning on the camera.</td>
    <td>Adjust crops and choose which ones to keep.</td>
    <td>Review saved crops before acknowledging a change.</td>
  </tr>
</table>

<details>
<summary><strong>More screenshots: chat, Kanban, tools, terminal, scheduled tasks, and documents</strong></summary>

These six examples come from the earlier **Hermes Console** demo (1.2.10, build 9008). They show the fictional Project Aurora workspace, not the current hconsole interface.

<table>
  <tr>
    <th>Chat</th>
    <th>Kanban</th>
    <th>Tools</th>
  </tr>
  <tr>
    <td><a href="docs/screenshots/1.2.10-9008/chat.png"><img src="docs/screenshots/1.2.10-9008/chat.png" width="250" alt="Project Aurora conversation with a launch status table and next steps" /></a></td>
    <td><a href="docs/screenshots/1.2.10-9008/workspace.png"><img src="docs/screenshots/1.2.10-9008/workspace.png" width="250" alt="Project Aurora tasks grouped by Working now, Queued and Done" /></a></td>
    <td><a href="docs/screenshots/1.2.10-9008/tools.png"><img src="docs/screenshots/1.2.10-9008/tools.png" width="250" alt="Searchable tools list with settings for instances, models, agents and skills" /></a></td>
  </tr>
  <tr>
    <th>SSH terminal</th>
    <th>Scheduled tasks</th>
    <th>Documents</th>
  </tr>
  <tr>
    <td><a href="docs/screenshots/1.2.10-9008/terminal.png"><img src="docs/screenshots/1.2.10-9008/terminal.png" width="250" alt="Git status, recent commits and a launch checklist in the demo terminal" /></a></td>
    <td><a href="docs/screenshots/1.2.10-9008/automation.png"><img src="docs/screenshots/1.2.10-9008/automation.png" width="250" alt="Scheduled, paused and running jobs for Project Aurora" /></a></td>
    <td><a href="docs/screenshots/1.2.10-9008/documents.png"><img src="docs/screenshots/1.2.10-9008/documents.png" width="250" alt="The one-page Aurora product brief open in the PDF viewer" /></a></td>
  </tr>
</table>

</details>

[About the screenshots and their sources](docs/screenshots/README.md)

## Updates through 0.1.54

### Analytics & Insights

Open **Bots → Analytics & Insights** and choose the last 7 days, the last 30 days, or **All loaded**. To investigate a busy period, tap a bar in **Overview** or a four-hour block in **Heatmap**, then choose **View sessions**. The times are local. Token totals cover whole sessions, not just the hours shown.

- **Agents** shows how work branches within a profile. **Delegated** identifies subagent sessions; **Linked** means there’s a parent session but no evidence of delegation.
- **Costs** separates actual charges from estimates and shows how many sessions reported a cost. Missing data doesn’t count as zero. The snapshot covers loaded sessions, not your entire bill.

### Voice Studio

Open **Voice settings → My Voices** and download the English speech model. Record a take, import a WAV, or choose **Create without recording** to start with **Field Notes**. Its Balanced, Measured, and Brisk options change how the same voice speaks.

Use **Edit recording** to trim a reference on the waveform. In **Audition bench**, listen to the saved voice and the draft reading the same line. Saving a version leaves your current voice in place. Choose voices separately for Read Aloud, Auto Read, and supported Live Voice replies. [Voice Studio guide](docs/CLONE_MY_VOICE.md)

### Live Vision

Open **Tools → Live Vision → Start camera**. Tap **Capture**, then **Review frozen frame**. Adjust a crop or draw one around a missed object. **Select visible objects** skips people and objects that overlap a detected person. Select those crops individually. Switching filters doesn’t clear your choices, so check the count on **Save selected** before saving.

In **Library**, filter by **Objects** or **People** and add labels, notes, or tags. Detection runs on the phone without a Hermes pairing. Live Vision saves only the crops you choose, not full frames or video. It doesn’t upload camera images, identify people, or use person crops as recognition references. [Camera and storage details](docs/PRIVACY.md)

### Chat, approvals, and activity

- **Resume after a disconnect.** hconsole checks saved receipts and the conversation before retrying a send. An uncertain delivery is not a reason to resend. Follow-ups can wait on the phone while the app checks what Hermes received.
- **Follow a run.** Recover pending approvals and run status where supported. Open **Activity history** to see recorded tool, subagent, and approval events when the Dashboard authorizes that session and profile. Sharing requires confirmation and includes only the loaded records. Live activity can be available even when history isn’t.
- **Share files and check sources.** Send images and documents over a compatible Shared Gateway. Follow supported web citations directly from replies.

### Paired server controls

In **Manage instances**, open an instance's menu and choose **Server controls**. Use the saved pairing to inspect a profile and, where Hermes supports it, confirm a new default model for future chats. This doesn't change running chats. `SOUL.md`, skills, and scheduled jobs are view-only on this screen. It doesn't request MCP or toolset inventories because those reads can create server files.

### Startup and connection fixes

The Beacon launcher artwork and Snark startup animation replace the previous visuals. The animation respects reduced motion. Connection fixes cover Dashboard sign-in through the Gateway Webapp, first messages in new chats, and stale warnings after recovery.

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

You need **Android 10 or later**. In [GitHub Releases](https://github.com/ac-slay3r/hconsole/releases), choose a signed `full` APK for your device. `arm64-v8a` is the right choice for most modern Android phones. Check the download against the release's `SHA256SUMS` before installing. hconsole is not available on Google Play.

**Upgrading:** Install a newer signed `full` APK over the existing hconsole app (`cool.n0thing.hcon`). Don't uninstall or clear app data first.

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
