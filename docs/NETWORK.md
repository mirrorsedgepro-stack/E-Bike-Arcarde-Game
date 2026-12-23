# LAN multiplayer: network architecture and wire protocol

Protocol version **5** (history: §6). See also `INTEGRATION.md` §6. Implementation: `game/net/` (shared + client),
`game/server/` (dedicated server), tests in `game/tests/net_*`.
Deployment: `deploy/README.md`.

Numbers marked **measured** come from runs on the dev machine (Ryzen 7 7735HS,
loopback or veth) with the scripts named next to them. Numbers marked
**estimate** are not measurements.

---

## 1. Topology

```
                       LAN switch / Wi-Fi AP (RFC 1918 subnet, no port forward)
                                       │
        ┌──────────────────┬───────────┴───────┬──────────────────┐
        │                  │                   │                  │
  ┌─────┴──────┐     ┌─────┴──────┐      ┌─────┴──────┐    ┌──────┴────────────────┐
  │ Mini PC    │     │ Mini PC    │ ...  │ Mini PC    │    │ ARM64 hub (Pi 5,      │
  │ client     │     │ client     │      │ client     │    │ Orange Pi, any SBC)   │
  │ bike @120Hz│     │            │      │            │    │ godot --headless      │
  └────────────┘     └────────────┘      └────────────┘    │  server_main.tscn     │
       ENet/UDP 42421 (star: every client talks only       │  ├ ServerCore         │
       to the hub; clients never talk to each other)       │  ├ InterestManager    │
       UDP broadcast 42420 (discovery beacon, hub → LAN)   │  ├ NpcWorld (NPC AI)  │
                                                           │  ├ PursuitState       │
                                                           │  └ gates/leaderboards │
                                                           │  [agent_main.tscn]    │
                                                           │   optional loopback   │
                                                           │   NPC worker process  │
                                                           └───────────────────────┘
```

* One server process, star topology, **no** master server, **no** NAT
  traversal, **no** UPnP, no relay through peers (`server_relay = false`).
* Transport: Godot `ENetMultiplayerPeer` (UDP) driven by a private
  `SceneMultiplayer` that is polled by hand; only `send_bytes` / `peer_packet`
  are used. No RPCs, no `MultiplayerSynchronizer`, no object decoding
  (`allow_object_decoding = false`).
* The server needs no GPU, no audio, no display and (for the network layer)
  no GDExtension: everything in `game/net` and `game/server` is GDScript.

## 2. Authority model (hybrid)

| State | Authority | Why |
|---|---|---|
| A player's own bike + rider (pose, wheels, suspension, tricks, crash) | **That player's client**, simulated at 120 Hz | Balance on two wheels cannot tolerate input latency or server correction. There is no rollback and no server reconciliation of the bike. |
| Plausibility of that state | **Server** (sanity checks, §8) | Cheap guard against bugs, desyncs and casual tampering; rejects, never corrects. |
| NPC traffic, pedestrians, police units, helicopter, roadblocks | **Server** (`NpcWorld`), or an agent client the server trusts (§9) | The heavy lifting; clients only draw proxies. |
| Heat level, pursuit groups, unit assignment | **Server** (`PursuitState`) | Shared between players, must be consistent. |
| Time of day, weather, wetness | **Server** (`WorldState`) | Everyone sees the same rain. |
| Timing gates, lap/sector times | **Server** validates client-stamped crossings (`TimingGates`) | The client knows the exact crossing instant; the server checks order, position and timing plausibility. |
| Leaderboards | **Server** (`Leaderboards`, JSON on disk) | Persistent, validated. |
| Stunt scoring | Client scores, server range-checks the banked combo | Scoring needs the full 120 Hz telemetry that never leaves the client. |
| Chat, roster, loadouts | Server relays, validates sizes and JSON | |

Consequence to accept: a modified client can ride an implausible-but-bounded
bike (e.g. more grip). On a LAN among friends that is the right trade against
crisp controls. What the server guarantees is that a client cannot teleport,
exceed the speed/acceleration envelope, flood, crash the server, corrupt
another player's state or write arbitrary leaderboard values.

## 3. Rates

| What | Rate | Notes |
|---|---|---|
| Client bike physics | 120 Hz | unchanged by networking |
| Client → server bike snapshot | **60 Hz** default (`NetClient.send_hz`, 10–120); **2 Hz** when parked (`idle_hz`, dead-band) | sampled in `_physics_process` |
| Server tick | **60 Hz** (`tick_hz`) | receive, sanity, relay, events |
| Server → client bike relay | one batch per server tick, containing only bikes with a **new** snapshot since the last tick | a 30 Hz sender is relayed at 30 Hz |
| NPC simulation + replication | **30 Hz** (`npc_hz`) for NPCs in the observer's own chunk, **15 Hz** (`npc_far_divisor = 2`) for the eight neighbouring chunks; send-on-change, 1 s keyframes for unchanged NPCs | |
| Interest recomputation | 5 Hz (`interest_hz`) | |
| Radar (far players) | 1 Hz | |
| Clock sync ping | 4 Hz for the first 8 samples, then 1 Hz | |
| Discovery beacon | every 1.5 s (`discovery_interval_s`) | |
| World state | on change + every 30 s | clients advance time of day locally in between |

## 4. Channels

Godot `transfer_channel` numbers (ENet channels are created with
`create_server(port, max, 4)` / `create_client(ip, port, 4)`).

| # | Name | Mode | Carries |
|---|---|---|---|
| 1 | `CH_STATE` | unreliable, sequenced (`TRANSFER_MODE_UNRELIABLE_ORDERED`: late packets are dropped, never delivered out of order) | `BIKE_STATE`, `BIKE_BATCH`, `RADAR`, `PING`, `PONG` |
| 2 | `CH_NPC` | unreliable, sequenced | `NPC_BATCH` |
| 3 | `CH_EVENT` | reliable, ordered | handshake, join/leave, heat, gates, race events, leaderboards, world state, notices, `ENT_LEAVE` |
| 4 | `CH_BULK` | reliable, ordered (may fragment) | loadout specs, chat |

Separate channels so a lost reliable loadout fragment never head-of-line
blocks a heat change, and NPC batches never delay bike state.

## 5. Why custom binary snapshots instead of `MultiplayerSynchronizer`

* **Size.** A synchronizer replicating the same bike state as Variants costs
  roughly 4× more: a `Vector3` is 12 bytes + type tag, a `Quaternion` 16 +
  tag, each property carries its own header. The quantised body is 53 bytes
  for position, orientation, both velocities, wheels, suspension, drivetrain,
  contact/VFX state and rider pose.
* **Interest management on a 16×16 grid.** Per-peer visibility through
  `MultiplayerSynchronizer.set_visibility_for` with ~8000 possible NPC ids
  means node spawn/despawn replication and a visibility callback per
  node × peer; here relevance is a per-observer id list rebuilt at 5 Hz.
* **No scene-tree coupling.** The server has no bike or NPC nodes at all:
  NPCs are plain `RefCounted` objects and a relayed bike is a 57-byte record
  copied from the sender's packet (never decoded into nodes and re-encoded).
  Synchronizers require identical node paths on both sides and a scene tree
  on the server.
* **Time-stamped interpolation.** Snapshots carry the sample time on the
  server clock, which the jitter buffer needs (§7). Synchronizers deliver
  "latest value" without timing.
* **Attack surface.** Raw bytes with explicit bounds checks; no Variant
  decoding, no RPC name resolution, no node paths from the network.
* **Same schema for humans and NPC agents** (§9), independent of how the
  receiving side builds its scene.

RPCs would be fine for the low-rate reliable events, but one codec with one
validation path is simpler to audit, so those are byte messages too.

## 6. Wire format

All integers little-endian. Every packet starts with:

| Offset | Type | Field |
|---|---|---|
| 0 | u8 | `PROTOCOL_VERSION` (4) |
| 1 | u8 | message type |

Packets with a wrong version byte, unknown type, wrong direction, wrong
length, out-of-range count or invalid UTF-8 are dropped and counted
(`malformed`); 200 malformed packets from one peer end in a kick.
Unreliable packets never exceed `MAX_PAYLOAD` = 1200 bytes (no IP
fragmentation at MTU 1500); any packet above 12288 bytes is refused unread.

Protocol versions (a peer with any other version is refused at the
handshake with `REJECT` reason 1, which also names the server's version;
there is no negotiation and no compatibility layer):

| Version | Change |
|---|---|
| 1 | first protocol |
| 2 | map id + lobby / map selection, handling modes, session scoreboard, `HEAT` pursuit view (extended in place, never deployed) |
| 3 | rail spot records: `SPOT_RESULT` (0x17), `SPOT_RECORDS` (0x18) (§12b). No existing layout changed; the bump keeps a build that does not know the two messages off a server that sends them |
| 4 | bike body 53 → 60 bytes (rider block: brakes, weight shift, bar input, crouch, kit, suspension speed, grind, wheelie stance, `stunting`, `covered`); `HELLO` + bike tier, level, title, player id; roster entry + level, title; `LOADOUT` + tier; `COMBO_BANKED` carries the stunt list (§12d); new `PLAYER_INFO` (0x19), `PROGRESSION` (0x1A) (§12c); at most 18 bikes per batch |
| 5 | Spot Builder replication (§12f): `SPOT_PIECE_ADD` (0x1B), `SPOT_PIECE_REMOVE` (0x1C), `SPOT_PIECES` (0x1D), `SPOT_PIECE_GONE` (0x1E), `SPOT_PIECE_REFUSED` (0x1F). No existing layout changed. Not a wire change but new in the same build: the loadout spec JSON may carry a `look` block (§7.3), and the relay rate of far bikes / NPCs depends on distance (§10) |

### 6.1 Message table

| Id | Name | Dir | Ch | Payload size (bytes) |
|---|---|---|---|---|
| 0x01 | `HELLO` | C→S | 3 | 38 + strings + spec JSON (≤ 8192) |
| 0x02 | `WELCOME` | S→C | 3 | 33 + strings + roster (≈ 23 per player) + map list (≤ 16 ids) |
| 0x03 | `REJECT` | S→C | 3 | 5 + text; server disconnects afterwards |
| 0x04 | `PING` | C→S | 1 | 6 |
| 0x05 | `PONG` | S→C | 1 | 10 |
| 0x06 | `PLAYER_JOIN` | S→C | 3 | 15 + name + bike id |
| 0x07 | `PLAYER_LEAVE` | S→C | 3 | 5 |
| 0x08 | `LOADOUT` | C→S | 4 | 10 + bike id + spec JSON |
| 0x09 | `PLAYER_LOADOUT` | S→C | 4 | 11 + bike id + spec JSON |
| 0x0A | `COMBO_BANKED` | C→S | 3 | 14 + stunts (1–96) = **15–110** |
| 0x0B | `LEADERBOARD` | S→C | 3 | 4 + board + ≤ 10 × (7 + name) |
| 0x0C | `HEAT` | S→C | 3 | 37 + 2 × members + 2 × units |
| 0x0D | `GATE_CROSS` | C→S | 3 | 8 |
| 0x0E | `RACE_EVENT` | S→C | 3 | 16 |
| 0x0F | `WORLD_STATE` | S→C | 3 | 17 |
| 0x10 | `CHAT` | both | 4 | C→S: 3 + text (≤ 200); S→C: 5 + name + text |
| 0x11 | `NOTICE` | S→C | 3 | 4 + text (info / shutdown / kick) |
| 0x12 | `ENT_LEAVE` | S→C | 3 | 3 + 2 × ids |
| 0x13 | `MAP_SELECT` | C→S | 3 | 3 + map id (≤ 32) |
| 0x14 | `MAP_CHANGED` | S→C | 3 | 6 + map id |
| 0x15 | `PLAYER_MODE` | both | 3 | C→S: 3; S→C: 5 |
| 0x16 | `SCOREBOARD` | S→C | 3 | 3 + 7 × players (≤ 32) |
| 0x17 | `SPOT_RESULT` | C→S | 3 | 20 + spot id (1–40) = 21–60 |
| 0x18 | `SPOT_RECORDS` | S→C | 4 | 4 + ≤ 11 × (13 + spot id + 2 names) ≤ **1104** |
| 0x19 | `PLAYER_INFO` | both | 3 | C→S: **4**; S→C: **6** |
| 0x1A | `PROGRESSION` | S→C | 4 | **41** |
| 0x1B | `SPOT_PIECE_ADD` | C→S | 3 | **23** (type u8, position 3 × i32 cm, rotation 4 × i16) |
| 0x1C | `SPOT_PIECE_REMOVE` | C→S | 3 | **6** (piece id u32) |
| 0x1D | `SPOT_PIECES` | S→C | 4 | 6 + **27** × pieces (≤ 40 per packet = 1086) |
| 0x1E | `SPOT_PIECE_GONE` | S→C | 3 | 3 + 4 × ids (≤ 64) |
| 0x1F | `SPOT_PIECE_REFUSED` | S→C | 3 | **3** (reason u8) |
| 0x20 | `BIKE_STATE` | C→S | 1 | **68** (104 with raw IK block) |
| 0x21 | `BIKE_BATCH` | S→C | 1 | 9 + **64** × bikes (≤ 18 per packet) |
| 0x22 | `NPC_BATCH` | S→C, agent→S | 2 | 9 + **19** × NPCs (≤ 62 per packet) |
| 0x23 | `RADAR` | S→C | 1 | 9 + **9** × players |
| 0x30 | `AGENT_CHUNKS` | S→agent | 3 | 11 + chunks |
| 0x31 | `NPC_DESPAWN` | agent→S | 3 | 3 + 2 × ids |

Strings are length-prefixed UTF-8 (`str8`: u8 length, `str16`: u16 length),
each with its own maximum; control characters are stripped on receive.

### 6.2 `BIKE_STATE` (client → server, 68 bytes)

| Offset | Type | Field | Encoding |
|---|---|---|---|
| 0 | u8 | version | |
| 1 | u8 | type 0x20 | |
| 2 | u16 | `seq` | wraps; older-or-equal sequence numbers are ignored |
| 4 | u32 | `time_ms` | sample time on the **server clock** as estimated by the client (§7.1) |
| 8 | 60 B | bike body | below |
| 68 | 36 B | optional IK block | present iff body bit `has_ik` |

**Bike body (60 bytes).** Offsets relative to the body start.

| Off | Type | Field | Quantisation / range |
|---|---|---|---|
| 0 | u8 | chunk index `cz·16 + cx` | 16×16 grid of 1000 m chunks, chunk (0,0) corner at global (−8000, −8000) |
| 1 | u16 | x inside the chunk | 1000/65536 m = 1.53 cm steps, decoded at the cell centre: error ≤ 7.63 mm |
| 3 | u16 | y | 1 cm steps from −100 m (range −100 … +555.35 m) |
| 5 | u16 | z inside the chunk | as x |
| 7 | 6 B | orientation | "smallest three": the largest quaternion component is dropped, the other three stored as 15-bit signed values scaled by √2; index of the dropped component in bit 15 of the first two words; sign normalised. Error ≤ 0.0002 rad (**measured**, 4000 random rotations) |
| 13 | 3 × i16 | linear velocity | 0.01 m/s, ±327 m/s |
| 19 | 3 × i16 | angular velocity | 0.002 rad/s, ±65.5 rad/s |
| 25 | i8 | steer angle | ±0.8 rad / 127 |
| 26 | u8 | fork compression | 0…1 of travel / 255 |
| 27 | u8 | shock compression | 0…1 / 255 |
| 28 | i16 | front wheel spin | 0.02 rad/s |
| 30 | i16 | rear wheel spin | 0.02 rad/s |
| 32 | u8 | throttle | 0…1 / 255 |
| 33 | u16 | motor rpm | 1 rpm |
| 35 | u16 | flags | bit 0 front grounded, 1 rear grounded, 2 airborne, 3 tail contact, 4 crashed, 5 front locked, 6 rear locked, 7 front bottomed, 8 rear bottomed, 9 siren, 10 lights, 11 derate, 12 overheat, 13 braking, 14 ragdoll, **15 teleport** |
| 37 | i8 | front slip ratio | ±2 / 127 |
| 38 | i8 | rear slip ratio | ±2 / 127 |
| 39 | u8 | surfaces | front << 4 \| rear (surface ids 0–15) |
| 40 | u8 | crash reason << 4 \| tail surface | |
| 41 | u8 | tail scrape speed | 0.25 m/s (sparks intensity) |
| 42 | u8 | last landing impact | 0.1 m/s |
| 43 | u8 | landing counter | increments per landing: the receiver fires the landing VFX on change, so a lost packet never loses the event |
| 44 | i8 | rear wheel torque | 8 N·m (roost strength) |
| 45 | i8 | drift angle | ±π/2 / 127 |
| 46 | u8 | trick id | index into `NetProtocol.TRICK_IDS`, 255 = unknown |
| 47 | u8 | pose bits | bits 0–1 trick phase, 2–3 feet on pegs (L, R), 4–5 hands on bars (L, R), 6 `has_ik`, 7 mirrored |
| 48 | u8 | trick extension | 0…1 / 255 |
| 49 | i8 | leg out | −1 (left) … +1 (right) / 127 |
| 50 | 3 × i8 | rider body offset | 4 mm steps, ±0.508 m |
| 53 | u8 | brakes | front << 4 \| rear, each 0…1 / 15 (the rider's lever inputs, not the deceleration) |
| 54 | i8 | body lean input | −1 (left) … +1 / 127 |
| 55 | i8 | body fore / aft input | −1 … +1 / 127 |
| 56 | i8 | bar (steer) input | −1 … +1 / 127: the stick, where offset 25 is the resulting fork angle |
| 57 | u8 | crouch, flags, kit | bits 6–7 crouch 0…1 / 3; bit 5 `stunting` (the client's stunt detector is busy); bit 4 `covered` (roof / bridge above the rider); bits 0–3 kit: `RiderMeshBuilder.KITS` index + 1, 0 = not sent |
| 58 | u8 | suspension speed | \|fork\| + \|shock\| shaft speed, 0.02 m/s steps, saturates at 5.1 m/s (landing-impact drive for the rider's body) |
| 59 | u8 | rider bits | bit 0 grinding; bits 1–2 grind stance (`GRIND_STANCES`: 5-0, feeble, smith); bit 3 the grind posture leans left; bits 4–6 wheelie stance (`STANCE_IDS`: none, foot drag, knee knock, knee-to-knee hop, side saddle, seat stander); bit 7 stance mirrored |

Bytes 53–59 are the protocol 4 **rider block** (7 bytes). They exist for
two readers: the remote `RiderRig` (§7.3) and the server's police AI, which
reads `stunting` and `covered` out of the validated snapshot (§15).

**IK block (36 bytes, optional):** 6 targets (hand L, hand R, foot L, foot R,
pelvis, head) × 3 × i16 in bike-local millimetres. It is sent only while the
rider pose cannot be reproduced from the 6 pose bytes above (ragdoll,
free-form poses); normal riding and catalogue tricks are re-synthesised on
the receiver by the same `RiderRig` from trick id + phase + extension + mirror
+ leg-out + offset, which costs 7 bytes instead of 36.

### 6.3 `BIKE_BATCH` (server → client)

| Offset | Type | Field |
|---|---|---|
| 0 | u8, u8 | version, type 0x21 |
| 2 | u16 | batch sequence (per receiver) |
| 4 | u32 | server time of this tick (ms) |
| 8 | u8 | record count (1–18) |
| 9 | … | records |

Record (64 bytes, 100 with IK):

| Off | Type | Field |
|---|---|---|
| 0 | u16 | entity id (player id 1–255) |
| 2 | i16 | age in ms: `batch time − sample time`, so the receiver recovers each bike's exact sample time |
| 4 | 60 B | bike body, **byte-identical** to what the owner sent (the server validates but never re-quantises) |

### 6.4 `NPC_BATCH` (server → client, agent → server)

Header as in 6.3 (type 0x22, count 1–62). Record (19 bytes):

| Off | Type | Field | Encoding |
|---|---|---|---|
| 0 | u16 | entity id | 256 + chunk·32 + slot (§9.1) |
| 2 | u8 | type | 0 car, 1 van, 2 bus, 3 pedestrian, 4 police car, 5 highway patrol, 6 police trail bike, 7 helicopter, 8 roadblock |
| 3 | u8 | flags | bit 0 lights / light bar, 1 siren, 2 brake, 3 indicator L, 4 indicator R, 5 horn, 6 spotlight, 7 teleport |
| 4 | u8 | chunk index | of the current position |
| 5 | u16 | x in chunk | 1.53 cm |
| 7 | u16 | y | 1 cm from −100 m |
| 9 | u16 | z in chunk | 1.53 cm |
| 11 | u16 | yaw | 2π / 65536 |
| 13 | i8 | pitch | ±π/2 / 127 |
| 14 | i8 | roll | ±π/2 / 127 |
| 15 | i16 | signed forward speed | 0.01 m/s; velocity = forward(yaw, pitch) × speed |
| 17 | i8 | steer | ±0.8 rad / 127 |
| 18 | u8 | state | type-specific (AI state, pedestrian animation, pursuit target slot) |

### 6.5 `RADAR` (server → client, 1 Hz)

Header as 6.3 (type 0x23). Record (9 bytes): u16 player id, u8 chunk, u16 x
in chunk, u16 z in chunk, u8 yaw (2π/256), u8 info (low 3 bits heat). Lists
every player **outside** the receiver's interest set, for the minimap.

### 6.6 Reliable messages (field order)

* `HELLO`: u32 magic `"EBK1"`, u8 protocol, u8 role (0 player, 1 agent),
  str8 game version (≤ 16), str8 name (≤ 24), str8 bike id (≤ 32),
  u32 spec hash, str16 bike spec JSON (≤ 8192), u8 handling mode
  (0 realistic, 1 arcade; anything else = malformed), u8 bike tier (0 =
  unknown, 1–4), u8 rider level (0 = unknown, 1–50), u8 title (index into
  `NetProtocol.TITLE_IDS`, 0 = none; an index outside the list = malformed),
  16-byte player id (all zero = anonymous, §12c). Exact length required.
* `WELCOME`: u16 your id, u8 max players, u8 tick Hz, u8 NPC Hz, u32 world
  seed, u32 server time ms, str8 server name, str8 game version, world block
  (f32 time of day s, f32 day rate, u8 weather, u8 rain, u8 wetness),
  u8 roster count, roster entries (u16 id, u8 role, u8 heat, u32 spec hash,
  str8 name, str8 bike id, u8 handling mode, u8 level, u8 title), str8 map id (≤ 32; "" = no
  map: lobby, or demo NPCs), then the map block: u8 map state (0 lobby,
  1 loaded), u16 picker id (the player who may send `MAP_SELECT`; 0 = none),
  str8 default map (highlighted in the picker), u8 n (≤ 16), n × str8 map
  ids the server can run. The decoder requires the packet to end exactly
  there. `PLAYER_JOIN` carries one roster entry.
  Loadout specs of the roster follow as `PLAYER_LOADOUT` messages on the
  bulk channel.
* `REJECT`: u8 reason (1 protocol, 2 game version, 3 full, 4 bad hello,
  5 not LAN, 6 agent not local, 7 timeout, 8 kicked, 9 shutdown), u8 server
  protocol version, str8 text.
* `PING`: u32 client clock ms. `PONG`: u32 echoed client ms, u32 server ms.
* `COMBO_BANKED` (the banked combo summary of `StuntScorer.combo_summary`,
  §12d): u32 XP, u32 cash, u16 combo duration (0.1 s, saturating), u8
  handling mode the combo was ridden in, u8 n (1–96), n × u8 stunt id
  (index into `NetProtocol.STUNT_IDS`: the stunt catalog ids plus the bonus
  ids `near_miss`, `time_trial`, `pursuit_escape`; append-only). Exact
  length 14 + n; an index outside the table = malformed.
* `LOADOUT`: str8 bike id, str16 spec JSON, u8 bike tier (0 = unknown, 1–4).
* `PLAYER_INFO` (name-tag data, §8.2a): C→S u8 level (0–50), u8 title index;
  S→C u16 player, u8 level, u8 title, relayed to everyone on change. Exact
  lengths 4 / 6; a title index outside the allow-list = malformed.
* `PROGRESSION` (the server's ledger of this player id, §12c; 41 bytes):
  u8 flags (bit 0 persisted, bit 1 first visit), u32 XP, u8 level (1–50),
  u32 cash earned, u32 combos, u32 best combo, 4 × u32 mastery XP
  (`RiderProgression.DISCIPLINES` order), u32 flagship XP, u8 unlocked
  titles (bit i = `TITLE_IDS[i]`).
* `MAP_SELECT`: str8 map id (1–32 bytes). Only acted on in the lobby, only
  from the picker, only for an id in the server's own list (§12a).
* `MAP_CHANGED`: u8 state (0 lobby, 1 loaded), u16 picker id, str8 map id.
  Sent to everyone when a map is loaded, and in the lobby when the picker
  changes (the previous one left).
* `PLAYER_MODE`: C→S u8 mode; S→C u16 player, u8 mode (relayed to everyone
  on change).
* `SCOREBOARD`: u8 n (≤ 32), n × (u16 player, u8 mode, u32 best banked
  combo of this map session), best first. Exact length required.
* `SPOT_RESULT` (one finished grind on a named rail spot, §12b): str8 spot
  id (1–40 bytes, only `[a-z0-9_]`; anything else = malformed, the id is
  never used to build a path), u32 distance slid (cm, ≤ 1 000 000), u32 XP
  of the combo that contained the grind (0 = not known yet), u32 duration
  (ms), u16 entry speed (cm/s), u16 peak speed (cm/s), u8 handling mode the
  grind was ridden in. Exact length required (20 + id).

  | Offset | Type | Field |
  |---|---|---|
  | 0 | u8 | version (3) |
  | 1 | u8 | 0x17 |
  | 2 | u8 | n = id length (1–40) |
  | 3 | n × u8 | spot id |
  | 3+n | u32 | distance, cm |
  | 7+n | u32 | combo XP |
  | 11+n | u32 | duration, ms |
  | 15+n | u16 | entry speed, cm/s |
  | 17+n | u16 | peak speed, cm/s |
  | 19+n | u8 | mode (0 realistic, 1 arcade) |

* `SPOT_RECORDS`: u8 flags (bit 0 = first page of a whole table: forget the
  table you had; bit 1 = last page of a whole table; 0 = one record just
  changed; other bits = malformed), u8 n (≤ 11), n × record: str8 spot id
  (as above), u8 mode, u32 best distance (cm; 0 = no record), str8 holder
  name (≤ 24), u32 best combo XP (0 = none), str8 holder name (≤ 24). The
  decoder requires the packet to end exactly after the n-th record. The
  largest record is 100 bytes, so a full page is 1104 bytes: a page is one
  UDP datagram even though it travels on the reliable bulk channel. Holder
  names are sanitised like every other name.
* `HEAT`: u16 player, u8 heat 0–5, u16 pursuit group id (0 = none),
  u8 group heat, u8 group state, then that player's own view: u8 status
  (`HeatSystem.Status`), u8 peak heat, u16 unseen time (0.1 s), u16 evade
  time total (0.1 s), 3 × i32 last seen position (world cm), u32 stake,
  u16 fine, u8 outcome (0 none, 1 escaped, 2 busted, 3 cleared; sent once,
  with the message that takes heat to 0), u32 cash paid, u8 multiplier
  (× 0.05); then u8 n, n × u16 member ids, u8 m, m × u16 unit (NPC) ids.
  Broadcast on change; the wanted player also gets it at 2 Hz.
* `GATE_CROSS`: u8 venue, u8 gate, u32 crossing time (server clock, ms).
* `RACE_EVENT`: u8 kind (start, sector, lap, invalid), u16 player, u8 venue,
  u8 gate, u8 lap, u32 time ms, u32 best ms.
* `LEADERBOARD`: str8 board name, u8 n, n × (str8 name, u32 value, u16 id).
* `WORLD_STATE`: u32 server time ms, then the world block from `WELCOME`.
* `AGENT_CHUNKS`: u32 world seed, u8 per-chunk cap, u16 global cap, u16 n,
  n × u8 chunk (active chunks, anchors first).

### 6.7 Discovery beacon (UDP 42420, not ENet)

| Offset | Type | Field |
|---|---|---|
| 0 | u32 | magic `"EBKD"` |
| 4 | u8 | protocol version |
| 5 | u8 | kind: 0 beacon, 1 probe, 2 probe reply |
| 6 | u16 | game port |
| 8 | u8 | players |
| 9 | u8 | max players |
| 10 | u8 | flags (bit 0 full, bit 1 lobby: no map chosen yet) |
| 11 | u8 | weather id |
| 12 | u16 | time of day, minutes |
| 14 | u32 | nonce (echoed in probe replies: ping measurement) |
| 18 | str8 | game version |
| … | str8 | server name |
| … | str8 | map id (≤ 32; "" in the lobby or without a map) |

About 45 bytes, at most 102 (limit 128). The LAN browser row shows the map
title, or "lobby (pick a map)". The server's address is taken from the datagram's source
address, never from the payload.

## 7. Client side: clock, jitter buffer, interpolation

### 7.1 Clock sync

`PING`/`PONG` give `offset = server_ms + rtt/2 − client_ms`. `NetClock` keeps
the last 8 samples and uses the offset of the **minimum-RTT** sample; changes
are slewed at ≤ 20 ms/s so render time never jumps. Every outgoing snapshot is
stamped with the client's estimate of server time, so all sample times in the
system are on one clock and the relay's `age` field needs no translation.
The server replaces any stamp further than +100 / −500 ms from its own clock
with the arrival time (a client cannot back-date or post-date its state).

### 7.2 Jitter buffer (`NetInterpBuffer`)

* One ring buffer per remote entity, keyed by **sample time**.
* Render time = `server_time_now − delay`. `delay` adapts between **50 and
  80 ms**: it follows mean inter-arrival + a jitter margin, grows quickly when
  the buffer underruns and shrinks slowly. **Measured** on loopback/veth at
  60 Hz: 52–62 ms.
* Position: cubic Hermite between the two bracketing snapshots using their
  velocities. Orientation: slerp. Scalar channels (steer, fork, shock, wheel
  spin, lean …): linear. Flags and counters: taken from the older snapshot
  (events fire when render time passes them).
* Underrun: extrapolate with the last velocity for at most **250 ms**, then
  hold. When data resumes, the visual error is blended out exponentially
  (time constant 80 ms) instead of popping.
* A snapshot with the teleport flag, or a jump of more than 5 m that
  velocity cannot explain, snaps (no interpolation across a respawn).
* Late or duplicate snapshots (older than the newest by sequence) are dropped.

**Measured** (`game/tests/net_integration.sh`, scripted bikes on 60–80 m
circles at 15–20 m/s, 60 Hz snapshots): displayed position vs. the true
trajectory at the displayed time: **max 2.5–2.9 cm, mean 0.9 cm**; the test
fails above 25 cm. Extrapolated frames: 2 of ~3700.

### 7.3 What a remote bike reproduces

`RemoteBikeProxy` exposes the same duck-typed surface as the local bike
(`get_telemetry()`, wheel/suspension nodes, contact flags), so the existing
`VfxDirector` (roost, skid marks, scrape sparks, landing dust) and `RiderRig`
(lean, trick poses, leg-out, bails) play back from replicated state without
knowing the bike is remote. Since protocol 4 the proxy also has the rider's
own inputs as properties (`steer`, `throttle`, `front_brake`, `rear_brake`,
`body_lat`, `body_fore`), so the rig reads the controls exactly as on a local
bike (brake fingers, weight shift, bar push) instead of estimating them from
the motion; `get_grind_state()` returns the replicated grind (the rig's grind
posture layer follows it); the telemetry's suspension velocities are scaled
to the owner's real shaft speed (byte 58: the 8-bit travel alone is too
coarse at relay rate to drive the body's landing compression); and
`NetWorldView` hands `get_remote_state()` (trick, phase, mirror, leg-out,
wheelie stance, kit) to **`RiderRig.apply_remote_state()`** every frame.

**The bike that is drawn.** A remote player is drawn as their real roster
bike with the full-body rider, not as a placeholder. `RemoteBikeProxy` builds
the same `BikeVisuals` the local bike uses (found by path, so the net code
still loads without it) from the roster entry's bike id and the loadout spec.
What the spec does not say (paint, wrap, bar and peg choices) rides in a
**`look` block inside the spec JSON** that the owner's client adds from its
garage (`NetClient._with_look`): `{ preset 0-3, frame/accent/wheel colour as
html strings, wrap pattern, bars, pegs / scrape bar / stripped flags }`. It
needs no wire change (the spec is already validated: ≤ 8192 bytes, numbers /
bools / short strings, depth ≤ 4; the largest roster bike with its look is
1821 bytes) and it is **read as hostile input**: colours through
`Color.html_is_valid`, pattern and bar ids against allow-lists, flags only
when they are the boolean `true`, the preset clamped; anything else is
ignored and the bike is drawn in its catalogue colours. An unknown bike id,
a missing `BikeVisuals`, or a headless process falls back to the box
placeholder (`NetBikeVisual`), which still carries the named wheel / fork
nodes the VFX and the rig need. `RemoteBikeProxy.real_visuals = false`
forces the placeholder.

**A remote crash looks like a crash.** The owner's client sets `BF_RAGDOLL`
while its rider is a ragdoll and `BF_CRASHED` while the bike is down. The
observer does not receive bones: `NetWorldView` calls `RiderRig.bail()` on
the remote rig when the flag appears, the body is **simulated locally** from
the bike's replicated velocity, and the rig recovers when the owner's flags
clear (the remote rig's own auto-recover is off, so the two cannot disagree
about when the rider is back on the bike). The ragdoll of a remote rider is
on no collision layer (it cannot push the local bike) and collides with the
world only. So two observers see the same crash at the same moment with the
same start velocity, but not the same tumble limb for limb.

**Cost bounds for eight players** (all in `NetWorldView`, re-evaluated at
2 Hz from the camera distance):

| Distance | What changes |
|---|---|
| > 22 m | rider LOD1 mesh (the rig's own switch) |
| > 30 m / > 90 m | rig posed every 2nd / 4th frame (the rig's own tick divisor) |
| > 90 m (`pose_distance`) | bike part animation (`_process` of the visual) off |
| > 120 m (`ragdoll_distance`), or no ground under the bike on this client | no ragdoll: the rider stays in the crash pose (a body would fall through terrain that is not loaded here) |
| > 400 m (`draw_distance`) | bike meshes not drawn (`visibility_range_end`) |

Remote bikes cast no GI and get VFX directors only as in §7.4.
**Measured** (`tests/net_remote_visual_shots.sh`, 1920×1080, vsync off,
Radeon 680M, eight riders inside 45 m, the machine shared with other jobs):
frame 2.65 ms average (p95 6.1) with real bikes and riders against 2.44 ms
with the box placeholders and 1.42 ms for the empty scene: **eight remote
riders cost about 1.2 ms of frame time**, 0.2 ms more than boxes; 69 draw
calls and 208 k primitives (boxes: 405 draw calls, 38 k primitives - the
roster bikes are merged meshes).

`NpcProxy` does the same for vehicles: it shows head/brake lights from the
flag bits and drives a `PoliceLightbar` (when that class exists) from the
lights/siren bits; `flags`, `state`, `speed` and `npc_type` are public for
audio and AI-debug layers.

### 7.3a Name tags

`NetWorldView` puts one `Label3D` (billboard, depth-tested, unshaded, no
shadow) over every remote player: `Name [R|A] Lv N` and, on a second line,
the title the player wears. Level and title come from `HELLO` / the roster
and `PLAYER_INFO`; both are **client claims shown as decoration** (LAN
trust, §14) - the title is one of `NetProtocol.TITLE_IDS`, the text is looked
up locally (`TITLE_TEXT`), so nothing a peer sends is ever drawn except its
sanitised name. Tags are opaque up to 45 m and fade out by 70 m in eight
alpha steps evaluated at 10 Hz (the label mesh is rebuilt only when the step
changes; no per-frame cost). Switch: `GameSettings` key **`hud_name_tags`**
(bool, default on; stored with the other HUD toggles in the global settings),
plus the `name_tags` export of the view.

### 7.4 VFX budget across directors

`VfxDirector` budgets particles per director. N remote bikes with one director
each would multiply the budget by N. `NetWorldView` therefore:

* gives directors only to the **`max_vfx_directors` (default 2) nearest**
  remote bikes, re-evaluated twice a second;
* caps each of those at 1500 particles (the minimum the director accepts),
  scales their cull range by 0.6, and disables screen-space effects (lens
  droplets, heat haze) that only make sense for the local camera;
* creates none when running headless.

Worst case today: local budget + 2 × 1500. The clean solution, proposed to
the VFX owners, is one shared `VfxBudget` injected into every director so the
total is fixed regardless of the number of bikes on screen.

## 8. Server sanity checks

Applied to every `BIKE_STATE` before it becomes relayable. A failed check
drops the snapshot (the previous valid one stays current) and adds a strike.

| Check | Rule | Default |
|---|---|---|
| Rate | token bucket per message type (rate/s, burst) | bike state 80, 40; ping 8, 16; events 10, 20 (a `COMBO_BANKED` costs 4 tokens: 2.5 combos/s sustained, 5 in a burst); chat 1, 4; loadout 0.5, 3; rail spot results 2, 4; agent NPC batches 400, 200 |
| Sequence | `seq` strictly newer (wrap-aware) | |
| Speed | `|v| ≤ max_speed` | 120 m/s |
| Position step | distance from last accepted ≤ `max(|v|, |v_prev|) · dt · 1.5 + slack` | slack 6 m (`teleport_slack_m`; never applied below 2 m) |
| Chunk consistency | chunk in packet matches the position; no jump of more than one chunk between snapshots | |
| Acceleration | `|Δv| ≤ max_accel · max(dt, 50 ms)` (skipped while the crashed flag is set) | 400 m/s² |
| Teleport flag | a flagged snapshot skips the position, chunk and acceleration checks but costs one token of a per-player bucket (`teleport_burst`, refilled at one per second); an empty bucket is `sanity_teleport_rate` | burst 3, 1/s |
| Timestamp | stamp within +100 / −500 ms of the server clock, else replaced by the arrival time | |

* **Deliberate repositions.** The reset key, back-to-spawn, a venue put-back,
  an event start and every other `reset_bike()` move the bike in one step.
  The client flags them itself: `NetBikeSource.is_reposition()` compares each
  captured state with the previous one and sets the teleport flag when the
  bike is more than `0.5 · max(|v|, |v_prev|) · dt + 1 m` off its ballistic
  path (`NetProtocol.TELEPORT_FLAG_SLACK_M`) or its velocity changed by more
  than 15 m/s in the step without the crashed flag
  (`TELEPORT_FLAG_DV`). Both limits lie inside the server's (6 m, and
  400 m/s² × 50 ms = 20 m/s), so every step the server would refuse is
  flagged by an honest client, while plain riding never is (a bike that
  stops dead from 60 m/s is 1 m off its path at 60 Hz). Before this the
  client flagged only jumps above 8 m and every reset of 6 to 8 m was a
  `sanity_teleport` violation. The anti-cheat meaning is unchanged: an
  **unflagged** jump is a violation, and flagged ones are rationed by the
  bucket above (three quick resets pass, a fourth within the second does
  not). `net_server_logic_test.gd` sweeps speeds, send intervals and jump
  sizes and checks that no unflagged step trips the server.
* 30 consecutive rejections mean the client and server disagree durably
  (e.g. a hitch): the server then accepts the state as a **forced teleport**
  (flag set in the relayed record so observers snap) instead of freezing the
  player for everyone.
* `strike_limit` (240) violations within 10 s → kick with a `NOTICE`.
* **Every violation is logged with its rule and its peer.** Whatever raises
  the `violations` counter of the stats line goes through one function and
  prints `evt=violation rule=<rule> peer=<peer id> id=<player id> name=…
  addr=<LAN address> count=<this rule, this peer> total=<this peer>` plus the
  numbers that failed (position, speed, the claimed XP, …). Rules:
  `sanity_<check>` (speed, teleport, chunk, accel, …), `combo_<reason>`,
  `map_select`, `spot_<reason>`, `spot_xp_without_combo`, `npc_record`,
  `spot_piece_<reason>`. A flood cannot fill the disk: per peer the first 20
  lines are printed, then every 60th. When the peer leaves or is kicked,
  `evt=violations_summary` lists its per-rule tally; the 30 s `stats` line
  carries the server-wide tally as `violation_rules="rule=n,…"`. Rate-limited
  messages print `evt=rate_limited what=<limiter>` (first 5 per peer, then
  every 100th) and malformed packets `evt=packet_malformed` with name and
  address. So a `violations=1` in the stats can always be traced to a line.
* Banked combos go through `ComboBankValidator` with the server's own
  knowledge of the player (§12d); gate crossings are checked for order,
  player position near the gate, minimum segment time and timestamp sanity.
* Rail spot results are checked against the rail catalog of the loaded map
  (spot exists, distance fits the rail, duration / speeds / XP plausible,
  player near the spot): §12b.

## 9. NPC simulation and the unified agent model

### 9.1 `NpcWorld` / `NpcAgent`

* An NPC is a `RefCounted` `NpcAgent` subclass with `_spawn`, `_tick(dt)`,
  `_hibernate`, `_wake(elapsed)`, `_despawn` and the replicated fields of
  §6.4. `NpcDemoCar` (drives a loop inside its home chunk) is the only
  concrete type so far; traffic, pedestrians and police plug in through
  `NpcWorld.register_type(type, factory, share)`.
* **Ids are deterministic**: `256 + chunk · 32 + slot`, and the spawn RNG is
  seeded with `hash(world_seed, chunk, slot)`. The same chunk always
  repopulates identically, on the server and on an agent worker.
* **Chunk life cycle**, driven by the interest manager's active set (union of
  all players' 3×3 bubbles):

  ```
  NONE ──player near──► ACTIVE ──last player leaves──► LINGER (3 s)
    ▲                     ▲  │                             │
    │                     └──┴─────── player returns ──────┤
    │                                                      ▼
    └──── despawn to pool ◄── HIBERNATED (30 s, state kept, not ticked)
  ```

  Hibernated agents cost no CPU and are not replicated; on wake they are
  fast-forwarded by the elapsed time. Despawned agents go back to a per-type
  object pool.
* **Budgets**: `npc_per_chunk` (≤ 32) and `npc_global_cap`. When the global
  cap binds, players' own chunks are filled before neighbour chunks.
* **Replication**: an NPC record is sent to an observer when it changed since
  the last send, on a 1 s keyframe otherwise, and immediately when it enters
  the observer's interest set. NPCs in the observer's own chunk go at
  `npc_hz`, the rest of the bubble at `npc_hz / npc_far_divisor`.

### 9.2 Two hosting modes, one schema

| `npc_mode` | Who runs `NpcWorld` | Path of an NPC record |
|---|---|---|
| `inprocess` (default) | the server process | `NpcAgent.encode()` → per-observer `NPC_BATCH` |
| `agent` | a headless agent client (`server/agent_main.tscn`) connected over **loopback** with `role = AGENT` | agent `NPC_BATCH` → server validates ids/ownership → stored as puppets → the **same** per-observer `NPC_BATCH` code |
| `off` | nobody | |

The agent uses the ordinary `NetClient`, the ordinary handshake and the
ordinary `NPC_BATCH` layout. The server tells it which chunks are active
(`AGENT_CHUNKS`), relays every player's bike state to it (agents see all
players, they need targets), and treats the records it uploads exactly like
in-process ones for interest management and replication. Puppets time out
after 4 s of silence and are removed when the agent disconnects.

Why have the agent mode at all: a second process uses a second core (GDScript
is single-threaded per process), and NPC AI can crash or be restarted without
dropping the players. Agents are accepted from `127.0.0.0/8` only, unless
`agent_allow_lan` is set (a second SBC as an NPC box). **A player-role peer
can never inject NPC records** (tested).

Both modes are exercised by `net_integration.sh` (scenario 1 / scenario 2)
and by `net_server_logic_test.gd`.

## 10. Interest management (16×16 grid)

* Every player has an **anchor chunk** with 150 m hysteresis: the anchor moves
  only once the player is 150 m into the next chunk, so riding along a border
  does not thrash. A jump of more than one chunk re-anchors at once.
* A player's **bubble** is the 3×3 block around the anchor (clipped at the
  world edge: 4 chunks in a corner, 6 on an edge).
* An entity becomes relevant when it is inside the bubble and stays relevant
  until it is more than 100 m outside it (exit margin).
* Relevance is recomputed at 5 Hz per observer from a chunk-bucketed spatial
  hash: cost is proportional to the entities in 9 buckets, not to the world.
* Leaving entities are announced reliably with `ENT_LEAVE` (proxies despawn
  promptly); entering entities need no message, their first record creates
  the proxy and is force-sent.
* Players outside the bubble appear only in the 1 Hz `RADAR` message.
* **Rate by distance inside the bubble** (decided in the same 5 Hz pass, so
  it costs nothing per record): a bike within `bike_lod_near_m` (120 m) of
  the observer is relayed every tick (60 Hz), up to `bike_lod_far_m` (350 m)
  every 2nd tick, beyond that every 4th. NPCs: within `npc_lod_near_m`
  (150 m) every NPC tick (30 Hz), up to `npc_lod_far_m` (400 m) every
  `npc_far_divisor`-th (15 Hz), beyond every 2 × that (7.5 Hz). Turns are
  staggered by entity id; on its turn the newest record is sent (nothing is
  queued), a record with the teleport flag that fell on a skipped tick has
  the flag carried into the next one sent, and force-sent records (first
  sight) ignore the divisor. `bike_lod_near_m = 0` / `npc_lod_near_m = 0`
  switch it off (NPCs then use the old rule: own chunk every tick, the rest
  every `npc_far_divisor`-th). The client's jitter buffer adapts to the
  longer interval by itself (§7.2; the NPC buffer may now delay up to 170 ms).

Verified in `net_integration.sh`: client C is far away (radar only), teleports
next to A and B for 7 s (full state within one interest period), leaves
(`ENT_LEAVE`, radar again); NPC ids received by each client all belong to its
own bubble.

## 11. Bandwidth

Per-packet overhead on the wire is **41 bytes**: IPv4 20 + UDP 8 + ENet
header 4 + ENet command 8 + Godot packet-type byte 1. ENet's own counters
(which the tests read) include the last 13 but not the 28 bytes of IP/UDP.

### 11.1 Per entity

| Stream | Payload | On wire | at 30 Hz | at 60 Hz |
|---|---|---|---|---|
| Player upload (`BIKE_STATE`) | 68 B | 109 B | 3.27 kB/s (26 kbit/s) | **6.54 kB/s (52 kbit/s)** |
| One remote bike in a batch (marginal) | 64 B | 64 B | 1.92 kB/s | 3.84 kB/s |
| Bike batch packet overhead (per observer) | 9 B | 50 B | 1.50 kB/s | 3.00 kB/s |
| One moving NPC (marginal) | 19 B | 19 B | **0.57 kB/s** | 1.14 kB/s |
| … same NPC in a neighbour chunk (÷2) | | | 0.29 kB/s | 0.57 kB/s |
| One stationary NPC (1 s keyframe) | 19 B | 19 B | 0.02 kB/s | 0.02 kB/s |
| NPC batch packet overhead (per packet, ≤ 62 NPCs) | 9 B | 50 B | 1.50 kB/s | 3.00 kB/s |
| Parked player (dead-band, 2 Hz) | 68 B | 109 B | 0.2 kB/s | 0.2 kB/s |

**Measured** upload at 60 Hz: 4.82 kB/s at ENet level = 80.3 B/packet
(68 + 13, minus nothing, plus the 1 Hz ping) → 6.5 kB/s on the wire. The
integration test asserts the ENet-level figure stays within −5 % / +15 % of
`send_hz × 81 B`.

Protocol 3 → 4 (the 7-byte rider block): upload 61 → 68 B payload (6.12 →
6.54 kB/s on the wire at 60 Hz, +6.9 %), relay record 57 → 64 B.

### 11.2 Worst case: 8 players + 120 NPCs, everyone in one bubble

Per player, downstream, defaults (60 Hz bikes, 30/15 Hz NPCs):

| Part | Calculation | kB/s |
|---|---|---|
| 7 remote bikes | 7 × 64 × 60 | 26.9 |
| bike batch overhead | 50 × 60 | 3.0 |
| 14 NPCs in own chunk | 14 × 19 × 30 | 8.0 |
| 106 NPCs in neighbour chunks | 106 × 19 × 15 | 30.2 |
| NPC batch overhead | ≈ 60 packets × 50 | 3.0 |
| **Total (estimate)** | | **71.1 kB/s ≈ 569 kbit/s** (protocol 3: 68.1) |

**Measured** (`net_integration.sh bench`, 8 scripted clients + 120 demo NPCs
that all move every tick), protocol 4: 67.0 kB/s per player at ENet level +
28 B × ~120 packets/s ≈ **70.3 kB/s on the wire** (protocol 3 measured 64.6 →
68.0). Server totals: **≈ 562 kB/s out (4.5 Mbit/s)**, ≈ 51 kB/s in. With everything at 30 Hz (`send_hz = 30`,
`tick_hz = 30`, `npc_hz = 15`) the figures halve (estimate: ≈ 34 kB/s per
player). Both fit 100 Mbit Ethernet and ordinary 5 GHz Wi-Fi with a wide
margin; this is the worst case, since players spread over the map see fewer
bikes and the NPC budget is shared.

**With the distance rates of §10** (defaults, same bench: the eight riders
circle within ~130 m of each other, the 120 NPCs are spread over the chunk):
**42.0 – 45.4 kB/s per player at ENet level** in three runs, against 66.4 –
67.5 with `--bike-lod-near-m=0 --npc-lod-near-m=0` in the same session:
about **−35 %**. Mean interpolation error of the remote bikes is the same in
both (0.008 – 0.009 m). The table above is therefore the cost with the
distance rates switched off; nearly all of the saving comes from NPCs beyond
150 m.

### 11.3 Server cost

**Measured** on the dev machine (x86_64, Ryzen 7 7735HS; one server process;
8 scripted players in one chunk, 120 NPCs, 60 Hz tick, 30 Hz NPC):

| Metric | Value |
|---|---|
| Tick cost (receive + sanity + relay + NPC sim + send) | **1.37 ms average**, 6.7 ms worst tick in 18 s |
| CPU | **8.4 % of one core** |
| Resident memory | 83 MB |
| Idle server (no players) | < 0.5 ms per tick, 0 NPCs simulated |

**Estimate, not measured** for a Raspberry Pi 5 (Cortex-A76 @ 2.4 GHz,
roughly 0.35–0.45× the single-thread speed of this CPU for interpreter-heavy
code): 3–4 ms average tick, 20–25 % of one core, leaving room for real NPC
AI. This must be measured on hardware (`evt=stats` log lines carry
`tick_ms_avg`, `tick_ms_max`, `cpu_pct`). The demo NPC is far cheaper than
real traffic/police AI will be.

## 12. Session flow

```
client                                   server
  │ ── ENet connect ───────────────────────► │ peer address checked against the LAN filter:
  │                                          │   not RFC 1918 / loopback → reset at once,
  │                                          │   nothing is sent, no session exists
  │ ── HELLO (reliable) ───────────────────► │ within 5 s, else REJECT(timeout)
  │                                          │ magic, protocol, game version, role, sizes, JSON
  │ ◄── REJECT(reason) + disconnect ──────── │ on any mismatch
  │ ◄── WELCOME (id, rates, seed, clock,     │
  │       world, roster, map block) ──────── │ + SCOREBOARD
  │ ── MAP_SELECT ─────────────────────────► │ lobby only, picker only (§12a)
  │ ◄── MAP_CHANGED (to everyone) ────────── │ map loaded, scores reset
  │ ◄── PLAYER_LOADOUT × roster ──────────── │ others get PLAYER_JOIN + PLAYER_LOADOUT
  │ ◄── LEADERBOARD × boards, SPOT_RECORDS ─ │ rail spot record table, paged (§12b);
  │       (whole table) ──────────────────── │   again to everyone after MAP_CHANGED
  │ ── PING ×8 (4 Hz) ─────────────────────► │
  │ ◄── PONG ─────────────────────────────── │ clock locked
  │ ── BIKE_STATE @60 Hz ──────────────────► │ first valid state = spawn; chunks activate
  │ ◄── BIKE_BATCH / NPC_BATCH / RADAR ───── │
  │ ◄──► events (heat, gates, chat …) ────── │
  │ ── disconnect ─────────────────────────► │ PLAYER_LEAVE to the others
```

Before `WELCOME`, the server accepts nothing but `HELLO` from a peer.
Duplicate names get a suffix (`Ana (2)`). Player ids are the lowest free
number from 1.

## 12a. Map selection, handling modes, scoreboard

**Map selection** (`map_select`, default `first_player`; in-process NPC mode
only, agent mode always behaves as `fixed`):

* The server boots without a map (*lobby*): no `WorldSim`, no NPCs. It
  advertises the maps it can run: every usable sim bundle in
  `res://assets/sim` / `user://sim`, the configured `sim_bundle`, and the
  procedural `grid` (`SimMapData.server_map_ids`). `map` is only the default
  highlighted in the picker.
* The first player to join is the **picker** (`WELCOME.picker` = their id).
  Players joining meanwhile are told who picks and wait. If the picker
  leaves, the longest-connected remaining player becomes the picker
  (`MAP_CHANGED` state 0 with the new id).
* `MAP_SELECT` is accepted only when all of these hold, otherwise it is
  counted as a violation, logged (`map_select_rejected`) and answered with a
  `NOTICE`: the server is in the lobby; the sender is a player and is the
  picker; the id is byte-for-byte one of the advertised ids (the id is never
  used to build a path); the map loads. It shares the event rate limiter
  (10/s, burst 20).
* On success the server loads the map's `WorldSim`, resets the session
  scores, broadcasts `MAP_CHANGED` (state 1) and logs `map_selected`. Later
  joiners get the map in `WELCOME` and no picker.
* When the last player leaves, the map stays for `lobby_grace_s` (60 s);
  then the sim, NPC world and pursuits are dropped and replaced by fresh
  ones (`map_unloaded`) and the next player picks again.
* `map_select = fixed`: the configured `map` is loaded at boot and never
  changes; `MAP_SELECT` is always refused.

Client (`JoinFlow`, `LivingWorld`): picker → map picker listing the server's
maps, the ones not installed locally greyed out; other map than the loaded
one → `MapSwitch` reloads the launcher on that map and re-joins; map not
installed → message + disconnect; then the Realistic / Arcade choice.
Headless clients and `--no-join-ui` answer the screens themselves.

**Handling mode** is a per-player, client-side choice (`HandlingMode` assist
presets applied to the local bike). The server only stores and relays it:
`HELLO`, roster, `PLAYER_MODE`, `SCOREBOARD` rows, the `player_joined` /
`player_mode` / `combo_banked` log lines. Venue lap boards are split:
Realistic laps keep `lap:<venue>` (all rows recorded before modes existed
are Realistic), Arcade laps go to `lap:<venue>:arcade`.

**Scoreboard**: the server keeps each player's best single `COMBO_BANKED`
XP since the map was chosen (best-only: a lower combo changes nothing),
after the same checks as the all-time boards (`ComboBankValidator`, §12d;
the one absolute upper bound is `Leaderboards.max_combo_score`), and broadcasts
`SCOREBOARD` on change, on join, on leave (the leaver's row is gone) and on
a mode change. Scores reset when a map is selected or unloaded. The value is
whatever `StuntScorer.combo_banked` reported; there is no second scoring
system and no server-side replay of the combo. `stats` carries `top_score`.

## 12b. Rail spot records ("king of the rail")

Some rails are **named spots** (`spot_id` in the rail data, e.g.
`oran_podium_kink_01`; `RailCatalog.spots`). For every spot the server keeps
two boards, each **separately for Realistic and Arcade** (four values per
spot), each with exactly one holder, best-only (a tie keeps the holder):

| Board | Value | Key |
|---|---|---|
| distance | longest single grind on the spot, cm | `spot:<map>:<mode>:dist:<spot_id>` |
| xp | highest XP of a banked combo that contained a grind on the spot | `spot:<map>:<mode>:xp:<spot_id>` |

**Flow.** The client's `SpotRecords` node (`game/grind/spot_records.gd`)
listens to the bike's `GrindController`. When a grind on a named spot ends
(any reason but a reset, ≥ 1 m, handling mode unchanged during the grind) and
beats the record the client knows, it sends `SPOT_RESULT` with XP 0. The
combo XP is only known when the combo banks (`StuntScorer.grind_scored`,
possibly many seconds later): it is sent then as a second `SPOT_RESULT`
carrying the same grind's numbers plus the XP. The server treats the two
boards independently, so the second message can only improve things. The
client sends at most one result per 0.6 s (queued, merged per spot + mode).
On a record change the server broadcasts one-record `SPOT_RECORDS` to
everyone; a joiner, and everyone after `MAP_CHANGED`, gets the whole table of
the loaded map in pages (only rows with a holder, only spots the map still
has; an empty table is one 4-byte packet). All `SPOT_RECORDS` travel on the
bulk channel so a change can never overtake the table it belongs to; a table
that overtakes `WELCOME` (other channel) is kept by `NetClient` and read
after it. Size: Oran Park with 80 spots, every row taken in both modes, is
160 rows ≈ 7 KB in 15 packets once per join; a single change is ≈ 50 bytes
to each player.

**Authority.** The client measures the grind; the server decides whether to
believe it (`SpotRecordStore.validate`). A result that fails is dropped
without an answer, counted (`stats.spot_rejected`, `violations`) and logged
(`spot_rejected` with the reason); it is not a strike.

| Check | Rule | Default |
|---|---|---|
| Rate | token bucket per client; over budget = dropped + strike | 2/s, burst 4 |
| Role | players only (an agent's result is malformed) | |
| Spot | id is in the `RailCatalog` of the **loaded** map. A server with **no rail table** (no map and no `rail_map`, or an empty table) cannot judge the id: it logs `rail_table_missing` once when it starts, then ignores results quietly (`stats spot_ignored`, one `spot_result_ignored` info line for the first; not a violation, the client's map has the rail) | |
| Distance | `min ≤ distance ≤ spot length × factor + slack` | 1 m; × 1.05 + 0.5 m |
| Duration | `0 < duration ≤ max` and `duration ≥ distance / max_speed` | 60 s |
| Speed | entry, peak and `distance / duration` ≤ `max_speed`; `distance / duration ≤ peak × 1.1 + 1` | 60 m/s |
| XP | `xp ≤ xp_base + xp_per_m × distance`, and ≤ the combo bound | 5000 + 2500/m; 2 000 000 |
| Position | the player's last validated `BIKE_STATE` is within `spot length + reach` of the spot's mid point (horizontal); a player who never sent a state is refused | 150 m |

The handling mode is the one in the message (the XP result can arrive after
the rider switched mode); like the mode itself it is a client claim.

**Server data.** When a map loads the server builds
`RailCatalog.for_map(map_id, rail_dir)` — for Oran Park the spot table of
`<rail_dir>/chunks/rails/index.json`, for the other maps the built-in
`StaticRails`; no chunk rail file is parsed and no node is created. Measured
on the dev machine with a synthetic index of 60 spots: 0.6 ms to build, about
60 KiB kept. (For reference, parsing one chunk's rail JSON — 120 rails, 1531
points, 48 KB — takes 2.4 ms and holds 134 KiB; the server never does that.)
The catalog is dropped with the map. `rail_map` names the table to use on a
`fixed` server that runs without a map (demo population, tests).

**Persistence.** `SpotRecordStore` is owned by `Leaderboards` and written by
the same `save_file()` into the same `leaderboards.json` (atomic temp file +
rename, every `save_interval_s` when dirty and at shutdown), under `spots`:
`{ "<map>": { "<spot_id>": { "realistic": { "dist_cm", "dist_by", "xp",
"xp_by" }, "arcade": {…} } } }`. It is not a set of `LEADERBOARD` boards
because those are top-N lists by player name that are all sent to every
joiner and whose names are limited to 32 bytes; a spot record is one holder
and travels in `SPOT_RECORDS`. Files written before this section existed
load unchanged; a damaged section is skipped row by row.

**Client.** `SpotRecords.get_record(spot_id, mode)` returns `{ distance_m,
distance_holder, xp, xp_holder }` — the server's row online, the player's
own best offline (SaveGame section `spot_records`, holder `YOU`; personal
bests are tracked online as well). `record_taken` fires when the server's
broadcast names the local player (also under a name the server made unique:
the value that comes back is matched against the one that was sent).
`RailKingBanner` shows the holder while the player is within 45 m of a
spot's rail and somebody else holds its record in the player's current mode.

## 12c. Server-side progression (per-player ledger)

The server keeps its own progression record for every **player id**: XP,
level, mastery per discipline, flagship XP, unlocked titles, cash earned,
combo count, best combo, visits. It is fed only by combos the server has
validated (§12d), using the same `RiderProgression` class and `StuntTuning`
curve as the client, so levels and titles mean the same thing on both sides.

* **Player id.** 16 random bytes the client creates once
  (`Crypto.generate_random_bytes`) and keeps in its save (`SaveGame` section
  `net`, key `player_id`, 32 hex digits; one per save slot). It is sent in
  `HELLO` only and never relayed to other players. It is **not an account**:
  there is no password, no registration and no proof of ownership. Anyone
  who copies a save file (or reads the id off the wire on the same LAN) *is*
  that player as far as the ledger goes. This is deliberate - the game is
  LAN-only among people who share a room or a house (§14), and the ledger
  holds nothing but prestige numbers. All zero = anonymous: such a player
  gets a session-only ledger that is never written.
* **Files.** `<state_dir>/players/<32 hex>.json`, one per id, ≤ 4096 bytes
  (measured: about 400 bytes), written to `<file>.tmp` and renamed (atomic on
  POSIX: a crash leaves the previous complete file, and a stale `.tmp` is
  never read). The file name is built only from an id that is exactly 32
  lower-case hex digits. Saved with the periodic state save, when a player
  leaves and at shutdown. A damaged or oversized file is skipped (logged as
  `progress_damaged`, the player starts a fresh ledger that replaces it at
  the next save); every number read is clamped. At most
  `progression_max_players` (4096) files: further new ids play unrecorded
  (`progress_full`). Worst case on disk: 4096 × 4 kB = 16 MB.
* **Mastery** is attributed from the stunt list of the combo (the wire has no
  per-stunt breakdown): each listed stunt weighs in with its catalog base XP,
  per-second stunts with base XP × their share of the duration.
* **Reported back** as `PROGRESSION` right after `WELCOME` and after every
  validated combo (`NetClient.server_progression`, signal
  `progression_received`). The same id connected twice (one save on two PCs)
  shares one ledger object, so neither session overwrites the other.
* **LAN prestige.** Board `lan_xp` (name → ledger XP) rides the ordinary
  `LEADERBOARD` message; name tags show level and title (§7.3a).

**Reconciliation rule: the local save is the player's progression; the
server's ledger is a second, independent tally and is never merged into
it.** The client does not overwrite, raise or lower local XP, cash, mastery
or titles from `PROGRESSION`, in either direction:

* the two legitimately differ - the local save also counts offline play and
  other servers; the ledger counts only what *this* server validated;
* merging "max of both" would let any server (or anyone replaying a captured
  player id on a server they run) write into a player's save; merging "sum"
  double-counts every online combo;
* so the ledger is **informational**: UI may show "on this server: Lv N,
  X XP" next to the local numbers, and LAN-facing prestige (the `lan_xp`
  board) uses the server's value because that is the one other players can
  trust to have been validated here.

The level / title on a **name tag** is the client's own claim (its local
progression), relayed after allow-listing; it is decoration, not a record.

## 12d. Combo validation (anti-cheat)

The client scores stunts; the server decides whether a banked combo is
believable before anything counts. `NetClient` sends the fields of
`StuntScorer.combo_summary` as `COMBO_BANKED`; `ServerCore._on_combo` runs
`ComboBankValidator.validate()` with a context built **only from what the
server itself knows**:

| Context | Source on the server |
|---|---|
| `heat` | the highest pursuit level `PursuitState` had for the player during the combo's own duration + 3 s (a per-session log of level changes) |
| `bike_tier` | the server's copy of the bike roster (`BikeData.BIKES`, in the server pack) for the session's bike id; the tier byte of `HELLO` / `LOADOUT` is used only for ids the roster does not know; 0 = unknown = the most generous class |
| mode | the mode byte of the message must be a valid mode; the mode multipliers come from `StuntTuning` |
| `max_air_s`, `air_total_s` | flights measured from the airborne flag of the player's **validated** snapshots (sample times; a crashed / ragdoll rider is not flying) inside the same window |
| `wet_possible` | the server's own weather (wet now or within the last 60 s) |
| `bonus_cash`, `cash_payout_multiplier` | the pursuit-escape reward the server granted in the last 15 s (once; only if the list has `pursuit_escape`), plus `combo_purse_cap` (default 5000) per `time_trial` entry |

The validator computes the most the listed stunts could have paid (every
one-shot at its best landing, per-second stunts filling the whole duration at
the best listed rate, the combo multiplier the list itself earns) and refuses
claims above that, lists that cannot fit in the duration, finishers that were
not earned, and - new with the server's flight log - **air stunts without
air**: a flip / 360 entry counts `floor((longest flight + 0.05 s) / 0.5 s)`
rotations (1–3) instead of the former blanket triple, and a list with
one-shot air stunts when less than 0.3 s of air was seen is refused
(`no_air_time`). 0.5 s per rotation is a sustained 12.6 rad/s, about twice
the bike's air-control authority. An absolute cap
(`Leaderboards.max_combo_score`) still applies on top.

A refused combo: `stat_violations` and `combo_rejected` counters (also per
session), a strike, a `combo_rejected` log line with the reason and the
bound, and a `NOTICE` to the sender ("Combo not counted by the server
(reason)"; `NetClient.combo_refused`). Nothing else is sent to anyone. An
accepted combo, and only an accepted one, updates the all-time boards, the
session scoreboard, the ledger (§12c) and the pursuit stunt event - and
becomes the backing for **rail spot XP** (§12b): the XP of a `SPOT_RESULT`
is recorded only if it does not exceed the player's last validated combo,
that combo listed a grind, and it was banked at most 20 s earlier;
otherwise the XP claim alone is dropped (`spot_xp_dropped`, a violation)
while the distance, which has its own checks, stands.

Limits of this check, stated plainly: it bounds, it does not replay. A
modified client can still claim up to the bound for stunts it lists and has
the air time for, and the air-time and `stunting` / `covered` flags come
from the client's own snapshot. It stops absurd scores and free XP, not a
careful cheat on a LAN among friends.

## 12e. Oran Park (`map=oran_park`) and map data on the server

The server offers `oran_park` when `res://assets/sim/oran_park.simmap.json`
and `oran_park.rgc` are present (export: `godot --headless --path game -s
res://sim/export_sim_bundle.gd -- --map=oran_park`; 1.8 KiB + 22.4 MiB; loads
in about 1-3.5 s; +50 MiB RSS). The graph has 149,246 edges: 42,564 car
lanes, 52,780 junction connectors with give-way, 1,751 roundabout ring lanes
and 115 signal controllers.

The whole graph is in memory, but the simulation is interest-managed. Only
the 3 x 3 chunks around each rider are active: 8 vehicles and 6 pedestrians
per chunk, 126 NPCs per rider, with a global cap of 1040 that comes from the
bundle. `npc_global_cap` can raise that cap but not lower it; to thin the
map, edit `config` in the `.simmap.json`. The population is pulled to within
450 m (vehicles) or 220 m (pedestrians) of the nearest rider. NPCs more than
3 chunks from every rider are left to hibernate with their chunk.

Line of sight for police and helicopter comes from `WorldCollision` (height
fields and building footprints), loaded per active chunk at about 57 KiB and
6 ms each. Together with the rail spot table (§12b) it is read from the **map
data directory** (cfg `rail_dir`), which must contain:

| Path | Files | Size | Read by |
|---|---|---|---|
| `server/heightfields/index.json` + `*.h16` + `*.s8` | 513 | 3.2 MiB | `WorldCollision` (terrain) |
| `chunks/collision/chunk_XX_YY_bld.json` | 256 | 15.6 MiB | `WorldCollision` (building footprints) |
| `chunks/rails/index.json` | 1 | 48 KiB | `RailCatalog` (named spots) |

770 files, **18.8 MiB**, out of a 1.5 GB map data directory. Nothing else of
it is read by the server: not the GLB chunks, not the EXR height maps, not
`road_graph.bin` / `.json` (the compiled graph is inside the `.rgc`).

**Where the server finds it.** Map data is git-ignored and is *not* in the
server pack (`deploy/export_presets.server.cfg` excludes `assets/map_data/*`,
and `deploy.sh` leaves it out of the scratch copy the pack is built from).
`ServerConfig.resolve_map_data_dir()`: an explicit `rail_dir` is used as it
is; the default `res://assets/map_data` is used when it has the data (a
development tree); otherwise `map_data/` in the server's working directory
(the folder that holds the pack: `/home/container` under Pterodactyl), else
next to the engine binary. The start-up line `evt=map_data dir=… source=
project|beside_pack|config|none rails=… collision=…` says what was found.
Without the data every map still runs; Oran Park then has no rail records
and logs `world_collision_missing` (police see through terrain and
buildings).

**How it gets there.** `scripts/server-sync.sh push` (after the pack):
`rsync -rLt --files-from=<the list above>` into `<server dir>/map_data/` -
only listed files are sent, files in `map_data/` that are no longer listed
are removed, nothing outside that folder is touched - and writes
`MANIFEST.data.sha256` (SHA-256 of every sent file, plus of the sim bundles
`pack/assets/sim/*` the pack was built from). `scripts/server-sync.sh data`
prints the list with sizes without contacting the server.
`scripts/server-sync.sh check` now also reports **data drift**: local data
manifest against the server's (changed / missing / only on server) and the
server's manifest against a re-hash of its own `map_data/` (a file deleted
or damaged there). `EBIKE_SERVER_HOST=local:<dir>` runs the data half
against a local folder (`tests/server_pack_test.sh`).

**Venue pads.** The clients level the terrain under the three venues
(`WorldPad`, docs/WORLD_STREAMING.md §7) and stand the venue floor on it; the
server's height fields are the ungraded ground (up to 8 m off under the race
circuit). `WorldCollision.open()` therefore installs the same platforms from
`ServerVenuePads` (`game/server/venue_pads.gd`), evaluated per query on top
of the 15.6 m field:

| Venue | Origin x, z | Footprint (x, z) | Floor (pad level + lift) | Blend margin |
|---|---|---|---|---|
| Pump track | 48, 152 | 10 … 86, 132.5 … 172.5 | 100.30 + 0.15 m | 12 m |
| Race circuit | 572, −4292 | 272 … 812, −4697 … −3907 | 63.43 + 0.03 m | 60 m |
| MX track | −4036, 820 | −4196 … −3884, 639 … 996 | 67.27 + 0.03 m | 30 m |

Inside a footprint `height_at()` is the venue floor and `line_of_sight()`
runs over it; in the margin the terrain blends back with the clients'
smoothstep. The numbers are a copy of what `OranParkMap.venue_pads()`
derives from the 513² height tiles (which the server does not have); a map
data directory may override them with `server/venue_pads.json`
(`{"pads": [{"id", "rect": [x, z, size_x, size_z], "y", "margin", "lift"}]}`).
`tests/world_server_collision_test` checks the copy against the client's own
pads whenever the full map data is installed (600 random points: 0.000 m).

**Tick scheduling.** Three rules keep the worst server tick down with riders
spread over the map (each has its own 126 NPCs; nothing is shared):

* *Split NPC tick* (`ServerCore.npc_split`, used when the in-process world
  runs at `tick_hz` ≥ 2 × `npc_hz`): the agents with an even id step and are
  sent on the NPC tick, the odd ones on the following server tick
  (`NpcWorld.tick(dt, now, part)`). Every agent still steps once per NPC
  tick with the same `dt`; an odd agent's records are simply stamped 16.7 ms
  later, which the client's jitter buffer absorbs.
* *The interest pass waits one tick* when it would share a tick with the
  start of an NPC tick.
* *One ambient path search per sim tick* (`WorldSim.PATH_SEARCHES_PER_TICK`,
  `WorldContext.path_searches_left`): a car choosing a destination or a
  pedestrian planning a stroll that finds the budget used plans on a later
  tick. Traffic searches are bounded to 1,500 expansions like the
  pedestrians' (an unreachable goal used to flood the whole graph: 22 ms).
  Police plan on their own one-per-tick budget.

Also: sleep time of hibernated agents is a clock difference instead of a
per-tick walk, and the spatial hash rebuild is inlined.

Log events: `world_collision_ready`, `world_collision_missing`, `map_data`.
There are 21 safehouses in the bundle. There are no protocol changes: NPC
ids, chunks and records are as on every map, and world coordinates are the
map's own (±8000 m, y 42-170 m).

**Measured, tick scheduling** (x86 development machine, `ServerCore` with a
counting transport, 8 riders in 8 bubbles, 996 NPCs awake, 30-40 s after a
10 s warm-up, before / after interleaved three times while other suites
were running, load average 10-13 on 16 threads): worst tick 23.2-27.8 ms →
13.5-17.7 ms, p99 13.2-17.9 → 9.6-12.7 ms, ticks over 12 ms 41-673 → 4-30
of 1800; the mean is unchanged (4.9-6.7 → 5.0-6.5 ms: the same work, spread
evenly). With real sockets and eight
client processes on the same machine (`oran_net_loopback.sh bench`): before,
on the idle machine (load 1), 4.1 ms average, per-second worst 7.0-14.4 ms;
after, with the machine busy (load 13), 7.8 ms average, per-second worst
10.1-19.9 ms, most of them 10-14 ms. **The after-state has not been
measured on an idle machine** (the before-state at load 11-28 is the
paragraph below); by the ratio above the worst tick should be 8-9 ms there.

**Measured, earlier** on the x86 development machine while other test suites were
running (load average 11-28 on 16 threads), `oran_net_loopback.sh bench`,
8 riders in 8 separate bubbles (70 active chunks, about 1000 NPCs awake):
tick 9.4 ms average, 67 ms worst (per-second maxima mostly 13-25 ms), 47 %
of one core, 250 MiB RSS, about 9.7 kbit/s out per player. One rider: 128
NPCs awake in 9 chunks, 1.2-1.3 ms per sim tick. **Not measured on ARM64.**
By the same 0.35-0.45x single-thread estimate as §11.3 a Pi 5 class board
would not hold 60 Hz with eight riders spread over Oran Park at this
population (estimate: 20-27 ms average tick); use `tick_hz=30` there or
lower the per-chunk counts in the bundle's `config`.

Tests: `tests/oran_sim_test.gd`, `tests/oran_net_loopback.sh [bench]`,
`tests/oran_play_test.tscn`, `tests/server_pack_test.sh`.

## 12f. Spot Builder replication

Since protocol 5 the pieces players place with the Spot Builder (ramps,
rails, a ledge: `game/builder/`) are **the server's**: every player on the
map sees them, they are solid and grindable for everyone, and they are kept
per map across restarts. Code: `game/server/spot_piece_store.gd`,
`ServerCore._on_piece_add/_remove`, `NetClient.send_spot_piece_add/_remove`,
`SpotBuilder` (online half).

**Flow.** A client only *asks*. `SPOT_PIECE_ADD` carries a type (index into
`NetProtocol.SPOT_PIECE_IDS`, the same nine ids as `SpotCatalog`, checked
equal by a test) and a transform (global position in cm, unit quaternion).
The server checks it against its own state and either broadcasts the piece
to everyone (`SPOT_PIECES`, one row: piece id, owner's player id or 0, type,
transform) or answers the sender alone with `SPOT_PIECE_REFUSED` and a
reason. Nothing appears on any client, the placer's included, before the
server says so. `SPOT_PIECE_REMOVE` names a piece id; only the owner may.
A joiner, and everybody when a map is loaded, gets the whole table in pages
of 40 (`SPOT_FULL_BEGIN` / `_END` flags as for `SPOT_RECORDS`; the header
also carries the two caps, 0 = the server has the builder switched off). The
table is per map, not per interest bubble: at most 255 × 27 bytes.

**What the server checks** (each with its `SPOT_PIECE_REFUSED` reason):

| Reason | Rule |
|---|---|
| `disabled` | `spot_builder=false`, or a cap of 0 |
| `no_map` | no map is loaded (lobby) |
| `no_state` * | the server has not accepted a `BIKE_STATE` from this player yet |
| `bounds` * | (decoder) type on the list, position inside the world, finite unit quaternion, else the packet is *malformed*; (server) where the server holds the terrain height field (§12e) the piece is not more than 3 m under it or 40 m above it |
| `range` * | within 160 m of the player's last **validated** position (the builder's aim ray is 150 m) |
| `tilt` * | the piece's up axis within 60° of vertical (the builder aligns to slopes up to that) |
| `too_close` | no rider (anyone's last validated position, the placer's included) within 4.5 m horizontally: a ramp cannot be dropped into somebody's front wheel |
| `overlap` | not within 25 cm of another piece's origin |
| `player_cap` | `spot_pieces_per_player` (16, hard limit 64), counted per player id **and** per LAN address, so a new player id does not reset the share |
| `map_cap` | `spot_pieces_per_map` (96, hard limit 255). When the map is full the oldest piece of a player who is **not connected** makes room (`SPOT_PIECE_GONE`); if everybody who owns a piece is here, the request is refused |
| `rate` | one request a second, burst of 6 (add and remove share the bucket; a remove costs half) |
| `not_owner`, `unknown` | removing a piece that is somebody else's / does not exist |

The reasons marked * cannot come from the unmodified client (it checks them
before sending) and are counted as **violations** (`rule=spot_piece_<reason>`,
§8); the others are what an honest builder runs into and are only logged
(`evt=spot_piece_refused`). The client applies the same rules to tint the
placement ghost red, but that is a courtesy: the server decides.

**Ownership.** A piece belongs to the player id of the `HELLO` (the 16-byte
id of §12c; it is an unauthenticated claim, as everything else about a LAN
peer, §14), and to the LAN address it was placed from where that address is
not loopback. An anonymous player owns by address. The owner's *player id on
the wire* (2 bytes in each row) is 0 while the owner is not connected; the
stored id and address are never sent to other clients.

**Persistence.** `<state_dir>/spots/<map id>.json` (atomic rename, written
with the other state every `save_interval_s`, on shutdown and when the map is
unloaded): `{ version, map, next_id, pieces: [{ id, type (string id), owner,
addr, name, pos, rot, t }] }`. The file is read like a packet: unknown types,
positions off the map, broken or upside-down rotations, duplicate ids and
rows of the wrong shape are skipped, at most 255 rows are taken, names are
sanitised. To clear a map, stop the server and delete its file; to switch
the feature off, `spot_builder=false` (clients are told with a cap of 0 and
their builder stays shut).

**Client.** `SpotBuilder` finds the `NetClient` (group `net_client`), shows
each row as the catalogue's node (`SpotCatalog.build`, collision on the world
layer, `GrindRail3D` registered like a local piece) and turns place / delete
into requests. The player's own **offline** pieces are taken out of the
world while online and are never uploaded; they come back offline. The piece
panel counts "your pieces / your share (n on the server)".

**Limits, stated plainly.**
* The server does not simulate bikes and its NPC paths do not know the
  pieces: traffic and police drive through a ramp placed on a road (on the
  clients the piece is solid for the local bike only, as every static
  collider). The 4.5 m clearance and the per-player cap bound how much
  griefing a piece can do; an operator can switch the builder off.
* Grinds on built rails cannot set a rail record: their spot ids are not in
  the server's table (§12b), so `SPOT_RESULT` is refused as an unknown spot.
* There is no in-game moderation (no "remove anybody's piece" for an
  operator, no expiry by age): delete the map's file, or let the map cap
  evict pieces of absent players.
* Positions are global; the builder assumes the client's floating origin
  does not move while pieces stand (it does not move in this game today).

Tests: `tests/net_spot_pieces_test.gd`, `tests/net_piece_loopback.sh` (§17).

## 13. Failure modes

| Situation | Behaviour |
|---|---|
| Lost unreliable packet | Interpolation spans the gap; > 1 lost in a row → brief extrapolation (≤ 250 ms), then hold, then blend back. One-shot events use counters, so they are not lost. |
| Reordered / duplicated packet | Dropped by ENet sequencing and by `seq`. |
| Client silent | Server: ENet timeout → `PLAYER_LEAVE`. Other clients: proxy holds, then is removed after 3 s without data (NPC proxies: 4.5 s). |
| Server silent for 6 s | Client disconnects itself (`disconnected("timed out")`) and returns to offline play; the local bike never stops simulating. |
| Server shutdown | `NOTICE(shutdown)` to everyone, leaderboards saved, peers disconnected after the notice is flushed, exit 0. Triggered by `<state_dir>/shutdown.request` (headless Godot 4.8 gets no close notification on SIGTERM — verified — so `deploy/ebike-server-run.sh` converts the signal into that file). |
| Server crash | Clients time out after 6 s. systemd restarts the server (`Restart=on-failure`); clients reconnect through the browser. Leaderboards are saved every 60 s and written atomically (temp file + rename). Pursuits and NPC state are not persisted. |
| Agent worker dies (`npc_mode=agent`) | Its puppets are removed; players keep riding in an empty city until it reconnects (`spawn_agent` does not auto-restart it; run it as its own unit if that matters). |
| Wrong protocol / game version | `REJECT` with reason and the server's protocol number; the browser greys out incompatible servers from the beacon already. |
| Server full | `REJECT(full)`; the beacon carries `players/max` and a full flag. |
| Wi-Fi burst loss | Jitter buffer delay grows towards 80 ms; beyond that remote bikes stutter but the local bike is unaffected (it is never corrected by the network). |
| Clock drift / suspend | Offset re-estimated continuously (min-RTT of the last 8), slewed. |
| Two servers on one LAN | Both appear in the browser (keyed by ip:port). Two servers on one **machine** need different game ports; the beacon is sent from an ephemeral port, so they do not conflict. Only one **listener** per machine can bind 42420. |
| Sanity false positive | Dropped snapshots only; after 30 in a row the server resyncs (§8). |

## 14. Security model

**Goal:** the game is reachable from the local network only, and a
misbehaving LAN peer cannot crash the server or affect other players beyond
what the protocol allows. **Non-goals:** authentication, encryption,
anti-cheat. Anyone on the LAN can join, read traffic and spoof datagrams.

Layers, outermost first:

1. **Network placement.** Do not port-forward 42420/42421 on the router. No
   UPnP or NAT-PMP request is ever made; there is no master server and no
   outbound connection of any kind.
2. **Host firewall — the real boundary.** `deploy/firewall-apply.sh` detects
   the LAN interface and subnet and loads an nftables table of its own
   (`inet ebike`; nothing else on the host is flushed or reordered) that
   accepts 42420–42421/udp only when the packet arrives **on the LAN
   interface with a source inside the LAN subnet**, rate-limits per source,
   and drops new flows to those ports from everywhere else: `tailscale0`,
   docker bridges, public NICs, all of IPv6. Replies to the host's own
   outgoing UDP flows are left alone (`ct state new`), and there is no output
   chain, so unrelated services on a busy host are unaffected. Verified in a
   network-namespace test (`net_netns_test.sh`): packets from a public
   source and from a Tailscale-like link never reach the server process.
3. **systemd sandbox.** `IPAddressDeny=any` + `IPAddressAllow=` private
   ranges (kernel-enforced per unit), unprivileged user, read-only system.
4. **In-game LAN filter (`LanFilter`) — a guard rail, not authentication.**
   On every new ENet peer the server parses the remote address and resets the
   connection immediately unless it is loopback or inside the server's LAN.
   No `REJECT` is sent, no session is created, no packet from that peer is
   parsed. Two levels:
   * **Hard rule, cannot be configured away by `lan_cidrs`:** only loopback
     and RFC 1918 (`10/8`, `172.16/12`, `192.168/16`; IPv4-mapped IPv6 is
     unwrapped). Link-local, ULA, every global address and **CGNAT
     `100.64.0.0/10` — which is what Tailscale uses — are refused.** A server
     that is also reachable at `100.x.y.z` over Tailscale still refuses every
     peer arriving that way.
   * **Narrowing to the real LAN (`lan_cidrs`, default `auto`):** "RFC 1918"
     is not the same as "my LAN" on a host that runs containers: docker
     bridges use `172.17.0.0/16`, `192.168.16.0/20` and so on, and a process
     in a container would pass the hard rule. With `lan_cidrs=auto` the
     server accepts only the subnet of its LAN interface (e.g.
     `192.168.4.0/22`) plus loopback. The LAN interface is
     `lan_interface` (default `auto` = the interface carrying the default
     route; never `lo`, `docker*`, `br-*`, `veth*`, `virbr*`, `tailscale*`,
     `wg*`, `tun*`, `pterodactyl*`, `cni*`, `podman*` …, never a network whose
     addresses are not private). `lan_cidrs` accepts only private subnets, so
     it can narrow the hard rule but never widen it. The accepted ranges are
     printed at start-up (`evt=server_listening … accept=127.0.0.0/8,192.168.4.0/22`);
     refusals log `reason=not_lan` or `reason=outside_lan_cidr`.
   * **Bind and beacon follow the same choice.** `bind_ip=auto` binds the
     game socket to the LAN address only (the port then does not exist on
     `tailscale0` or the bridges; verified: connecting to the same machine's
     100.x or 127.0.0.1 address gets no answer). The discovery beacon goes
     only to that interface's directed broadcast, computed from the real
     netmask (`192.168.4.0/22` → `192.168.7.255`).
   * The client applies the hard rule before dialling and to discovery
     replies. Given a `100.x` address it refuses with: "… is not a LAN address
     (100.64.0.0/10 is a VPN / Tailscale / carrier range). Use the server's
     192.168.x.x or 10.x.x.x address."
5. **Protocol hardening.** Fixed layouts, every length and count validated,
   strict UTF-8, size caps before parsing, no Variant decoding, token-bucket
   rate limits, strike counters and kicks, per-message direction checks,
   handshake timeout, hard player cap (32).

### Threat notes

* **The IP filter proves nothing about identity.** UDP source addresses can
  be forged. A forged *private* source address from outside the LAN is only
  stopped by the router (ingress filtering / NAT) and the firewall's
  interface rules, not by the game. What the filter does achieve: if the
  machine is accidentally exposed (public IP on a VPS, port forward, VPN
  interface), strangers cannot complete a connection, because ENet's
  connect handshake needs the replies to come back to the forged address.
* **Spoofed datagrams inside the LAN.** A LAN attacker who can sniff another
  player's ENet session ids can inject packets into that session. Out of
  scope: LAN peers are trusted not to do this; use a wired/WPA2+ network you
  control. DTLS (`ENetConnection.dtls_*`) is the upgrade path if this ever
  matters.
* **Amplification.** The beacon is unsolicited broadcast; probe replies are
  ~40 bytes for a 20-byte probe and only go to LAN sources. ENet's connect
  reply is not larger than the request. No useful amplification vector.
* **Discovery spoofing.** Any LAN host can broadcast a fake beacon. The
  browser only lists LAN sources and connects to the datagram's source
  address; a fake server could show a silly name and accept your join —
  it gets your nickname and bike spec, nothing else.
* **Resource exhaustion.** Bounded: ≤ 32 peers (ENet), ≤ 12 kB per packet,
  spec JSON ≤ 8 kB parsed once per 2 s per peer at most, NPC count capped
  globally, firewall rate limit per source.
* **Persistence.** The server writes only inside its state directory
  (leaderboards JSON, atomically). Names are sanitised before they reach
  logs (logfmt quoting) and files.
* **Tailscale / VPN interfaces** (`100.64/10`) are never LAN. The project
  rule is RFC 1918 + loopback only, so do not use `allow_cidrs` for them:
  that option exists for unusual private setups and turns the server into
  something other than a LAN-only server. Always give clients the server's
  `192.168.x.x` address, even when both machines are also on a tailnet.
* **Container hosts.** Anything that can run a process in a container on the
  server machine is, network-wise, on a private address next to the game
  port. `lan_cidrs=auto`, `bind_ip=auto` and the interface-scoped firewall
  rule each close that independently.

## 14a. Deploying to the LAN server

The procedure is parameterised by an SSH alias, `ebike-server`, defined in
`~/.ssh/config` on the dev machine and pointing at the server's **LAN**
address:

```
Host ebike-server
    HostName 192.168.4.35          # the LAN address, not the Tailscale 100.x one
    User <login on the server>
    IdentityFile ~/.ssh/id_ed25519_ebike_server
```

`deploy/deploy.sh` does everything that needs no root; the two root steps
are collected in one generated script that the server's admin runs.

```sh
# 1. dev machine: see the plan (only a read-only `uname -m` is run on the host)
deploy/deploy.sh --host ebike-server --dry-run --fetch-godot --build-on-host

# 2. dev machine: copy and start a no-root instance for a LAN smoke test
deploy/deploy.sh --host ebike-server --fetch-godot --build-on-host --start=nohup
#    (--allow-missing-extension instead of --build-on-host skips the native library)

# 3. on the server, as root — preview, then apply
sudo ~/ebike-server/sudo-install.sh --dry-run
sudo ~/ebike-server/sudo-install.sh --firewall-only     # LAN-only firewall
sudo ~/ebike-server/sudo-install.sh                     # + hardened system service
```

What `deploy.sh` does, in order:

1. `ssh ebike-server bash -s` → `uname -m`; `aarch64` selects the arm64
   builds, `x86_64` the x86_64 ones, anything else is an error. Remote
   commands are always fed to `bash -s`, so the login shell (fish on the
   current server) never parses anything but those two words.
2. Engine: `build/server/ebike-server.<arch>` (exported) or the official
   `Godot_v4.8-stable_linux.<arch>` binary, which `--fetch-godot` downloads
   from the GitHub release and verifies against the release's
   `SHA512-SUMS.txt` (`deploy/fetch-godot.sh`). No matching engine → error
   naming the missing files.
3. GDExtension: `game/bin/libebike.linux.template_release.<arch>.so`. If it
   is missing the script stops, unless `--build-on-host` (rsync `native/` to
   the host and compile there with its gcc/cmake through
   `build-aarch64.sh --native`) or `--allow-missing-extension`.
4. Server pack: `godot --headless --export-pack "Linux Server <arch>"` on a
   scratch copy of `game/` with `deploy/export_presets.server.cfg` → 25 MiB
   `ebike-server.pck` (23 MiB of it the two sim bundles; no export templates
   needed, `game/` untouched). Streamed map data is left out of the copy and
   of the pack (§12e); the client-only `GameSettings` autoload is removed
   from the scratch project (its script needs `res://ui`, which the server
   preset drops). `deploy/pack-list.py <pck> [--summary]` lists the result.
5. `rsync` to `~/ebike-server/` on the host: `godot`, `ebike-server.pck`,
   `bin/*.so`, `deploy/` scripts, `sudo-install.sh`. `state/` and
   `server.cfg` on the host are never overwritten.
6. `--start=nohup` (or `user` for a `systemctl --user` unit) runs
   `deploy/server-ctl.sh start` there: no root, state under
   `~/ebike-server/state`, log in `state/server.log`, graceful `stop`.
7. Prints the root commands. `sudo-install.sh` runs
   `firewall-apply.sh --persist` (own nftables table scoped to the LAN
   interface and subnet; `--uninstall` removes it; it writes
   `/etc/nftables.d/ebike.nft` and prints how to load exactly that file at
   boot with `ebike-firewall.service`, a oneshot unit shipped in `deploy/`
   and printed by `firewall-apply.sh --print-unit` - never by enabling
   `nftables.service`, whose `/etc/nftables.conf` normally starts with
   `flush ruleset` and would wipe the host's other tables) and `install-server.sh`
   (user `ebike`, `/opt/ebike-server`, `/etc/ebike-server/server.cfg`,
   `/var/lib/ebike-server`, `ebike-server.service`).

After step 2 the server log must show the LAN choice, e.g.

```
evt=lan_network iface=enP7s7 cidr=192.168.4.0/22 broadcast=192.168.7.255 address=192.168.4.35
evt=server_listening port=42421 bind=192.168.4.35 accept=127.0.0.0/8,192.168.4.0/22 …
evt=discovery_started port=42420 targets=192.168.7.255,127.0.0.1
```

and the game's LAN browser on a mini PC in `192.168.4.0/22` lists it. If
the wrong interface is picked, set `lan_interface="enP7s7"` in
`~/ebike-server/server.cfg` and `server-ctl.sh restart`.

## 15. Shared police pursuits

State lives in `PursuitState` on the server; the police AI (Phase 3) reads it
and drives `NpcAgent`s. Rules implemented and unit-tested:

* **Heat is per player** (0–5) and only rises for the player who commits the
  offence. A rider who is merely nearby is a *witness*, not a target.
* **A pursuit is a group.** The first offender opens a group. Another
  offender within **300 m** of any member joins the same group; two groups
  whose members come within 300 m merge (units are pooled).
* **Group heat = the highest member heat.** It decides the response tier
  (unit count, highway patrol, helicopter, roadblocks) for the whole group,
  so riding with a heat-5 friend brings the helicopter to you as well.
* **Units belong to the group, not to a player.** Every unit picks its target
  through `pick_target(group, unit_position, visibility)`: nearest member,
  weighted towards higher personal heat, heavily penalised when the member
  is not currently visible to any unit. This makes **distraction** work: a
  friend who rides through the units' view pulls them off a rider who has
  broken line of sight.
* **Cooperative escape.** A member more than **900 m** from every other
  member for **20 s** splits into their own group and takes no units along
  (units stay with whoever they can see). Each group decays independently:
  a decay step lowers every member's heat by one; at 0 the member leaves and
  an empty group closes. So one rider can lead the police away while the
  other cools down.
* **Replication.** Police units are ordinary NPC records, so every player
  whose bubble contains them sees the same cars, the same light bars and the
  same helicopter spotlight. `HEAT` messages carry player heat + group id +
  group heat + member list to all players (minimap, HUD).
* Heat changes come only from the server (police AI, or the `/heat` debug
  command when `debug_commands` is on); clients cannot set heat.
* **Rider state the police AI reads online** (the same keys `LivingWorld`
  feeds offline, docs/INTEGRATION.md): `stunting` and `covered` are the two
  flag bits of the validated bike snapshot (body byte 57; `covered` is also
  set by the server's own building data where the map has it), `bike_tier`
  is the session's tier from the server's bike roster (§12d), and `in_venue`
  is derived by the server: true for 6.5 s after it busted the player
  (arrest hold 2.5 s + release grace 4 s, the offline values), so a rider
  who is being released cannot collect new offences or be chased at once.
  While a rider is stopped, pursuit units brake to a walking pace inside
  7 m and take box-in slots around the rider instead of driving through
  (docs/POLICE.md).

## 16. Configuration and operations

`ServerConfig`: defaults < `server.cfg` (`[server]` section) < environment
`EBIKE_<KEY>` < command line `--key=value` (after `--`). Full key list with
comments: `game/server/server_config.gd`; example: `deploy/server.cfg.example`.

Logs are one logfmt line per event on stdout (`t=… lvl=… evt=… k=v`), e.g.
`server_listening`, `peer_rejected`, `handshake_rejected`, `player_joined`,
`player_left`, `sanity_violation`, `sanity_resync`, `heat_changed`,
`race_event`, `lobby_ready`, `map_picker`, `map_selected`,
`map_select_rejected`, `map_unloaded`, `player_mode`, `combo_banked`,
`combo_rejected`, `player_info`, `loadout_changed`, `progression_ready`,
`progress_damaged`, `progress_full`,
`rails_loaded`, `spot_result`, `spot_record`, `spot_rejected`,
`spot_xp_dropped`,
`violation`, `violations_summary`, `rate_limited`, `packet_malformed` (§8),
`spot_pieces_loaded`, `spot_piece_added`, `spot_piece_removed`,
`spot_piece_refused`, `spot_pieces_evicted`, `spot_pieces_saved` (§12f),
`stats` (players, NPCs awake/hibernated, active chunks, wire
bytes/s, tick ms, CPU %, violations, malformed, rate-limited, rejected,
map, maps_loaded, top_score, spot_results, spot_rejected, spot_records,
combos, combo_rejected, ledgers, ledger_saves, violation_rules,
spot_pieces, spot_pieces_refused).

Relay rate keys (§10): `bike_lod_near_m` (120), `bike_lod_far_m` (350),
`npc_lod_near_m` (150), `npc_lod_far_m` (400), all 0–3000 m, 0 for the near
distance = off; `npc_far_divisor` (1–6, default 2).

Spot Builder keys (§12f): `spot_builder` (default true),
`spot_pieces_per_player` (0–64, default 16), `spot_pieces_per_map` (0–255,
default 96).

Combo / progression keys (§12c, §12d): `combo_purse_cap` (0–1 000 000,
default 5000), `progression` (default true), `progression_max_players`
(0–100 000, default 4096).

Sanity keys (§8): `max_speed` (m/s, default 120), `max_accel` (m/s², default
400), `teleport_slack_m` (default 6; values below 2 are applied as 2, twice
what clients flag by themselves), `teleport_burst` (1–10, default 3: flagged
teleports in quick succession, refilled at one per second), `strike_limit`
(default 240).

Map keys: `map_select` (`first_player` | `fixed`), `map` (default
highlighted map, or the fixed one), `lobby_grace_s` (0–86400, default 60).

Map data keys (§12b, §12e): `rail_dir` (map data directory: rail spot index
and the server collision subset; default `res://assets/map_data`, falling
back to `map_data/` beside the pack; read-only), `rail_map` (spot table for
a `fixed` server without a map, default none).

## 17. Tests

| Test | What it proves | Result on the dev machine |
|---|---|---|
| `tests/net_codec_test.gd` | round trips, quantisation bounds, truncation/garbage rejection, 20 000-packet fuzz; `HELLO` mode, `WELCOME` map block, `MAP_SELECT`, `MAP_CHANGED`, `PLAYER_MODE`, `SCOREBOARD`, `COMBO_BANKED` with its stunt list, beacon map id / lobby flag; `SPOT_RESULT` / `SPOT_RECORDS` round trips, id / mode / count / flag validation, page size, 20 000 mutated spot packets | 29 cases pass |
| `tests/net_protocol4_test.gd` | protocol 4: 68-byte state / 64-byte record / 18 per batch; rider block round trip and saturation; `HELLO` tier / level / title / id bounds; `PLAYER_INFO`, `PROGRESSION`, `COMBO_BANKED` strict decoding; title allow-list, name-tag text, relay on change; the validator wired into `ServerCore` (accept, reject by tier / heat / air time / cash / ungranted escape reward, notice, counters, agents); rail XP tied to a validated grind combo; ledger persistence, atomic rename, size bound, damaged / oversized / hostile files, id sanitising, player cap, shared ledger for one id; `stunting` / `covered` / `bike_tier` / `in_venue` reaching the sim; 30 000 mutated packets + 4000 hostile packets into a live core | 17 cases pass |
| `tests/net_lan_filter_test.gd` | IPv4/IPv6 parsing and classification, boundaries of every range, Tailscale/CGNAT refusal, multi-homed interface selection (/22 broadcast, docker/tailscale/veth skipped) | 131 cases pass |
| `tests/net_interest_test.gd` | grid convention, hysteresis, 3×3 relevance, NPC life cycle/pooling/budgets, pursuit rules | 17 cases pass |
| `tests/net_server_logic_test.gd` | `ServerCore` with a mock transport and **injected peer addresses**: LAN gate, handshake, relay, sanity checks, abuse, events, both NPC modes, gates, leaderboards, config, container-host narrowing (`lan_cidrs`, `lan_interface`) | 31 cases pass |
| `tests/net_lobby_test.gd` | `ServerCore`, mock transport, `map_select=first_player`: lobby → picker → select → late joiner → empty server back to the lobby after the grace period; unknown ids, non-pickers, malformed, repeated and flooded `MAP_SELECT`; picker hand-over; `fixed`; mode relay; per-mode lap boards; scoreboard best-only, bounds, rate limit, leavers, resets | 12 cases pass |
| `tests/net_spot_records_test.gd` | `ServerCore`, mock transport, hand-built `RailCatalog`: valid result accepted and broadcast; best-only on both boards; every rejection reason (unknown spot, distance, duration, speed, XP cap, position, no state) with its bounds; rate limit; Realistic / Arcade apart; paged table on join; persistence round trip and damaged files; protocol 2 refused; `rail_map` / `rail_dir`; catalog dropped with the map; catalog / chunk load cost | 15 cases pass |
| `tests/net_spot_loopback.sh` | real server + real `NetClient`s with `SpotRecords` over loopback ENet: A sets a record (distance, then combo XP), B gets the banner data (holder A, value, `[SIM]`), B's claim from 1 km away is refused, a separate Arcade record, save, a second server on the same state directory sends the table to late joiners, a protocol-2 client is refused | 26 checks pass |
| `tests/net_spot_pieces_test.gd` | protocol 5: the five Spot Builder messages (round trips, every truncation, trailing bytes, off-list types, off-map positions, broken quaternions, counts above the page size), `SPOT_PIECE_IDS` == `SpotCatalog.ids()`; `ServerCore` with a mock transport: broadcast, every refusal reason and which of them are violations, caps per player id and per address, map cap with eviction of absent owners, ownership across reconnects, rate limit, paged join table, persistence per map, a hostile piece file, lobby / disabled / agent peers; 40 000 mutated packets, 6000 hostile requests into a live core; `SpotBuilder` + `NetClient` on the client side (solid nodes, rails, requests in global coordinates, refusals, map change, disconnect) | 17 cases pass |
| `tests/net_piece_loopback.sh` | real server + real clients over loopback ENet: place / refuse (too close, share, range, not owner) / remove, the same table on every client incl. one 1 km away, the range refusal logged as a violation with rule and peer, save on shutdown, restore + ownership on a second server, map-cap eviction, protocol 4 refused | 29 checks pass |
| `tests/spot_records_client_test.tscn` | client side, no server: `SpotRecords` with a fake grind controller / scorer (what counts, per-mode personal records saved to and reloaded from `user://`, re-binding to a new bike), the online path against real `SPOT_RECORDS` packets (what is sent, when a record counts as taken, unique names, send throttle), `RailKingBanner` state, toast and layout | 12 cases pass |
| `tests/net_lobby_loopback.sh` | real server + 4 real `NetClient`s over loopback ENet on map `tokyo`: the whole join flow above incl. the scoreboard and the return to the lobby | 19 checks pass |
| `tests/join_ui_test.tscn` | client side, no server: `JoinFlow` steps, picker rows, map picker / mode picker driven with keyboard and pad events, `ScoreboardModel` sorting / highlight / 8-row truncation, `ScoreboardHud` personal best, handling-mode save, per-mode venue records | 11 cases pass |
| `tests/net_client_smoke_test.gd` | no server: `LanBrowser` UI lists an injected beacon and ignores a non-LAN one, `NetWorldView` spawns/removes proxies, `RiderRig` attaches to a remote bike and adopts a replicated trick, `VfxDirector` pool targets the nearest remote bike (forced on in headless) | 7 cases pass |
| `tests/net_remote_visual_test.tscn` (+ `net_remote_visual_shots.sh` for the rendered run) | a fake `NetClient` feeding `NetWorldView`: eight remote riders get real roster bikes; the `look` block paints / fits bars and pegs; a hostile `look` (wrong types, unknown ids, bad colours) is ignored; rider mounts; name tags and the `hud_name_tags` switch; air trick pose; `BF_RAGDOLL` → bail and recover; crash; no ragdoll and no bone posing far away; loadout swap; spec size bound; box fallback. Rendered: screenshots + the frame cost of §7.3 | 12 cases pass |
| `tests/net_integration.sh` | real server + 4–5 real clients over loopback: handshake, version reject, interest/radar, interpolation error, NPC bubble/hibernation, in-process and agent modes, beacon, graceful shutdown, bandwidth; plus a real non-LAN source address if the machine has one, and `bind_ip=auto` on this multi-homed machine (LAN address answers; loopback and the Tailscale address do not) | 39 checks pass |
| `tests/net_netns_test.sh` | two network namespaces over veth plus a Tailscale-like link (`tailscale0`, 100.x addresses): directed-broadcast discovery, LAN filter against real public and CGNAT source addresses, `lan-detect.sh`, generated and static nftables rules, own-table and uninstall, unrelated UDP traffic unaffected | 36 checks pass |
| `tests/net_integration.sh bench` | 8 players + 120 NPCs measurements (§11) | |
| `tests/oran_sim_test.gd`, `tests/oran_net_loopback.sh`, `tests/oran_play_test.tscn` | Oran Park: bundle + `WorldSim` headless (safehouses, graph, budgets); real server + two riders 6 chunks apart, each shown only its own bubble's NPCs, `world_collision_ready`; single-player streaming + living world | 5 / 14 / 13 pass |
| `tests/server_pack_test.sh` | builds the pack as `deploy.sh` does and lists it (sim bundles, bike roster, stunt catalog, net / server / sim code inside; map data, tests, client UI outside; 25 MiB); `server-sync.sh push` to a local folder (only the 18.8 MiB subset, manifest, `check` in sync, a deleted / damaged / changed file each detected, stale file removed); boots **the pack** on loopback with `map_select=first_player`: `tokyo` and `oran_park` offered, a real client selects each, rails and collision read from `map_data/` beside the pack, no script errors | 59 checks pass |

Not covered by any test: real ARM64 hardware, real Wi-Fi loss/jitter, more
than one physical machine, the systemd unit as a system service, ufw rules.
