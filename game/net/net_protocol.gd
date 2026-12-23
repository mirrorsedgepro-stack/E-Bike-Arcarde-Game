class_name NetProtocol
extends RefCounted
## Wire constants of the LAN multiplayer protocol. The authoritative
## description (byte offsets, quantisation, rates) is docs/NETWORK.md; this
## file and net_codec.gd are its implementation. Bump PROTOCOL_VERSION on any
## layout change: peers with a different version are rejected at the handshake.

const PROTOCOL_VERSION := 5            ## 5: Spot Builder pieces (SPOT_PIECE_ADD / _REMOVE / SPOT_PIECES / _GONE / _REFUSED). 4: validated combo summaries, player id + bike tier + level + title in HELLO, PLAYER_INFO, PROGRESSION, 60-byte bike body (rider controls). 3: named-spot rail records. 2: map id + lobby / map selection, handling modes, session scoreboard, HEAT pursuit view
const HELLO_MAGIC := 0x314B4245          ## "EBK1" little-endian
const DEFAULT_PORT := 42421              ## game, UDP (ENet)
const DISCOVERY_PORT := 42420            ## beacon, UDP broadcast

# --- ENet channels (Godot transfer_channel numbers; 0 = engine default) ------
const CHANNEL_COUNT := 4
const CH_STATE := 1    ## unreliable-sequenced: bike snapshots, pings, radar
const CH_NPC := 2      ## unreliable-sequenced: NPC batches
const CH_EVENT := 3    ## reliable-ordered: handshake, heat, gates, leaderboards
const CH_BULK := 4     ## reliable-ordered: roster/loadout specs, chat (may fragment)

const MODE_STATE := MultiplayerPeer.TRANSFER_MODE_UNRELIABLE_ORDERED
const MODE_RELIABLE := MultiplayerPeer.TRANSFER_MODE_RELIABLE

# --- message types (byte 1 of every packet; byte 0 = PROTOCOL_VERSION) -------
const MSG_HELLO := 0x01          # C>S  CH_EVENT
const MSG_WELCOME := 0x02        # S>C  CH_EVENT
const MSG_REJECT := 0x03         # S>C  CH_EVENT, then disconnect
const MSG_PING := 0x04           # C>S  CH_STATE
const MSG_PONG := 0x05           # S>C  CH_STATE
const MSG_PLAYER_JOIN := 0x06    # S>C  CH_EVENT
const MSG_PLAYER_LEAVE := 0x07   # S>C  CH_EVENT
const MSG_LOADOUT := 0x08        # C>S  CH_BULK
const MSG_PLAYER_LOADOUT := 0x09 # S>C  CH_BULK
const MSG_COMBO_BANKED := 0x0A   # C>S  CH_EVENT
const MSG_LEADERBOARD := 0x0B    # S>C  CH_EVENT
const MSG_HEAT := 0x0C           # S>C  CH_EVENT
const MSG_GATE_CROSS := 0x0D     # C>S  CH_EVENT
const MSG_RACE_EVENT := 0x0E     # S>C  CH_EVENT
const MSG_WORLD_STATE := 0x0F    # S>C  CH_EVENT
const MSG_CHAT := 0x10           # C>S and S>C  CH_BULK
const MSG_NOTICE := 0x11         # S>C  CH_EVENT (shutdown, kick, info)
const MSG_ENT_LEAVE := 0x12      # S>C  CH_EVENT (entities left your interest set)
const MSG_MAP_SELECT := 0x13     # C>S  CH_EVENT (the designated picker chooses the map while the server is in lobby)
const MSG_MAP_CHANGED := 0x14    # S>C  CH_EVENT (lobby / loaded, map id, who picks or picked)
const MSG_PLAYER_MODE := 0x15    # C>S and S>C  CH_EVENT (handling mode: realistic / arcade)
const MSG_SCOREBOARD := 0x16     # S>C  CH_EVENT (best banked combo of every player this map session)
const MSG_SPOT_RESULT := 0x17    # C>S  CH_EVENT (one finished grind on a named rail spot)
const MSG_SPOT_RECORDS := 0x18   # S>C  CH_BULK (rail spot records: one on change, the whole table in pages on join / map load)
const MSG_PLAYER_INFO := 0x19    # C>S and S>C  CH_EVENT (name-tag data: rider level, active title)
const MSG_PROGRESSION := 0x1A    # S>C  CH_BULK (the server's own progression ledger of this player id)
const MSG_SPOT_PIECE_ADD := 0x1B     # C>S  CH_EVENT (Spot Builder: place one piece)
const MSG_SPOT_PIECE_REMOVE := 0x1C  # C>S  CH_EVENT (Spot Builder: take one of your pieces away)
const MSG_SPOT_PIECES := 0x1D        # S>C  CH_BULK (placed pieces: one on change, the whole map in pages on join / map load)
const MSG_SPOT_PIECE_GONE := 0x1E    # S>C  CH_EVENT (pieces removed)
const MSG_SPOT_PIECE_REFUSED := 0x1F # S>C  CH_EVENT (why the last SPOT_PIECE_ADD / _REMOVE of this client was not done)
const MSG_BIKE_STATE := 0x20     # C>S  CH_STATE
const MSG_BIKE_BATCH := 0x21     # S>C  CH_STATE
const MSG_NPC_BATCH := 0x22      # S>C  CH_NPC, and agent C>S  CH_NPC
const MSG_RADAR := 0x23          # S>C  CH_STATE, 1 Hz
const MSG_AGENT_CHUNKS := 0x30   # S>agent  CH_EVENT
const MSG_NPC_DESPAWN := 0x31    # agent>S  CH_EVENT

# --- roles (HELLO) -----------------------------------------------------------
const ROLE_PLAYER := 0
const ROLE_AGENT := 1            ## headless NPC worker process (loopback only by default)
const ROLE_SPECTATOR := 2        ## reserved

# --- reject / leave reasons --------------------------------------------------
const REJECT_PROTOCOL := 1
const REJECT_GAME_VERSION := 2
const REJECT_FULL := 3
const REJECT_BAD_HELLO := 4
const REJECT_NOT_LAN := 5
const REJECT_AGENT_NOT_LOCAL := 6
const REJECT_TIMEOUT := 7
const REJECT_KICKED := 8
const REJECT_SHUTDOWN := 9

# --- HEAT outcome (sent once, with the message that takes heat to 0) ----------
const HEAT_OUTCOME_NONE := 0
const HEAT_OUTCOME_ESCAPED := 1
const HEAT_OUTCOME_BUSTED := 2
const HEAT_OUTCOME_CLEARED := 3          ## heat removed without a verdict (debug command, stand-down)
const HEAT_OUTCOME_NAMES: PackedStringArray = ["", "escaped", "busted", "cleared"]

# --- map state (WELCOME, MAP_CHANGED) -----------------------------------------
const MAP_LOBBY := 0             ## no map loaded: the picker chooses one
const MAP_LOADED := 1

# --- handling modes (HELLO, roster, PLAYER_MODE, SCOREBOARD) -------------------
const MODE_REALISTIC := 0
const MODE_ARCADE := 1
const MODE_COUNT := 2
const MODE_NAMES: PackedStringArray = ["realistic", "arcade"]

const NOTICE_INFO := 0
const NOTICE_SHUTDOWN := 1
const NOTICE_KICK := 2

# --- race events -------------------------------------------------------------
const RACE_START := 0
const RACE_SECTOR := 1
const RACE_LAP := 2
const RACE_INVALID := 3

# --- sizes and limits (validated on receive; never trust a length field) -----
const HEADER_SIZE := 2
const BIKE_BODY_SIZE := 60                ## 53 (protocol 1-3) + 7 rider-control bytes (protocol 4)
const BIKE_IK_SIZE := 36                 ## optional raw IK block: 6 targets x 3 x i16
const BIKE_IK_TARGETS := 6               ## hand L, hand R, foot L, foot R, pelvis, head
const BIKE_STATE_HEADER := 8             ## ver, type, seq u16, time u32
const BIKE_STATE_SIZE := BIKE_STATE_HEADER + BIKE_BODY_SIZE          # 68
const BATCH_HEADER := 9                  ## ver, type, seq u16, time u32, count u8
const BIKE_RECORD_PREFIX := 4            ## entity id u16, age i16
const BIKE_RECORD_SIZE := BIKE_RECORD_PREFIX + BIKE_BODY_SIZE        # 64
const NPC_RECORD_SIZE := 19
const RADAR_RECORD_SIZE := 9
const MAX_PAYLOAD := 1200                ## unreliable packets stay under this (no IP fragmentation)
const MAX_BIKES_PER_BATCH := 18           ## 9 + 18 x 64 = 1161 <= MAX_PAYLOAD
const MAX_NPCS_PER_BATCH := 62           ## (MAX_PAYLOAD - BATCH_HEADER) / NPC_RECORD_SIZE
const MAX_RADAR_PER_PACKET := 64
const MAX_NAME_BYTES := 24
const MAX_BIKE_ID_BYTES := 32
const MAX_VERSION_BYTES := 16
const MAX_SERVER_NAME_BYTES := 32
const MAX_CHAT_BYTES := 200
const MAX_SPEC_BYTES := 8192
const MAX_REASON_BYTES := 96
const MAX_MAP_ID_BYTES := 32
const MAX_MAPS := 16                     ## map list in WELCOME
const MAX_RELIABLE_PACKET := 12288       ## hard cap on any received packet
const MAX_PLAYERS_HARD := 32
const MAX_LEADERBOARD_ENTRIES := 10
const MAX_SPOT_ID_BYTES := 40            ## rail spot id: 1..40 of [a-z0-9_]
const MAX_SPOT_RECORDS_PER_PACKET := 11  ## 4 + 11 x 100 = 1104 bytes worst case: one page never fragments
const MAX_SPOT_DISTANCE_CM := 1_000_000  ## 10 km: far above any rail, keeps values exact in a float
const SPOT_FULL_BEGIN := 1 << 0          ## SPOT_RECORDS flags: first page of a whole table (forget what you had)
const SPOT_FULL_END := 1 << 1            ## last page of a whole table

# --- Spot Builder pieces (protocol 5, docs/NETWORK.md 12f) --------------------
## The pieces a client may place, by wire index. Same ids and order as
## SpotCatalog.PIECES (tests/net_spot_pieces_test.gd checks that); an index
## outside the list is refused by the decoder.
const SPOT_PIECE_IDS: Array[StringName] = [&"kicker_s", &"kicker_m", &"kicker_l", &"quarter_pipe", &"landing",
	&"box_ledge", &"rail_flat", &"rail_down", &"rail_kinked"]
const SPOT_PIECE_RECORD_SIZE := 27       ## piece id u32, owner u16, type u8, x y z i32 (cm), quaternion 4 x i16
const MAX_SPOT_PIECES_PER_PACKET := 40   ## 6 + 40 x 27 = 1086 bytes: one page never fragments
const MAX_SPOT_PIECE_GONE := 64          ## ids per SPOT_PIECE_GONE
const SPOT_PIECE_MAX_Y_M := 4000.0       ## |height| a piece may have
const SPOT_PIECE_RANGE_M := 160.0        ## how far from the placing rider (the builder's aim ray is 150 m)
const SPOT_PIECE_CLEAR_M := 4.5          ## no piece this close to any rider (horizontal; the largest footprint radius is 3.6 m)
const SPOT_PIECE_MIN_UP := 0.5           ## the piece's up axis must point up at least this much (ground, not walls or ceilings)
const SPOT_PIECE_MIN_GAP_M := 0.25       ## two pieces never share a spot
const SPOT_PIECE_HARD_PER_PLAYER := 64   ## upper bounds of the server options
const SPOT_PIECE_HARD_PER_MAP := 255
enum { SPR_OK, SPR_DISABLED, SPR_NO_MAP, SPR_NO_STATE, SPR_BOUNDS, SPR_RANGE, SPR_TILT, SPR_PLAYER_CAP, SPR_MAP_CAP,
	SPR_TOO_CLOSE, SPR_OVERLAP, SPR_RATE, SPR_NOT_OWNER, SPR_UNKNOWN, SPR_COUNT }
const SPR_NAMES: PackedStringArray = ["ok", "disabled", "no_map", "no_state", "bounds", "range", "tilt", "player_cap",
	"map_cap", "too_close", "overlap", "rate", "not_owner", "unknown_piece"]


## What the player is told when the server refuses a piece.
static func spot_piece_refusal_text(reason: int) -> String:
	match reason:
		SPR_DISABLED: return "This server does not allow the Spot Builder"
		SPR_NO_MAP: return "The server has not loaded a map yet"
		SPR_NO_STATE: return "Ride a moment first: the server does not know where you are"
		SPR_BOUNDS: return "Outside the map"
		SPR_RANGE: return "Too far from your bike"
		SPR_TILT: return "Too steep here"
		SPR_PLAYER_CAP: return "You have placed your share of pieces on this server"
		SPR_MAP_CAP: return "This map is full of pieces"
		SPR_TOO_CLOSE: return "Too close to a rider"
		SPR_OVERLAP: return "There is already a piece here"
		SPR_RATE: return "Slow down: one piece a second"
		SPR_NOT_OWNER: return "Only the rider who placed it can remove it"
		SPR_UNKNOWN: return "That piece is already gone"
	return "The server refused the piece"
const PLAYER_UID_BYTES := 16             ## client-generated random player id (HELLO); all zero = anonymous, nothing persisted
const MAX_COMBO_STUNTS := 96             ## stunt ids in one COMBO_BANKED (= ComboBankValidator.max_stunts)
const MAX_LEVEL := 50                    ## rider level shown on name tags (0 = unknown)
const MAX_BIKE_TIER := 4                 ## garage tier 1..4 (0 = unknown)
const MASTERY_TRACKS := 4                ## PROGRESSION: street_balance, mx_air, freestyle_leg, rail_spot

# --- entity ids (u16) --------------------------------------------------------
const ID_NONE := 0
const ID_PLAYER_FIRST := 1               ## players and agent peers: 1..255
const ID_PLAYER_LAST := 255
const ID_NPC_FIRST := 256                ## 256 + chunk_index * NPC_SLOTS_PER_CHUNK + slot
const NPC_SLOTS_PER_CHUNK := 32
const ID_NPC_LAST := ID_NPC_FIRST + 256 * NPC_SLOTS_PER_CHUNK - 1    # 8447

# --- world grid (docs/ARCHITECTURE.md 6.1) -----------------------------------
const GRID := 16
const CHUNK_SIZE := 1000.0
const WORLD_MIN := -8000.0               ## global x/z of chunk (0,0)'s corner
const WORLD_MAX := 8000.0
const HEIGHT_MIN := -100.0               ## encodable y range: -100 .. +555.35 m
const HEIGHT_MAX := 555.35

# --- bike snapshot flag bits (u16 `flags`) -----------------------------------
const BF_FRONT_GROUNDED := 1 << 0
const BF_REAR_GROUNDED := 1 << 1
const BF_AIRBORNE := 1 << 2
const BF_TAIL_CONTACT := 1 << 3
const BF_CRASHED := 1 << 4
const BF_FRONT_LOCKED := 1 << 5
const BF_REAR_LOCKED := 1 << 6
const BF_FRONT_BOTTOMED := 1 << 7
const BF_REAR_BOTTOMED := 1 << 8
const BF_SIREN := 1 << 9
const BF_LIGHTS := 1 << 10               ## headlight, or police light bar
const BF_DERATE := 1 << 11               ## thermal_derate < 1
const BF_OVERHEAT := 1 << 12             ## motor_temp_norm > 0.9
const BF_BRAKING := 1 << 13
const BF_RAGDOLL := 1 << 14
const BF_TELEPORT := 1 << 15             ## discontinuity: do not interpolate across
## When the client raises BF_TELEPORT by itself (NetBikeSource.is_reposition):
## metres off the ballistic path, and m/s of velocity change, in one send step.
## Both must stay below what the server tolerates unflagged (server_config.gd
## `teleport_slack_m` 6 m, `max_accel` 400 m/s^2 x 50 ms = 20 m/s); the server
## never applies a `teleport_slack_m` below 2 x this slack.
const TELEPORT_FLAG_SLACK_M := 1.0
const TELEPORT_FLAG_DV := 15.0

# --- NPC types and flag bits -------------------------------------------------
const NPC_CAR := 0
const NPC_VAN := 1
const NPC_BUS := 2
const NPC_PEDESTRIAN := 3
const NPC_POLICE_CAR := 4
const NPC_POLICE_HWP := 5
const NPC_POLICE_BIKE := 6
const NPC_POLICE_HELI := 7
const NPC_ROADBLOCK := 8
const NPC_TYPE_COUNT := 9
const NPC_TYPE_MASK := 0x1F

const NF_LIGHTS := 1 << 0                ## headlights / police light bar
const NF_SIREN := 1 << 1
const NF_BRAKE := 1 << 2
const NF_INDICATOR_L := 1 << 3
const NF_INDICATOR_R := 1 << 4
const NF_HORN := 1 << 5
const NF_SPOTLIGHT := 1 << 6             ## helicopter searchlight on
const NF_TELEPORT := 1 << 7

const TRICK_IDS: Array[StringName] = [
	&"", &"one_footer", &"no_footer", &"can_can", &"nac_nac", &"heel_clicker",
	&"superman", &"seat_grab",
]
const TRICK_UNKNOWN := 255

## Wire ids of the stunts a COMBO_BANKED may list (index = u8 on the wire).
## APPEND ONLY: the order is the protocol. Catalog ids (data/stunts), the
## support stunts and the three bonus ids of ComboBankValidator.BONUS_IDS.
## tests/net_codec_test.gd fails when the catalog has an id that is not here.
const STUNT_IDS: Array[StringName] = [
	&"wheelie", &"manual", &"one_footer", &"grind_5050", &"stoppie", &"no_footer", &"leg_out_drift",
	&"grind_feeble", &"twelve_oclock", &"nac_nac", &"whip", &"rail_transfer", &"scrub", &"superman",
	&"spin_360", &"backflip", &"frontflip", &"combo_finisher", &"air", &"spin", &"drift", &"burnout",
	&"near_miss", &"time_trial", &"pursuit_escape",
]
const STUNT_UNKNOWN := 255

## Allow-list of title ids a client may show next to its name (index = u8 on
## the wire, 0 = no title). APPEND ONLY. The badge text is looked up locally
## from the id; no title text ever crosses the wire.
const TITLE_IDS: Array[StringName] = [&"", &"wheelie_king", &"scrub_pro", &"rail_shredder", &"thylacine_master"]
const TITLE_TEXT: PackedStringArray = ["", "[WHEELIE KING]", "[SCRUB PRO]", "[RAIL SHREDDER]", "[THYLACINE MASTER]"]

## Grind stance on the wire (bike body byte 59, bits 1-2).
const GRIND_STANCES: Array[StringName] = [&"", &"fifty_fifty", &"feeble", &"smith"]
# Bike body byte 59 (protocol 4).
const RB_GRINDING := 1 << 0
const RB_GRIND_STANCE_SHIFT := 1         ## 2 bits: GRIND_STANCES index
const RB_GRIND_LEFT := 1 << 3            ## rail on the rider's left
const RB_STANCE_SHIFT := 4               ## 3 bits: STANCE_IDS index (wheelie stance being shown)
const RB_STANCE_MIRROR := 1 << 7         ## left-hand variant of the stance
# Bike body byte 57 (protocol 4): crouch (2 bits) << 6 | flags | kit (4 bits).
const RC_STUNTING := 1 << 5              ## the client's stunt detector is busy (police: HeatSystem `stunting`)
const RC_COVERED := 1 << 4               ## roof / bridge above the rider (police helicopter: `covered`)
## Wheelie stances on the wire (StanceLibrary.WHEELIE_IDS; index 0 = none). APPEND ONLY, at most 8.
const STANCE_IDS: Array[StringName] = [&"", &"foot_drag", &"knee_knock", &"knee_to_knee_hop", &"side_saddle", &"seat_stander"]


static func trick_to_id(trick: StringName) -> int:
	var i := TRICK_IDS.find(trick)
	return i if i >= 0 else TRICK_UNKNOWN


static func trick_from_id(id: int) -> StringName:
	return TRICK_IDS[id] if id >= 0 and id < TRICK_IDS.size() else &""


static func stunt_to_id(stunt: StringName) -> int:
	var i := STUNT_IDS.find(stunt)
	return i if i >= 0 else STUNT_UNKNOWN


static func stunt_from_id(id: int) -> StringName:
	return STUNT_IDS[id] if id >= 0 and id < STUNT_IDS.size() else &""


## Wire index of a title id; 0 (no title) for anything not on the allow-list.
static func title_to_index(title: StringName) -> int:
	var i := TITLE_IDS.find(title)
	return i if i > 0 else 0


static func title_text(index: int) -> String:
	return TITLE_TEXT[index] if index > 0 and index < TITLE_TEXT.size() else ""


static func game_version() -> String:
	var v := str(ProjectSettings.get_setting("application/config/version", ""))
	return v if not v.is_empty() else "0.3.0-dev"


## Chunk index 0..255 (cz * 16 + cx) of a global x/z, clamped to the world.
static func chunk_index_of(gx: float, gz: float) -> int:
	var cx := clampi(int(floor((gx - WORLD_MIN) / CHUNK_SIZE)), 0, GRID - 1)
	var cz := clampi(int(floor((gz - WORLD_MIN) / CHUNK_SIZE)), 0, GRID - 1)
	return cz * GRID + cx


static func is_player_id(id: int) -> bool:
	return id >= ID_PLAYER_FIRST and id <= ID_PLAYER_LAST


static func is_npc_id(id: int) -> bool:
	return id >= ID_NPC_FIRST and id <= ID_NPC_LAST


static func reject_text(reason: int) -> String:
	match reason:
		REJECT_PROTOCOL: return "protocol version mismatch"
		REJECT_GAME_VERSION: return "game version mismatch"
		REJECT_FULL: return "server full"
		REJECT_BAD_HELLO: return "malformed handshake"
		REJECT_NOT_LAN: return "address is not on the local network"
		REJECT_AGENT_NOT_LOCAL: return "agent clients must connect from loopback"
		REJECT_TIMEOUT: return "handshake timeout"
		REJECT_KICKED: return "kicked"
		REJECT_SHUTDOWN: return "server shutting down"
	return "rejected (%d)" % reason
