# bots

Activity simulator. Spins up N fake devices that:

1. Register via `POST /api/v1/devices/register`.
2. Open a WS connection and authenticate with their token.
3. A subset of them create public groups; the rest join existing groups
   (including groups the primary user is in).
4. All of them periodically chatter in their groups — any member
   of a group will see these messages, including the real user device
   if it joined the same group.

## Run

```
cd go-walker-v2
go run ./bots -n 10 -server http://localhost:8080 \
  -group-share-with 9E7C9B53-7A28-44DA-BECD-71D79CFDF043
```

Flags:

| flag | default | meaning |
|---|---|---|
| `-n` | 10 | Number of bots |
| `-server` | `http://localhost:8080` | Base URL of the Go server |
| `-msg-every` | `5s` | Interval between chat messages per bot |
| `-group-count` | `3` | How many groups the bot swarm creates |
| `-group-share-with` | "" | If set, one group is auto-public-id'd and the real device can search+join it |
| `-seed` | 0 | Deterministic bot names/messages (0 = random each run) |

The bots persist nothing — tokens are kept only in-process. Re-running
creates a new set of devices (unless you re-use the same `device_id`
space; they all use random UUIDs per run).
