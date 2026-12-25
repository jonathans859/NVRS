# NVRS — Non-Visual Remote Speech

Mirrors everything NVDA speaks, in real time and with full prosody, to a
dedicated iPhone or Mac app over Tailscale or the local network — listen on
AirPods with the phone in your pocket while the PC is across the room.

Two parts, one repo:

| Path | What |
|---|---|
| `addon/` | NVDA add-on (Python, stdlib only): captures every speech sequence via `speech.extensions.pre_speechQueued` (SayAll included), serializes it as NDJSON, serves it over TCP on every interface, so the app can reach it over Tailscale, Wi-Fi or Ethernet. |
| `ios/` | SwiftUI app for iPhone and Mac (one codebase, two Xcode projects): connects out, reconstructs speech with `AVSpeechSynthesizer` (pitch/rate/volume offsets, language switches, spelling mode, breaks, capital beeps), plays in the background, keeps a capped log of what was spoken. |

The wire format is documented in [PROTOCOL.md](PROTOCOL.md). The transport
is abstracted on both sides (`SpeechTransport`), so a relay (e.g. WSS via a
VPS) can be added later without touching the rest.

## NVDA add-on

- Build: `python tools/build_addon.py` → `dist/nvrs-<version>.nvda-addon`;
  install via NVDA's Tools → Add-on store → Install from external source.
- Configure under NVDA menu → Preferences → Settings → NVRS: port
  (default 6877) and shared secret (required — the server refuses
  connections without one).
- The add-on listens on **all** interfaces, so the app can connect over
  Tailscale, home Wi-Fi or Ethernet — whichever route the two share. Windows
  Firewall may ask to allow `nvda.exe` the first time; it has to be allowed
  for at least the network you connect over. The stream is plaintext, so on
  a network you don't control (café, hotel, conference) use Tailscale, which
  encrypts it.
- **NVDA+Shift+N** toggles muting the stream (reassignable under Input
  Gestures → NVRS). Muting also stops the phone mid-utterance.
- **Mute this PC's speech while the app is connected** (off by default) makes
  the PC go quiet for as long as the app is connected, so only the phone
  speaks. It flips the Windows audio-session mute on nvda.exe — the synth
  still runs and every index fires as usual, so SayAll, pause and stop behave
  exactly as they do without the add-on; only the speakers are cut. Beeps and
  earcons go quiet too (the phone plays those as well). The PC unmutes itself
  when the app disconnects, when NVDA exits, and when the stream mute above
  is turned on. **NVDA+Shift+M** toggles it mid-session, as does the *Mute PC
  speakers* switch in the app.
- Targets NVDA 2025.1+; verified against 2026.1.1 source. Falls back to
  patching `SpeechManager.speak` if `pre_speechQueued` is missing.
- `python tools/selftest_mute.py` drives the whole PC-mute flow (connect →
  mute, app toggle, shortcut, disconnect → unmute) against the real
  transport and the real Windows audio session, without NVDA installed.
- `python tools/selftest_auth.py` drives the handshake against the real
  transport: a fresh nonce per connection, a replayed response refused, and
  the legacy cleartext handshake refused with a reason the app can show.
- `python tools/selftest_heartbeat.py` lets a client go silent without closing,
  as a phone in a dead spot does, and checks that the add-on drops it (and so
  unmutes the PC) in seconds, while an older app without pings is left alone.

## iOS app

Configure host (any address the PC answers on — its Tailscale IP or
MagicDNS name, or its LAN address), port, and the same shared
secret in Settings. Pick any installed iOS voice and baseline rate/pitch/
volume — NVDA's prosody changes apply *relative to* that baseline. Two-finger
double tap (magic tap) mutes/unmutes local speech anywhere in the app,
including the speech log and diagnostics sheets.

A **Mute PC speakers** switch appears next to the connection status when the
PC has that opted in (see the add-on section above); it mutes and unmutes the
PC's own audio from here, and follows along when NVDA+Shift+M is pressed at
the other end.

Background playback uses the `audio` background mode. With "Stay awake in
background" on (the default), a silent engine keeps rendering while
connected so iOS never suspends the app — speech reaches the phone in your
pocket even after long quiet stretches (idle mode mixes with other audio
instead of ducking it, and uses a long IO buffer to keep battery cost low).
With it off, the session lapses ~2 min after the last speech and the app
reconnects on next foreground.

## Mac app

`NVRSMac` is the same app for macOS 14+, built from the same sources
(`ios/project-mac.yml`). It runs from the menu bar, with no Dock icon: the
menu shows the status and has Connect/Disconnect, Reconnect and the mute
switches, and **Open NVRS** brings up the full window with Settings. The
window opens by itself on a first launch, when no PC is configured yet.

## Sound credits

`ios/NVRS/Sounds/` contains sound effect files from
[NVDA](https://github.com/nvaccess/nvda) (NV Access Limited, GPL v2), so the
phone can play the same earcons (browse/focus mode, errors, suggestions,
screen curtain) the PC plays.

## CI / TestFlight

`.github/workflows/testflight.yml` runs on every push touching `ios/**`:
the unit tests first, then both platforms are built and uploaded to
TestFlight with the `asc` CLI. The pipeline itself lives in the shared
`jonathans859/apple-ci` workflows. No Mac needed locally: the Xcode
projects are generated by XcodeGen from `ios/project.yml` and
`ios/project-mac.yml`, and signing is Apple cloud signing (automatic
signing + ASC API key + `-allowProvisioningUpdates`).

Required repo secrets:

| Secret | Contents |
|---|---|
| `ASC_KEY_ID` | App Store Connect API key ID |
| `ASC_ISSUER_ID` | ASC issuer UUID |
| `ASC_KEY_P8` | Full text of the `.p8` key file |
| `APPLE_TEAM_ID` | Apple Developer team ID |
| `APPLE_DEV_CERT_P12` | Cached Apple Development cert (legacy-format .p12, base64). One certificate is shared by every repo on the account; without it each runner mints a new one until Apple's cap breaks signing everywhere |
| `APPLE_DEV_CERT_P12_PASSWORD` | Its password |

One-time prerequisites: the App ID `com.jonathan859.nvrs` exists (done) and
an **App Store Connect app record** for it (My Apps → ＋ → New App — cannot
be created via the API; the upload fails with "Couldn't find app" without it).
