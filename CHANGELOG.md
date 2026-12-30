# Changelog

## Unreleased

- Automatic syncs no longer fail with "rclone exit 1" when Wi-Fi is only up for a moment, as happens
  around sleep and wake when another plugin switches it on and off again. An automatic sync now waits
  until the connection has lasted 10 seconds and is skipped while the device is going to sleep.
- An automatic sync that fails because the network went away no longer shows an error message, and
  no longer blocks the next attempt for 5 minutes. Failures while online are reported as before.

## 1.0.0

First release.

- Syncs a local folder from any rclone remote, in the background, when Wi-Fi connects or on demand.
- Copy mode (never deletes) and mirror mode (deletes local files gone from the remote, with a safety check
  that refuses to mirror into a folder containing KOReader or its settings).
- Dry-run preview, last-sync log, and a setup check.
- Settings in the menu: source, destination, mode, auto-sync, exclude patterns, extra rclone flags.
- **Download rclone:** gets the official rclone v1.76.0 binary for the device from rclone.org, checks it
  against pinned SHA256 hashes, and keeps it in the settings folder, so plugin updates don't remove it.
- KOReader's `*.sdr` folders (reading progress, highlights) are excluded by default.
