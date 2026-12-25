# NVRS wire protocol (v1)

Newline-delimited JSON (NDJSON) over a raw TCP socket. The NVDA add-on
listens on all interfaces; the iOS app connects out to
`<pc-address>:<port>` (default port **6877**), over a tailnet or a plain
LAN. UTF-8 throughout; one JSON
object per line.

## Versioning

The protocol version is a single integer, versioned **independently of either
half's release version**: the add-on and the app ship on their own schedules, and
what has to agree is this wire contract, not their marketing numbers.

It is bumped **only for breaking changes** — a removed or redefined field, or a
change to the framing. Additive changes (a new field, a new control message
`type`) must **not** bump it, because:

> **Both ends ignore what they do not recognise.** Unknown top-level `type`
> values and unknown keys are skipped, never treated as errors.

That rule is what keeps the number stable enough to be worth checking.

Current version: **1**. Both halves also declare the oldest version they still
speak; peers are compatible when the two ranges overlap.

## Handshake

The add-on speaks first, before it reads anything, with a challenge:

```json
{"type": "challenge", "nonce": "<64 hex chars>", "scheme": "hmac-sha256"}
```

The nonce is 32 random bytes as hex, **fresh on every connection**. The client
answers it rather than sending the secret:

```json
{"auth": "<response>", "authScheme": "hmac-sha256", "protocol": 1, "minProtocol": 1, "client": "NVRS app"}
```

where the response is lowercase hex

```
HMAC-SHA256(key = <shared secret> as UTF-8, message = <nonce> as ASCII)
```

The nonce is hashed **as sent** — its own hex characters, not the bytes it
decodes to. That deliberately removes a decoding step the two ends would
otherwise have to agree on, which is a classic way for peers to derive
different keys while both believing they used the same secret. Comparison is
constant-time, and case-insensitive because hex case carries no meaning.

Answering a challenge proves knowledge of the secret without transmitting it,
so a listener on the network learns nothing reusable: the response is bound to
a nonce that will never come up again. It does **not** encrypt what follows —
the speech stream is plaintext, and a listener still reads it. Use Tailscale on
a network you do not control.

### The legacy cleartext handshake

An app predating the challenge ignores the unrecognised `type` and sends the
secret itself, with no `authScheme`:

```json
{"auth": "<shared secret>", "protocol": 1, "minProtocol": 1, "client": "NVRS app"}
```

Since 0.5.0 the add-on refuses this (`ALLOW_LEGACY_PLAINTEXT_AUTH` in
`transport.py`), logs a warning naming the device, and sends
`{"type": "error", "code": "auth", "message": "…"}` before closing. **The
challenge buys nothing while the old handshake is accepted**: the secret of
whoever still uses it can be read off the network. Every app released since
0.1.0 b3 answers the challenge.

The protocol version stays at 1 all the same. Apps that answer the challenge
announce protocol 1 too, so a minimum of 2 would refuse exactly the ones that
do it right.

Adding the challenge is itself *additive* and so does **not** bump the protocol
version: an old app is unaffected by a `type` it skips.

The app never sends the legacy handshake. If no challenge arrives within 5 s,
or the challenge names a scheme it cannot compute, it closes the connection,
tells the user to update the side that is behind, and stops retrying. Falling
back would hand the secret to whatever machine answers at that address, for
example on a foreign Wi-Fi network that reuses the PC's LAN address.

**A handshake with no `protocol` key means protocol 1.** Versions of the app
predating this section sent only `auth`, and must keep working.

If the versions are incompatible the add-on sends an error and *then* closes:

```json
{"type": "error", "code": "protocol", "message": "<which half to update, and where from>"}
```

The message says which side is out of date, because that is the only actionable
part. Closing silently would be indistinguishable from a wrong shared secret, a
firewall, or the PC being unreachable.

Otherwise the add-on replies first with:

```json
{"type": "hello", "protocol": 1, "minProtocol": 1, "server": "NVRS add-on"}
```

**No `hello` means protocol 1** — add-ons predating this section send none, and
an app must not treat that silence as a fault. Immediately after, the add-on
sends the current `synthConfig` and the current `pcMute` state.

## Server → client messages

Messages with a top-level `"type"` key are control messages; anything else is
a speech envelope.

### Speech envelope

One NVDA `SpeechSequence` (the fully processed form NVDA hands to the
synthesizer — symbols expanded, spelling already split into characters):

```json
{
  "seq": 1234,
  "priority": "now|next|normal",
  "ts": 1737200000.123,
  "items": [
    {"type": "text", "value": "Hello world"},
    {"type": "pitch", "offset": 30},
    {"type": "rate", "offset": -5, "multiplier": 0.5},
    {"type": "volume", "offset": 0},
    {"type": "lang", "lang": "de_DE"},
    {"type": "characterMode", "on": true},
    {"type": "break", "ms": 300},
    {"type": "phoneme", "ipa": "…", "text": "fallback text"},
    {"type": "index", "index": 42},
    {"type": "endUtterance"},
    {"type": "beep", "hz": 550, "ms": 50, "left": 50, "right": 50}
  ]
}
```

Prosody items (`pitch`, `rate`, `volume`): NVDA commands carry *either* an
offset (added to the 0–100 base setting) *or* a multiplier, never both. When
`multiplier` is present use it; otherwise use `offset`; `offset: 0` with no
`multiplier` means *reset to base*. The receiver applies these relative
changes on top of its **own local baseline**, not NVDA's.

`lang` may be `null` → revert to the default voice. `characterMode` brackets
runs of single-character strings that should be spoken as characters.
`index` markers have no audio effect (kept for a future transcript view).
`endUtterance` forces an utterance break.

### Control messages

```json
{"type": "cancel"}
```
Stop current speech and clear the queue immediately (mirrors NVDA's own
interrupt). A speech envelope with `"priority": "now"` implies the same
before speaking.

```json
{"type": "beep", "hz": 550, "ms": 50, "left": 50, "right": 50}
```
A standalone beep outside any speech sequence (progress bars, add-on
sounds; captured via NVDA's `tones.decide_beep`). Played immediately on
arrival, independent of the speech queue. Beeps *inside* speech sequences
travel as envelope items instead (`isSpeechBeepCommand` beeps are not
forwarded here, avoiding doubles).

```json
{"type": "pause", "paused": true}
```
NVDA's speech was paused or resumed (the shift key; captured via
`speech.extensions.post_speechPaused`). It reaches NVDA's *synth driver*
rather than the speech sequence, so it cannot ride along in an envelope and
travels as its own message. The client holds playback where it is and
resumes from the same point — a pause, not a cancel. A `cancel` clears the
paused state, mirroring NVDA, which does the same. Older NVDA builds without
the extension point simply never send it.

```json
{"type": "wave", "name": "focusMode"}
```
The PC played a wave-file earcon (captured via `nvwave.decide_playWaveFile`;
`name` is the basename without extension). The app plays its bundled copy of
known sounds (NVDA's core earcons) and ignores unknown names — the actual
files live on the PC.

```json
{"type": "synthConfig", "synth": "oneCore", "voice": "…", "voiceName": "…",
 "lang": "en_US", "rate": 50, "pitch": 50, "volume": 100}
```
Sent at connect and whenever NVDA's synth settings change. Informational for
the iOS app in v1 (offsets are applied to the phone-local baseline), but
carried so a future client can mirror the PC baseline exactly. All fields
except `type` and `synth` are optional (drivers vary).

```json
{"type": "pcMute", "muted": true, "allowed": true}
```
State of the PC's own audio output. `muted` is true while the add-on holds
NVDA's Windows audio session muted (speech, beeps and earcons alike — they
all reach the client anyway). `allowed` reflects the *Mute this PC's speech
while the app is connected* checkbox in NVDA's NVRS settings: when false the
add-on ignores `setPCMute` and the client should not offer the control.

Sent after the handshake and on every change, including changes made on the
PC side (NVDA+shift+m). The add-on unmutes on its own when the last client
disconnects, so a client that vanishes never leaves the PC silent.

```json
{"type": "pong"}
```
The answer to a `ping`; see *Heartbeat*.

## Client → server messages

Same NDJSON framing, in the other direction. Unparseable lines are ignored;
lines longer than 4096 bytes drop the connection.

```json
{"type": "setPCMute", "muted": true}
```
Request muting (or unmuting) of the PC's own audio output. Omit `muted` to
toggle whatever the add-on currently has. The add-on replies with a `pcMute`
message in every case, including refusals (`allowed: false`) — the reply, not
the request, is the source of truth.

```json
{"type": "ping"}
```
"Still here, and what you sent arrived." See *Heartbeat*.

## Heartbeat

A phone that loses its signal closes nothing, so for up to half a minute the
connection looks fine at both ends: the add-on keeps the PC's own speech muted
for a phone that hears nothing, and the app takes a dead link for NVDA having
nothing to say. Since add-on 0.5.0 both ends notice within seconds.

- The client sends `ping` right after `hello`. The add-on answers every `ping`
  with `pong`. An older add-on ignores it; a client that has never had a `pong`
  sends no more pings and must not read anything into the silence.
- After that, the client sends a `ping` as soon as it has received anything
  other than a `pong`, and at least every 10 s. If nothing at all arrives for
  3 s after a `ping`, it drops the connection and opens a new one.
- The add-on drops a client that has pinged before if it stays silent for 3 s
  after being sent something, or for 35 s altogether. A client that never
  pings is an older app and is left to TCP keepalive (about half a minute).

Both messages are additive and don't bump the protocol version.
