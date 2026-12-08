# Handoff

Send files and text between computers on the same network, with no cloud upload, no USB stick and no account.
Open Handoff on both machines, pick a nearby device, and the other person gets an Accept/Decline prompt.

![Sending a file with Handoff](docs/TransferExample.gif)

## Features

- **Finds nearby devices on its own.** No IP addresses to type. Each device gets a friendly alias, like
  "Caffeinated Walrus #1234", and the real hostname is never shared.
- **Files up to 10 GB**, sent in 1 MB chunks with a live progress bar on both sides.
- **Text snippets** (links, commands, codes) that arrive exactly as sent, with a Copy button.
- **Nothing arrives without consent.** The receiver accepts or declines every transfer, and unanswered offers
  expire after 60 seconds.
- **Handles failures.** If the sender runs into a problem mid-transfer, the receiver hears about it within
  seconds. If either computer drops off, the other side shows a clear error once it notices. Either way the
  half-written file is cleaned up. Existing files are never overwritten (`report (1).zip`).

## Tech stack

- **Backend:** Java 25, Spring Boot. A REST API with no database, since all state is in memory. UDP multicast
  handles discovery, and a peer-to-peer HTTP API moves the data between devices.
- **Frontend:** React and Vite (`frontend/`).

## Quick start

Requires Java 25 and Node 18+. Run both parts on each computer you want to use:

    # Terminal 1: the backend (API on port 8080)
    cd handoff
    ./mvnw spring-boot:run

    # Terminal 2: the UI
    cd frontend
    npm install
    npm run dev

Then open http://localhost:5173. Do the same on a second computer on the same network, and the two will see
each other under **Send**.

To try it on one machine, see [Running two instances on one machine](#running-two-instances-on-one-machine)
and [`frontend/README.md`](frontend/README.md).

API docs (Swagger UI) are at `http://localhost:8080/swagger-ui.html` while the backend is running.

## Security

Handoff v1 is meant for **trusted networks** such as your home or office. There's no device pairing or
encryption yet: anyone on the same network running Handoff can send you an offer (you still have to accept it),
and transfers aren't encrypted. Pairing and encryption are planned for v2.

## Roadmap

- **v1** (done): device discovery, file and text transfer, live progress, and the web UI
- **v1.5:** sending whole folders
- **v2:** security, meaning device pairing and encrypted transfers
- **v3:** quality-of-life improvements

## How it was built

I built Handoff to learn backend development, so I wrote the Java/Spring Boot backend myself, using AI as a
tutor and reviewer rather than to write the code.

The frontend was built by an AI teammate. [`Frontend-Dev-Instructions.md`](Frontend-Dev-Instructions.md) sets
up "Jordan", an AI frontend developer, to work with me the way a real frontend teammate would:

- **Requests come in as GitHub issues.** Jordan writes what the UI needs from the API, with example responses
  and acceptance criteria, and I build it.
- **Jordan only sees the API from the outside.** Jordan works from the README, Swagger and real HTTP responses,
  and never reads or reviews backend code. If the docs and the behavior disagree, that's a bug for me to fix.
- **PRs get reviewed by testing behavior.** Jordan runs the PR's code on separate ports, checks it against the
  issue, and comments on the PR. Decisions get settled in the issue and PR threads.
- **The UI in `frontend/` was written by Jordan**, using only the documented API.

This kept me in charge of the backend design while giving me the kind of feedback a real API consumer gives.
The issue and PR history on this repo is that collaboration.

## API

### Devices

| Method | Endpoint        | Description                                      |
|--------|-----------------|--------------------------------------------------|
| GET    | `/api/identity` | This device's identity                           |
| GET    | `/api/devices`  | Other Handoff devices currently on the network   |

`GET /api/identity`

    { "alias": "Caffeinated Walrus", "number": 1234, "id": "a8k2xq" }

`GET /api/devices`

    {
      "data": [
        { "alias": "Soggy Narwhal", "number": 42, "id": "k3m9zp" }
      ]
    }

Devices are sorted alphabetically by `alias` (case-insensitive), with `number` as a tiebreaker.
This device is never included in its own list.

### Transfers

Called by the frontend:

| Method | Endpoint                             | Body                                      | Description                                        |
|--------|--------------------------------------|-------------------------------------------|----------------------------------------------------|
| POST   | `/api/transfer/start`                | JSON `{ deviceId, fileName, fileSize }`   | Offer a file to a peer. Returns right away in `PENDING` |
| POST   | `/api/transfer/start-text`           | JSON `{ deviceId, text }`                 | Offer a text snippet to a peer. Returns right away in `PENDING`; the text is sent automatically once accepted (see [Text transfer](#text-transfer)) |
| GET    | `/api/transfer`                      | –                                         | All transfers this device knows about, newest first |
| GET    | `/api/transfer/incoming`             | –                                         | Offers waiting for this user's decision (poll this) |
| POST   | `/api/transfer/{transferId}/respond` | JSON `{ accepted }`                       | Accept or decline an incoming offer                |
| POST   | `/api/transfer/{transferId}/send`    | multipart `file`                          | Upload the file for an accepted outgoing transfer  |
| GET    | `/api/transfer/{transferId}/status`  | –                                         | Current state of a transfer                        |

Called by another device's backend (not for the browser):

| Method | Endpoint                                  | Description                                          |
|--------|-------------------------------------------|------------------------------------------------------|
| POST   | `/api/peer/transfer/request`              | Receive an offer and wait for the local user's decision |
| POST   | `/api/peer/transfer/{transferId}/upload`  | Receive one chunk of the file (see below)            |
| POST   | `/api/peer/transfer/{transferId}/upload-text` | Receive the text of an accepted text transfer, as a `text/plain; charset=UTF-8` body |
| POST   | `/api/peer/transfer/{transferId}/transfer-failed` | The sender failed while sending. The body is the failure reason as `text/plain; charset=UTF-8`. The receiver marks its side `FAILED` with that reason and deletes any partial file. Does nothing if the transfer already finished; `409` for one of the receiver's own outgoing transfers |

The sender uploads the file in 1 MB chunks, one request per chunk. Each request has an
`application/octet-stream` body and a `Content-Range: bytes {start}-{end}/{total}` header that says
where the chunk goes in the file. `start` and `end` are byte positions and both are included, so a
chunk holds `end - start + 1` bytes. Chunks don't carry the file name. The receiver already has it
from the offer.

Transfer endpoints return a `TransferView`:

    {
      "transferId": "3f2b…",
      "peerDeviceId": "a8k2xq",
      "peerAlias": "Soggy Waffle",
      "peerNumber": 4070,
      "fileName": "photo.jpg",
      "fileSize": 204800,
      "state": "COMPLETE",
      "bytesTransferred": 204800,
      "outgoing": false,
      "error": null,
      "createdAt": "2026-11-14T15:02:11Z",
      "updatedAt": "2026-11-14T15:02:19Z",
      "completedAt": "2026-11-14T15:02:19Z",
      "savedAs": "photo (1).jpg",
      "type": "FILE",
      "textLength": null,
      "text": null,
      "errorSource": null
    }

The same transfer as a text snippet, on the receiving side after it's `COMPLETE`:

    {
      "transferId": "c1a9…",
      "peerDeviceId": "tuua3v",
      "peerAlias": "Unhinged Goose",
      "peerNumber": 4165,
      "fileName": null,
      "fileSize": null,
      "state": "COMPLETE",
      "bytesTransferred": 0,
      "outgoing": false,
      "error": null,
      "createdAt": "2026-11-30T15:02:11Z",
      "updatedAt": "2026-11-30T15:02:15Z",
      "completedAt": "2026-11-30T15:02:15Z",
      "savedAs": null,
      "type": "TEXT",
      "textLength": 26,
      "text": "ssh mike@10.0.0.12 -p 2222",
      "errorSource": null
    }

- `type` is `"FILE"` or `"TEXT"`, on both sides. Use it to pick the offer wording and the Complete screen.
- `fileName`, `fileSize` and `savedAs` are `null` for text transfers, on both sides.
- `textLength` is the snippet's length in characters, so an incoming text offer can say "142 characters"
  before it's accepted. `null` for file transfers. It's counted the way Java counts `String.length()`,
  so an emoji counts as 2.
- `text` is the snippet itself. It's only set on the **receiving** side, and only once the transfer is
  `COMPLETE`. It's `null` on the sending side, before `COMPLETE`, and for file transfers.
- `peerAlias` and `peerNumber` are the other device's name, so an incoming offer can show who it's
  from without looking it up in `/api/devices`.
- `bytesTransferred` counts up while the transfer is `TRANSFERRING`, so `bytesTransferred / fileSize`
  can drive a progress bar. It stays `0` for text transfers.
- `error` explains a `FAILED`, `EXPIRED` or automatically `DECLINED` transfer, and is `null` otherwise.
- `errorSource` says which device wrote the `error` text:
  - `"LOCAL"`: this device wrote it. Words like "this device" mean this machine.
  - `"PEER"`: the text came from the other device. That happens when the sender reports a failure
    to the receiver (see [Transfer states](#transfer-states)), or when the receiver
    declines an offer automatically, for example a file over its size limit.
  - `null` whenever `error` is `null`.

  It's about who wrote the message, not whose fault it was. For example, "Soggy Waffle went offline"
  is `LOCAL`: it's about the other device, but this device wrote it. Use `"PEER"` to word the message
  as coming from the other device, such as "Soggy Waffle reported: …". A receiver whose sender failed
  might see:

      { "state": "FAILED", "error": "Couldn't read the file on this device", "errorSource": "PEER", … }
- `updatedAt` is the last time the state changed or bytes arrived.
- `completedAt` is when the transfer finished, successfully or not. `null` until then.
- `savedAs` is the file name the receiver actually saved, which differs from `fileName` when a file
  with that name already existed. Only set on the receiving side once the transfer is `COMPLETE`.
  It's a bare file name, never a full path.

### Errors

All errors use the same shape:

    { "timestamp": "...", "status": 409, "error": "Conflict", "message": "..." }

| Status | When                                                                                      |
|--------|-------------------------------------------------------------------------------------------|
| 400    | Invalid input: missing or invalid JSON, a missing field, a `fileSize` of 0 or less (empty files can't be sent), empty or blank `text`, a missing `file` part, or a file whose size doesn't match the offer. `message` says what's wrong |
| 404    | Unknown endpoint or transfer ID, or the peer is no longer on the network                  |
| 405    | Wrong HTTP method for the endpoint                                                        |
| 409    | Transfer isn't in the right state (e.g. `/send` before it was accepted, or `/respond` after the offer expired or was answered) |
| 413    | `fileSize` is over the 10 GB limit (checked at `/start`), or `text` is over the 1 MB limit (checked at `/start-text`). Both are checked before the receiver sees the offer |
| 415    | Wrong or missing `Content-Type` (JSON endpoints need `application/json`, `/send` needs `multipart/form-data`, `/upload-text` and `/transfer-failed` need `text/plain`) |
| 502    | The peer couldn't be reached or rejected the upload. The transfer is marked `FAILED`     |
| 500    | Unexpected error on this device                                                           |

## Device identity

Each device has three identifying fields:

| Field    | Example              | Notes                                                        |
|----------|----------------------|--------------------------------------------------------------|
| `alias`  | `Caffeinated Walrus` | Random adjective + noun, meant for display                    |
| `number` | `1234`               | Random number from 1 to 4999, no leading zeros                |
| `id`     | `a8k2xq`             | 6 lowercase alphanumeric characters, used to tell devices apart |

On first run, Handoff generates the identity and writes it to `~/.handoff/config.properties`.
Later runs read from that file, so a device keeps the same identity across restarts and peers
see a stable name rather than a new one each session.

A new identity is generated if the config file is deleted, can't be read, is missing a field,
or was written by an older config version. To get a new alias, delete the file and restart.

## Device discovery

Each running instance announces itself to the local network every ~1.5 seconds over UDP
multicast (`239.255.1.1:4445`) and listens for announcements from other instances.
A device that hasn't been heard from for 6 seconds is dropped from `/api/devices`.

Both devices must be on the same network, and that network must allow multicast traffic.
Some guest or corporate Wi-Fi networks block it.

## File transfer

A transfer takes two steps: the sender asks permission, then uploads the file once the receiver accepts.

1. **Sender UI** calls `POST /api/transfer/start` with the peer's `id`, the file name and size.
   It returns right away with the transfer in `PENDING`, and the offer is sent to the peer in the background.
2. **Receiver UI** polls `GET /api/transfer/incoming`, shows the offer to the user, and calls
   `POST /api/transfer/{transferId}/respond` with `{ "accepted": true }` or `false`.
   The receiver has 60 seconds to answer.
3. **Sender UI** polls `GET /api/transfer/{transferId}/status` until the state becomes `ACCEPTED`,
   `DECLINED`, `EXPIRED` (no answer within 60 seconds) or `FAILED`.
4. If accepted, **sender UI** calls `POST /api/transfer/{transferId}/send` with the file as multipart
   field `file`. Its size must match the `fileSize` sent to `/start`. The sender's backend sends the
   file to the peer in 1 MB chunks, and the peer writes each one into its download folder.
5. Either side can check progress with `GET /api/transfer/{transferId}/status`.

The transfer stays `ACCEPTED` with `bytesTransferred: 0` while the browser uploads the file to its
own backend, because Spring only hands the file over once that upload is finished. It switches to
`TRANSFERRING` as soon as bytes start moving to the peer. For a large file this can take a few
seconds, so the sender UI should show its own "preparing" state during that upload.

After a page refresh, `GET /api/transfer` lists every transfer this device still knows about, so the UI
can pick up where it left off.

### Transfer states

| State          | Meaning                                         |
|----------------|-------------------------------------------------|
| `PENDING`      | Offered, waiting for the receiver to decide     |
| `ACCEPTED`     | Accepted, no bytes sent to the peer yet         |
| `TRANSFERRING` | Bytes are moving to the peer, `bytesTransferred` is counting up |
| `COMPLETE`     | File was saved on the receiver, or the text was delivered |
| `DECLINED`     | Receiver said no, or the offer was rejected automatically (`error` says why) |
| `EXPIRED`      | Receiver didn't answer within 60 seconds        |
| `FAILED`       | Something went wrong, such as the peer going offline (`error` says what, `errorSource` says which device wrote it) |

Transfers are kept in memory only and are cleared on restart. Finished transfers
(`COMPLETE`, `DECLINED`, `EXPIRED`, `FAILED`) are removed 5 minutes after they finish.

If the sender fails while sending a file or text (for example, it can't reach the receiver for a
chunk, or something goes wrong on its side), it tells the receiver right away. The receiver's transfer
becomes `FAILED` within a few seconds, with the same `error` the sender shows and
`errorSource: "PEER"`, and any partial file is deleted. This is best effort: if the receiver can't be
reached either, nothing more happens and the timeouts below take over.

The notice is only sent once sending has started. It isn't sent when `/send` is rejected before
sending begins (for example, a file whose size doesn't match the offer), because the transfer stays
`ACCEPTED` on both sides and the sender can call `/send` again.

Stuck transfers are checked every 30 seconds. These timeouts cover the cases where the sender can't
send that notice, such as its app being closed or crashing:
- An `ACCEPTED` transfer whose file is never sent is marked `FAILED` after 10 minutes.
- A `TRANSFERRING` transfer that receives no bytes for 1 minute (for example, the sender's app was
  closed) is marked `FAILED` with "The sender stopped sending bytes", and the partial file is deleted.

Because of the 30-second check interval, a stuck transfer can take up to 30 seconds longer than
these timeouts to be marked `FAILED`.

### Received files

Files are saved to `~/Downloads/Handoff` by default (see `HANDOFF_DOWNLOAD_DIR` below).
The file name comes from the offer. The offer is UTF-8 JSON, so any character makes it through
intact: macOS screenshot names (which have a narrow no-break space before AM/PM), emoji, and
non-Latin scripts. The receiver cleans the name once, when the offer arrives, so the name in its
incoming offer and `fileName` is the same name it saves under:
- Directory parts are removed, so `../../notes.txt` becomes `notes.txt`.
- Control characters are removed.
- Names like `.`, `..` or a blank name become `untitled`.

Existing files are never overwritten. If `report.zip` already exists, the new file is saved as
`report (1).zip`, then `report (2).zip`, and so on. The receiver's `savedAs` field shows which
name was used.

If a transfer fails partway through, the partial file is deleted: when a chunk can't be received or
saved (for example, a bad `Content-Range` header or a disk error), when the sender stops sending
(see the timeouts above), or when the receiving app is shut down normally.

The maximum file size is 10 GB. Larger offers are rejected at `/start` with a `413`.
Empty files (`fileSize` of 0) are rejected at `/start` with a `400`.

## Text transfer

A text snippet (a link, a command, a code) is sent with one call from the sender's UI. There's no
`/send` step: the sender's backend sends the text itself as soon as the receiver accepts.

1. **Sender UI** calls `POST /api/transfer/start-text` with the peer's `id` and the `text`:

       { "deviceId": "5mem8t", "text": "ssh mike@10.0.0.12 -p 2222" }

   It returns right away with the transfer in `PENDING`, `type: "TEXT"` and `textLength` set.
2. **Receiver UI** sees the offer in `GET /api/transfer/incoming` with `type: "TEXT"` and `textLength`,
   but **not** the text itself, and answers with `POST /api/transfer/{transferId}/respond` as for files.
3. If accepted, the sender's backend immediately sends the text to the receiver. Both sides go
   `ACCEPTED` → `TRANSFERRING` → `COMPLETE`, usually too fast to see the middle states.
4. **Receiver UI** reads the text from the `text` field of `GET /api/transfer/{transferId}/status`
   once the state is `COMPLETE`. The sender's `text` is always `null`.

If the offer is declined or expires, the text never leaves the sender's machine.

Received text is kept in memory only, like the rest of the transfer, and is never written to the
download folder. It's removed with the transfer 5 minutes after it finishes, so the UI should keep its
own copy if it needs to show the text for longer.

The maximum text size is 1 MB, measured in UTF-8 bytes. Larger snippets are rejected at `/start-text`
with a `413`. Empty or blank text is rejected with a `400`. The receiver also declines a text offer whose
`textLength` is over its own limit, with `error` saying why. The limit is set with `handoff.max-text-size`
in `application.properties`.

## Configuration

| Environment variable   | Default                 | Description                           |
|------------------------|-------------------------|---------------------------------------|
| `HANDOFF_PORT`         | `8080`                  | HTTP port for the API                 |
| `HANDOFF_CONFIG_DIR`   | `~/.handoff`            | Where `config.properties` is stored   |
| `HANDOFF_DOWNLOAD_DIR` | `~/Downloads/Handoff`   | Where received files are saved        |

Each device runs its own instance, so the port only needs to be unique per machine.
Two devices on the same network can both use 8080.

### Running two instances on one machine

To test discovery and transfers locally, give each instance its own port, config directory and download directory:

    cd handoff
    HANDOFF_PORT=8080 ./mvnw spring-boot:run

    cd handoff
    HANDOFF_PORT=8081 HANDOFF_CONFIG_DIR=/tmp/handoff-b HANDOFF_DOWNLOAD_DIR=/tmp/handoff-b-dl ./mvnw spring-boot:run

Then `curl localhost:8080/api/devices` should list the second instance, and files sent to it
will appear in `/tmp/handoff-b-dl`.

## Frontend

The UI lives in `frontend/`. See [`frontend/README.md`](frontend/README.md) for how to run it, including one UI
per backend when testing two instances on one machine.

In development, the Vite dev server forwards `/api` calls to the backend, so the browser doesn't need CORS.
For calling the API directly from a browser, CORS is open to `http://localhost:5173` by default. Change
`app.cors.allowed-origin` in `handoff/src/main/resources/application.properties` to use a different origin.

## Testing

The scripts in `scripts/` test behavior end to end against two running instances (see
[Running two instances on one machine](#running-two-instances-on-one-machine)). Each one's header
explains how to start the instances, its options and what it checks.

| Script                           | What it checks                                                        |
|----------------------------------|-----------------------------------------------------------------------|
| `test-transfer-progress.sh`      | Live progress on both sides of a large file transfer, or the sender failing cleanly when the receiver is killed (`--kill-receiver-after`) |
| `test-transfer-sender-killed.sh` | The receiver failing and cleaning up the partial file when the sender is killed mid-transfer |
| `test-text-transfer.sh`          | Text snippets: one call to send, exact delivery, decline, and the `400`/`413` limits |
| `test-file-names.sh`             | File names arrive intact and are saved under exactly that name: a macOS screenshot name (U+202F before AM), emoji, Japanese and accented names, plus `../` and `..\` traversal names stripped to a bare name inside the download dir |
| `test-transfer-failed-notify.sh` | The receiver's side of the sender-failure notice: `FAILED` with `errorSource: "PEER"` before any bytes and mid-transfer (partial file deleted), no change once `COMPLETE`, `409` for its own outgoing transfers, `404` for unknown ids. It calls `/transfer-failed` itself, so the sender's side isn't covered |

Each script exits with `0` when every check passes.

## Known limitations

- One file per transfer.
- A file being received is written under its final name while it's in progress. If the receiving app
  is force-killed or crashes mid-transfer, the partial file stays in the download folder.
- Transfer history is lost when the app restarts.
- Both devices need the same version of Handoff. The device-to-device messages changed in this
  version, so an older build can't send to or receive from a newer one.
