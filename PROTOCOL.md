# Syncliko Protocol v1

Wire protocol between the macOS app (server) and the Android app (client).
Both implementations MUST pass the shared test vectors in [`protocol/vectors.json`](protocol/vectors.json).

## 1. Transport

- TCP + **TLS 1.3**, mutual authentication. Each side presents a long-lived **self-signed ECDSA P-256** certificate.
- Trust is **pinned**: a peer is accepted only if `SHA-256(DER of leaf certificate)` matches a fingerprint learned during pairing. Normal CA/hostname validation is NOT used.
- The macOS app listens on TCP port **47823** (falls back to an ephemeral port if busy) and advertises Bonjour service `_syncliko._tcp` with TXT records:
  - `v=1` — protocol version
  - `id=<macDeviceId>`
  - `fp=<base64url fingerprint, first 16 chars>` — lets clients pick the right Mac without connecting
- ALPN: `syncliko/1`.
- One TLS connection per paired device. The client reconnects with exponential backoff (0.5 s → 30 s, ±20% jitter).

## 2. Framing

Every message is one frame. All integers are big-endian.

```
+--------+----------------+-----------------+-------------------+-----------------+
| type   | headerLength   | payloadLength   | header            | payload         |
| u8     | u32            | u32             | UTF-8 JSON object | raw bytes       |
+--------+----------------+-----------------+-------------------+-----------------+
```

- Fixed prefix is 9 bytes.
- `headerLength` ≤ 65 536. `payloadLength` ≤ 1 048 576. A larger value is a protocol error and closes the connection.
- The header is a JSON object. Encoders SHOULD emit sorted keys without whitespace. Decoders MUST ignore unknown keys and MUST reject unknown frame types with an `error` frame (and keep the connection open).
- Unknown values of a device's `platform`, an endpoint's `kind` and an error's `code` MUST NOT make the frame undecodable: treat them as `other`, `lan` and `badFrame`.

## 3. Messages

| Type | Name | Direction | Header | Payload |
|---|---|---|---|---|
| `0x01` | `hello` | both, first frame | `protocolVersion`, `deviceId`, `deviceName`, `platform` (`macos`\|`android`), `appVersion`, `paused?` (bool), `features?` (list of strings), `netKey?`, `netPort?`, `net?` (since 0.6, see step 6 below) | — |
| `0x02` | `pairRequest` | client → server | `token`, `deviceId`, `deviceName`, `platform` | — |
| `0x03` | `pairResult` | server → client | `accepted` (bool), `deviceId`, `deviceName`, `reason?` | — |
| `0x10` | `clip` | both | see §4 | first chunk of content |
| `0x11` | `clipChunk` | both | `id`, `offset` | next chunk |
| `0x12` | `ack` | both | `id` | — |
| `0x20` | `ping` | both | `t` (ms since epoch) | — |
| `0x21` | `pong` | both | `t` (echoed) | — |
| `0x30` | `requestLatest` | both | — | — |
| `0x31` | `endpoints` | server → client | `endpoints`: `[{host, port, kind}]`, kind ∈ `lan`\|`tailscale`\|`bonjour` | — |
| `0x40` | `fileOffer` | sender → receiver | `id`, `name`, `mime`, `size?` | — |
| `0x41` | `fileAccept` | receiver → sender | `id`, `offset` | — |
| `0x42` | `fileChunk` | sender → receiver | `id`, `offset` | the file's bytes from `offset` |
| `0x43` | `fileEnd` | sender → receiver | `id`, `size`, `sha256` | — |
| `0x44` | `fileProgress` | receiver → sender | `id`, `offset` | — |
| `0x45` | `fileDone` | receiver → sender | `id` | — |
| `0x46` | `fileCancel` | both | `id`, `reason` | — |
| `0x7F` | `error` | both | `code`, `message` | — |

### Session flow

1. TLS handshake (mutual, pinned — see §5 for the pairing exception).
2. Both sides send `hello`. A `protocolVersion` mismatch → `error{code:"version"}` and close.
3. The server sends `endpoints`. Both sides MAY send `requestLatest`.
4. Either side MAY send `hello` again when its name or `paused` changes; it doesn't restart the session. `paused: true` means the user paused syncing there: the device takes no clips for now, so the other side doesn't send any and says so instead of reporting them as delivered.
5. Steady state: `clip`/`clipChunk`/`ack`, `ping` every 45 s. A side that hears nothing for 120 s closes the connection.
6. Since 0.6 both apps also speak version 2, where all devices form one network, and move a pairing over without asking again. Each side puts `netKey` in its `hello`: the public key it uses there (SubjectPublicKeyInfo, base64url without padding). Since this connection is pinned, the key can be trusted. The Mac then adds that key to its network and sends `hello` again with `netPort`, the port it listens on for version 2, and `net`, the id of the network. The phone connects there and expects to be a member of exactly that network. Only after the first `hello` of version 2 does each side forget the pairing of version 1. A side that doesn't know these fields ignores them, and everything stays as it was.

## 4. Clips

`clip` header fields:

| Field | Type | Notes |
|---|---|---|
| `id` | string (UUID) | unique per clip |
| `origin` | string | `deviceId` of the device where the copy happened |
| `createdAt` | int | ms since epoch, origin clock |
| `kind` | `text` \| `url` \| `image` | |
| `mime` | string | `text/plain;charset=utf-8`, `text/uri-list`, `image/png`, `image/jpeg`, `image/heic` |
| `size` | int | total content bytes |
| `sha256` | string | lowercase hex of the full content |
| `sensitive` | bool | origin marked it as a password/secret. The receiver marks its clipboard the same way (`EXTRA_IS_SENSITIVE`, `org.nspasteboard.ConcealedType`) |

- Content is UTF-8 for `text`/`url` and the encoded image bytes for `image`.
- Content larger than **262 144 bytes** (256 KiB) is split: the `clip` frame carries bytes `[0, 256KiB)`, then `clipChunk` frames with increasing `offset` follow until `size` is reached. Frames of other types MAY be interleaved.
- The receiver verifies `sha256` once all bytes arrive, writes the content to the local clipboard, and sends `ack{id}`.
- Maximum `size` is **20 MiB**. Larger content is not sent.
- Only the newest copy matters. A sender MAY abandon a chunked clip when a newer clip is ready; the receiver drops the incomplete one.
- `kind` is `url` when the trimmed text is a single link: it starts with `http://` or `https://` (in any case), contains no whitespace and has a host. Both implementations apply this same rule.
- A sender waiting for an `ack` MUST allow for the transfer itself: a 20 MiB image takes longer than any fixed timeout on a slow link.

### Echo suppression

- Each side keeps the `sha256` of the last clip it **received**. When the local clipboard changes and the new content's hash equals it, the change is not sent.
- A receiver ignores a clip whose `id` it already received (a clip is sent again if its `ack` got lost), and one whose `origin` is itself.
- macOS additionally tags pasteboard items it writes with type `com.syncliko.origin`. Android adds the extra `com.syncliko.origin` to `ClipDescription`.

### Latest-wins and `requestLatest`

The receiver of `requestLatest` answers with its most recent clip if it is younger than **120 s**, the requester hasn't acknowledged it yet and it didn't originate there. Otherwise it does not answer: sending an old clip again would overwrite whatever was copied on the requester since.

Ordering is arrival order (clocks are not trusted), with one exception. If both sides copied something while apart, both deliver it within the first **5 s** of the new connection (plus 1 s per 100 KB, for big clips on slow links). There the clip with the later `createdAt` wins on both sides, and the other one goes only to history.

## 5. Pairing

1. The Mac opens a **pairing window** (5 min) and shows a QR code with the URL:
   ```
   syncliko://pair?v=1&id=<macDeviceId>&n=<url-encoded name>&fp=<base64url sha256>&t=<base64url 16-byte token>&p=<port>&h=<host1>,<host2>,...
   ```
   `h` lists candidate hosts: LAN IPv4 addresses, Tailscale 100.x addresses, Tailscale MagicDNS name.
2. The client connects to any host, pins the server certificate against `fp`, and presents its own certificate.
3. During the pairing window the server accepts **unknown** client certificates on a *provisional* connection. The only allowed first frame there is `pairRequest`. Anything else → close. A client the server already trusts may send `pairRequest` too (it was unpaired on the client only); it is confirmed like any other.
4. The server checks `token` (constant-time compare, single use), asks the user to confirm on the Mac, stores the client's certificate fingerprint, and replies with `pairResult{accepted:true}`. Then the session continues normally from the `hello` step.
5. Base64url is used without padding (RFC 4648 §5).

## 6. Error codes

`version`, `unauthorized`, `badFrame`, `unknownType`, `tooLarge`, `hashMismatch`, `pairingClosed`, `badToken`, `rejected`.

## 7. Files

Files are sent on purpose, one by one. They are saved, not put on the clipboard, and have nothing to do with "the newest copy wins".
A device that takes files says so with `"files"` in the `features` of its `hello` (since 0.5). File frames MUST NOT be sent to one that doesn't.

- Each direction moves one file at a time; the rest wait in the sender's queue.
- `fileOffer` starts a transfer. `id` is new for every transfer: 1 to 64 characters of `A-Z a-z 0-9 -`, such as a UUID. `size` is missing when the sender doesn't know it.
  A file is offered once per connection.
- The receiver answers an offer with one of:
  - `fileAccept`, whose `offset` is the number of bytes it already holds for this `id` (0 for a new file);
  - `fileDone`, if it finished this `id` before (its `fileDone` got lost);
  - `fileCancel`, if it has no room for the file (`noSpace`), its user cancelled this `id` before (`cancelled`) or it can't take the file for another reason (`failed`).
- The accepted offset is also the first progress of this connection. The sender goes on exactly from there, even if more was confirmed on an earlier connection, and
  carries nothing over from it. An offset beyond the size is an error: `fileCancel{failed}`.
- `fileChunk` frames follow, each up to 262 144 bytes and starting where the previous one ended. After writing one, the receiver sends `fileProgress` with the number of bytes it has.
  The sender MUST NOT run more than 2 MiB (2 097 152 bytes) ahead of that, so a clip or a pong never waits behind more.
- `fileEnd` carries the size and the SHA-256 (lowercase hex) of the whole file, not only of what this connection moved. The receiver checks both, puts the file in its place and
  only then answers `fileDone`, on whatever connection is open by then. If they don't match, or a chunk is out of place, too big or too far ahead, it drops the data and answers
  `fileCancel{failed}`.
- If the connection breaks, the sender offers the same `id` on the next one. An offer with another `id` means it has given up on the unfinished file. The receiver may also drop an
  unfinished file that isn't offered again within 30 s of a new connection.
- A sender that is owed an answer to its offer (unless the receiver is paused) or to a chunk closes the connection when it neither hears anything nor gets any data out for 30 s, and
  goes on with the next one. Once all bytes are confirmed, it waits up to 10 minutes for `fileDone`. After three such closes in a row that got the file no further, it gives up:
  `fileCancel{failed}`.
- While syncing is paused on the receiver, it holds the offer of a new file and answers when it is resumed. Any other offer is answered all the same: what has started is finished.
- `fileCancel` ends a transfer from either side. `reason` is `cancelled` (by the user), `noSpace` or `failed`; treat unknown reasons as `failed`. A sender that gave up on an offered file
  while there was no connection says so after the receiver's `hello` on the next one.
- Frames about an `id` that isn't the current one are ignored: they crossed a cancel or a reconnect.
- `name` is a display name, not a path: receivers MUST strip separators (`/`, `\`, `:`), control characters and leading dots. Both apps also shorten it to 200 bytes, keeping the extension.
- Clips and control messages go before file data. `fileChunk` and `fileEnd` keep their order.
