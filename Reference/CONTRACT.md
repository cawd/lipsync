# LipSync transport

## Phone

The app and keyboard resolve the same App Group from the `LipSyncAppGroup` Info.plist key. [SharedIPC](LipSyncShared/SharedIPC.swift) serializes a protected, backup-excluded JSON mailbox using a separate file lock and atomic replacement. Cross-process notifications contain no payload. A Darwin wakeup prompts each client to read state. The app also polls while warm and the keyboard polls while visible.

| Message | Writer | Behavior |
|---|---|---|
| SessionStatus | App | Phase, timestamp, active request ID, optional status text, context preference and replaceable draft. Refreshed on draft changes and every 2 s. Treat status older than 6 s as off. |
| CaptureCommand | Keyboard | FIFO of at most 32. Each hold generates a UUID shared by begin, finish and cancel. Stop ends the warm session. The app drains the queue and rejects commands older than 10 s. |
| Transcript | App | Final text and up to two alternatives, or an error. Only the matching keyboard request consumes the result, once. Up to eight results can await pickup. |

Drafts are display-only during recording and decoding, for the matching request ID while the heartbeat is fresh. A new recording, cancellation or terminal transition clears the draft. Only a final Transcript can authorize insertion.

The mailbox prunes expired commands and results on subsequent writes. Unclaimed results expire after 60 seconds. File expiry is logical, so a stopped process may leave its last mailbox on disk until the next update. The keyboard cancels on dismissal or a changed cursor and checks the document and surrounding text before insertion. Only an opted-in begin command includes up to 240 preceding characters. The app checks the preference again before decoding. Local mode never forwards it to a Mac.

The camera and model never run in the keyboard. [SessionCoordinator](LipSyncApp/SessionCoordinator.swift) owns the warm session and the current request. A single capture queue serializes recording boundaries with camera and microphone callbacks. Calibration uses that same queue and bypasses ordinary transcription.

## Optional Mac testing

[ServerDecoder](LipSyncApp/Decoding/ServerDecoder.swift) posts binary multipart data to FastAPI using an ephemeral session. Redirects are rejected. The client sends the fixed personal speaker ID `parker`. [Server wire format](server/README.md#tests-and-wire-format) describes clip limits, endpoints and authentication. A result is delivered after release. The app never inserts partial hypotheses.
