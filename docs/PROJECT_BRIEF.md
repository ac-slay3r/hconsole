# Project Brief — Hermes Mobile Client

## Problem

Hermes Agent (NousResearch) is a self-hosted AI agent with memory, cron, skills,
and MCP. Its official interface is not optimized for mobile use on Android or
GrapheneOS. Alternatives include:

- **Telegram bot**: requires a Telegram account and a third-party service
- **PWA/browser**: lacks offline support and Android OS integration
- **SSH + Termux**: a developer workflow rather than an end-user interface
- **SillyTavern/OpenWebUI**: designed for desktop use

None offers a convenient, private experience designed for Android.

## Proposed solution

An Android client built with Flutter that connects to Hermes Agent Gateway:

- **Remote**: Hermes runs on a server, VM, or homelab rather than on the phone
- **Private**: no XPeta Lab backend or telemetry; optional external services are
  disclosed in the privacy policy
- **Tailscale first**: connect securely without exposing public ports
- **GrapheneOS compatible**: minimal permissions; Google Play Services is not required

## Intended audience

- People who self-host Hermes Agent in a homelab or on a VPS
- GrapheneOS users who prioritize privacy
- Tailscale users with private networks
- Developers who want a customizable mobile Hermes client
- Users of the NousResearch/Hermes ecosystem

## Upstream projects

Forked from: https://github.com/rusty4444/hermes-android

Hermes Agent upstream: https://github.com/NousResearch/hermes-agent

## Initial non-goals

- A general-purpose AI app like ChatGPT
- A clone of a cloud provider's interface
- A mobile Hermes runtime that runs models locally
- An app for users of paid cloud services
- Project-operated telemetry, tracking, or analytics

## Technology stack

- **Frontend**: Flutter (Dart)
- **Backend**: Hermes Agent Gateway (self-hosted)
- **Connectivity**: Tailscale / LAN / HTTPS
- **Security**: Android Keystore, flutter_secure_storage
- **Minimum Android version**: Android 10 (API 29), with GrapheneOS compatibility

## Initial milestones

- [ ] The app builds without errors
- [ ] The app connects to a self-hosted Hermes Gateway
- [ ] Chat works with streaming
- [ ] The API key is stored securely
- [ ] The app requests no unnecessary Android permissions
- [ ] XPeta Lab operates no telemetry; SDK metrics are disclosed
