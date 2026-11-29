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

## Connectivity

- **Tailscale**: preferred; no public ports required
- **Direct LAN**: for a homelab on the local network
- **HTTPS with a custom certificate**: requires a trust anchor in the app
- **Not required**: Google Play Services, FCM, or any cloud service

## Related documents

- [Installation](INSTALLATION.md)
- [Configuration](CONFIGURATION.md)
- [Upstream contract](UPSTREAM_CONTRACT.md)
