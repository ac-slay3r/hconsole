# Architecture — Hermes Mobile Client

This is the original architecture sketch. Its proposed file layout and candidate
endpoints do not describe the current tree. For the current setup, see
[Installation](INSTALLATION.md) and [Configuration](CONFIGURATION.md).

## High-level diagram

```
[Android App - Flutter]
         |
    [Tailscale / LAN / HTTPS]
         |
    [Hermes Gateway]  ← self-hosted
         |
    [Hermes Agent]
    ├── Memory
    ├── Cron
    ├── Skills
    └── MCP
```

## App layers (target structure)

```
lib/
├── main.dart
├── app/
│   └── app.dart              # MaterialApp, router, theme
├── features/
│   ├── chat/                 # Main feature
│   │   ├── data/             # Gateway API calls
│   │   ├── domain/           # Models and entities
│   │   └── presentation/     # Screens and widgets
│   ├── settings/             # Gateway URL, API key
│   ├── auth/                 # API key management
│   └── attachments/          # Attachments (future phase)
├── core/
│   ├── api/                  # Base HTTP client
│   ├── storage/              # Secure storage wrapper
│   ├── error/                # Error types
│   └── config/               # Constants
└── shared/
    ├── widgets/              # Reusable components
    └── theme/                # Light and dark themes
```

## Connecting to Hermes Gateway

- Protocol: HTTP/HTTPS with SSE for streaming
- Authentication: API key in the `Authorization: Bearer ***` header
- Candidate endpoints (pending audit):
  - `/chat` — main chat endpoint
  - `/health` — server status
  - Complete the list after auditing hermes-android.

## Secure storage

- API key: `flutter_secure_storage` → Android Keystore
- Gateway URL: SharedPreferences (not a secret)
- History: local database (SQLite or Isar; undecided)

## Shared Gateway attachment queue admission

The encrypted outbox allocates a nonce and FIFO slot when it reserves an
attachment turn. Promotion commits its new phase **while the row is still
pending**. The originating view grants permission only after that write
returns and its Stop generation, conversation owner, and attachment route
are still current. The grant exists only in the foreground Dart isolate and
is tied to the exact reservation, backend, profile, and FIFO position. Every
reader must claim the exact durable head before staging or uploading; the
claim checks the grant and removes the pending marker in that same commit.

If Stop or an owner change wins, rollback removes only the exact unapproved
snapshot and leaves the composer's private copies intact. A missing or failed
rollback cannot authorize dispatch. A cold process or another isolate without
the grant treats both reservation phases as held FIFO heads, even if the
old process had reported success. Recovery is explicit: remove the held
item from the queue and submit a new draft if wanted. Reopening or checking
the queue cannot release that head or let a follower pass it. After a claim,
the existing recovery rules apply: staging can be reclaimed, but possible
session creation or prompt dispatch requires its normal durable proof. Old
pending and legacy prepared records keep their previous interpretation.

## Connectivity

- **Tailscale**: preferred; no public ports required
- **Direct LAN**: for a homelab on the local network
- **HTTPS with a custom certificate**: requires a trust anchor in the app
- **Not required**: Google Play Services, FCM, or any cloud service

## Related documents

- [Installation](INSTALLATION.md)
- [Configuration](CONFIGURATION.md)
- [Upstream contract](UPSTREAM_CONTRACT.md)
