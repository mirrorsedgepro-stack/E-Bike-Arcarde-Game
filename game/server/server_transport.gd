class_name ServerTransport
extends RefCounted
## ENet socket layer of the dedicated server: an ENetMultiplayerPeer under a
## private SceneMultiplayer, used purely as a packet pipe (send_bytes /
## peer_packet). server_relay is off: clients can only ever talk to the
## server, never to each other, and never learn each other's addresses.

signal peer_connected(peer_id: int, address: String)
signal peer_disconnected(peer_id: int)
signal packet(peer_id: int, data: PackedByteArray)

var enet: ENetMultiplayerPeer
var mp: SceneMultiplayer
var wire_sent := 0                 ## ENet bytes (incl. ENet framing, excl. UDP/IP), cumulative
var wire_received := 0
var wire_packets_sent := 0
var wire_packets_received := 0


## `bind_ip`: "*" for all interfaces or one local address (set_bind_ip).
func start(port: int, bind_ip: String, max_clients: int, root: NodePath) -> Error:
	enet = ENetMultiplayerPeer.new()
	if not bind_ip.is_empty() and bind_ip != "*":
		enet.set_bind_ip(bind_ip)
	var err := enet.create_server(port, max_clients, NetProtocol.CHANNEL_COUNT)
	if err != OK:
		enet = null
		return err
	mp = SceneMultiplayer.new()
	mp.root_path = root
	mp.server_relay = false
	mp.allow_object_decoding = false
	mp.multiplayer_peer = enet
	mp.peer_connected.connect(_on_connected)
	mp.peer_disconnected.connect(func(id: int) -> void: peer_disconnected.emit(id))
	mp.peer_packet.connect(func(id: int, data: PackedByteArray) -> void: packet.emit(id, data))
	return OK


func _on_connected(id: int) -> void:
	var pp := enet.get_peer(id)
	var addr := pp.get_remote_address() if pp != null else ""
	peer_connected.emit(id, addr)


func poll() -> void:
	if mp != null:
		mp.poll()


func send(peer_id: int, data: PackedByteArray, channel: int, reliable: bool) -> void:
	if mp == null:
		return
	# A peer that dropped during this poll may still have a session for a
	# moment (several disconnects in one poll): never send to it.
	var pp := enet.get_peer(peer_id)
	if pp == null or pp.get_state() != ENetPacketPeer.STATE_CONNECTED:
		return
	mp.send_bytes(data, peer_id, NetProtocol.MODE_RELIABLE if reliable else NetProtocol.MODE_STATE, channel)


## immediately = true: reset the peer at once, nothing more is sent to it
## (non-LAN addresses). false: flush queued reliable packets (the REJECT /
## kick notice), then disconnect.
func disconnect_peer(peer_id: int, immediately: bool) -> void:
	if enet == null:
		return
	var pp := enet.get_peer(peer_id)
	if pp == null:
		return
	if immediately:
		enet.disconnect_peer(peer_id, true)
	else:
		pp.peer_disconnect_later()


func update_stats() -> void:
	if enet == null or enet.host == null:
		return
	wire_sent += int(enet.host.pop_statistic(ENetConnection.HOST_TOTAL_SENT_DATA))
	wire_received += int(enet.host.pop_statistic(ENetConnection.HOST_TOTAL_RECEIVED_DATA))
	wire_packets_sent += int(enet.host.pop_statistic(ENetConnection.HOST_TOTAL_SENT_PACKETS))
	wire_packets_received += int(enet.host.pop_statistic(ENetConnection.HOST_TOTAL_RECEIVED_PACKETS))


func close() -> void:
	if mp != null:
		mp.multiplayer_peer = null
		mp = null
	if enet != null:
		enet.close()
		enet = null
