class_name LanDiscovery
extends RefCounted
## Zero-config LAN discovery: beacon codec, server broadcaster, client listener.
##
## The server sends a ~40-70 byte UDP datagram to port 42420 every 1-2 s, to
## the directed broadcast address of every LAN interface (falling back to
## 255.255.255.255) and to 127.0.0.1. Clients bind 42420 and list what they
## hear. A client may answer a beacon with a PROBE to its source port; the
## server echoes a PROBE_REPLY, which gives the browser a ping figure.
##
## Datagram (little-endian):
##   0  u32 magic "EBKD"      4  u8 protocol version     5  u8 kind
##   6  u16 game port         8  u8 players              9  u8 max players
##   10 u8 flags (bit0 full)  11 u8 weather              12 u16 time of day (minutes)
##   14 u32 nonce (probe echo / server instance id)
##   10 u8 flags: bit1 = lobby (no map loaded, the first player chooses)
##   18 str8 game version (<= 16 bytes)   then str8 server name (<= 32 bytes)
##   then str8 map id (<= 32 bytes; "" = lobby or no map). At most 102 bytes.
## Nothing in a beacon is trusted: it only fills a list the user picks from.

const MAGIC := 0x444B4245          ## "EBKD"
const KIND_BEACON := 0
const KIND_PROBE := 1
const KIND_PROBE_REPLY := 2
const MIN_SIZE := 20
const MAX_SIZE := 128
const FLAG_FULL := 1
const FLAG_LOBBY := 2

const SKIP_IFACE_PREFIXES: Array[String] = ["lo", "docker", "veth", "br-", "virbr", "tailscale", "wg", "tun", "tap", "zt",
		"pterodactyl", "cni", "flannel", "podman", "lxc", "lxd", "vnet", "cali", "kube"]


static func encode(kind: int, game_port: int, players: int, max_players: int, weather: int,
		time_of_day_s: float, nonce: int, game_version: String, name: String, map_id: String = "",
		lobby: bool = false) -> PackedByteArray:
	var w := StreamPeerBuffer.new()
	w.big_endian = false
	w.put_u32(MAGIC)
	w.put_u8(NetProtocol.PROTOCOL_VERSION)
	w.put_u8(kind)
	w.put_u16(game_port)
	w.put_u8(clampi(players, 0, 255))
	w.put_u8(clampi(max_players, 0, 255))
	w.put_u8((FLAG_FULL if players >= max_players else 0) | (FLAG_LOBBY if lobby else 0))
	w.put_u8(weather & 0xFF)
	w.put_u16(clampi(int(time_of_day_s / 60.0), 0, 1439))
	w.put_u32(nonce & 0xFFFFFFFF)
	var v := NetMessages.clamp_utf8(game_version, NetProtocol.MAX_VERSION_BYTES)
	w.put_u8(v.size())
	w.put_data(v)
	var n := NetMessages.clamp_utf8(name, NetProtocol.MAX_SERVER_NAME_BYTES)
	w.put_u8(n.size())
	w.put_data(n)
	var m := NetMessages.clamp_utf8(map_id, NetProtocol.MAX_MAP_ID_BYTES)
	w.put_u8(m.size())
	w.put_data(m)
	return w.data_array


## {} when malformed, oversized, wrong magic, or with trailing bytes.
static func decode(buf: PackedByteArray) -> Dictionary:
	if buf.size() < MIN_SIZE or buf.size() > MAX_SIZE:
		return {}
	var r := NetReader.new(buf, 0)
	if r.u32() != MAGIC:
		return {}
	var d := {
		"proto": r.u8(), "kind": r.u8(), "port": r.u16(), "players": r.u8(), "max_players": r.u8(),
		"flags": r.u8(), "weather": r.u8(), "time_min": r.u16(), "nonce": r.u32(),
		"game_version": NetReader.sanitize(r.str8(NetProtocol.MAX_VERSION_BYTES), NetProtocol.MAX_VERSION_BYTES),
		"name": NetReader.sanitize(r.str8(NetProtocol.MAX_SERVER_NAME_BYTES), NetProtocol.MAX_SERVER_NAME_BYTES),
		"map": NetReader.sanitize(r.str8(NetProtocol.MAX_MAP_ID_BYTES), NetProtocol.MAX_MAP_ID_BYTES),
	}
	if not r.ok or not r.at_end() or d.kind > KIND_PROBE_REPLY or d.time_min > 1439 or d.port == 0 and d.kind != KIND_PROBE:
		return {}
	return d


## Directed broadcast addresses of the machine's LAN interfaces.
## Godot does not expose netmasks, so on Linux they come from /proc/net/route
## (on-link routes: gateway 0). Returns [] when nothing usable is found; the
## caller then falls back to 255.255.255.255.
static func directed_broadcasts(route_table: String = "") -> PackedStringArray:
	var out := PackedStringArray()
	for n: Dictionary in lan_networks(route_table):
		if not out.has(n.broadcast):
			out.append(n.broadcast)
	return out


## On-link IPv4 networks that count as "the LAN", from the kernel routing
## table (/proc/net/route, or `route_table` in the same format for tests).
## Each entry: { iface, network, prefix, cidr, broadcast }.
## Left out: loopback, container / VPN interfaces by name (docker0, veth*,
## br-*, tailscale0, wg*, tun*, zt*: docker's 172.17.0.0/16 is RFC 1918 but
## is not the LAN), routed destinations, host routes, point-to-point links,
## and anything whose broadcast address is not private (100.64.0.0/10 ...).
## The broadcast address comes from the real netmask: 192.168.4.0/22 gives
## 192.168.7.255, not 192.168.4.255.
static func lan_networks(route_table: String = "", only_iface: String = "") -> Array:
	var out: Array = []
	var default_iface := ""
	var text := route_table
	if text.is_empty() and FileAccess.file_exists("/proc/net/route"):
		var f := FileAccess.open("/proc/net/route", FileAccess.READ)
		if f != null:
			# procfs files report length 0: read line by line.
			while not f.eof_reached():
				text += f.get_line() + "\n"
	for line: String in text.split("\n", false):
		var c := line.split("\t", false)
		if c.size() < 8 or c[0] == "Iface":
			continue
		var iface := c[0].strip_edges()
		if c[1].is_valid_hex_number() and c[7].is_valid_hex_number() and c[1].hex_to_int() == 0 \
				and c[7].hex_to_int() == 0 and default_iface.is_empty():
			default_iface = iface      # first default route = lowest metric (kernel order)
		if not only_iface.is_empty() and iface != only_iface:
			continue
		var skip := false
		for p: String in SKIP_IFACE_PREFIXES:
			if iface.begins_with(p):
				skip = true
		if skip or not c[1].is_valid_hex_number() or not c[7].is_valid_hex_number():
			continue
		if c[2].hex_to_int() != 0:
			continue                       # routed, not on-link
		var dest := _swap32(c[1].hex_to_int())
		var mask := _swap32(c[7].hex_to_int())
		if mask == 0 or mask == 0xFFFFFFFF or mask == 0xFFFFFFFE:
			continue                       # default / host route / point-to-point: no broadcast
		var prefix := 0
		while prefix < 32 and (mask & (1 << (31 - prefix))) != 0:
			prefix += 1
		var net := dest & mask
		var bc := LanFilter.ipv4_to_string(net | (~mask & 0xFFFFFFFF))
		if not LanFilter.is_allowed(bc) or not LanFilter.is_allowed(LanFilter.ipv4_to_string(net)):
			continue
		var cidr := "%s/%d" % [LanFilter.ipv4_to_string(net), prefix]
		var dup := false
		for e: Dictionary in out:
			if e.cidr == cidr:
				dup = true
		if not dup:
			out.append({"iface": iface, "network": LanFilter.ipv4_to_string(net), "prefix": prefix,
					"cidr": cidr, "broadcast": bc, "_net": net, "_mask": mask})
	# The interface that carries the default route is "the" LAN: put it first.
	if not default_iface.is_empty():
		var first: Array = []
		var rest: Array = []
		for e: Dictionary in out:
			if e.iface == default_iface:
				first.append(e)
			else:
				rest.append(e)
		out = first + rest
	return out


## The one network the server treats as its LAN: on `iface` when given
## (lan_interface=<name>), else the default-route interface, else the first
## candidate. {} when there is none.
static func pick_lan(route_table: String = "", iface: String = "") -> Dictionary:
	var nets := lan_networks(route_table, "" if iface == "auto" else iface)
	return nets[0] if not nets.is_empty() else {}


## Local address inside network `n` (a lan_networks() entry); "" if none.
static func address_in(n: Dictionary, addresses: PackedStringArray = PackedStringArray()) -> String:
	if n.is_empty():
		return ""
	var addrs := addresses if not addresses.is_empty() else IP.get_local_addresses()
	for a: String in addrs:
		var v := LanFilter.parse_ipv4(a)
		if v >= 0 and (v & int(n._mask)) == int(n._net):
			return a
	return ""


## This machine's own address on the first LAN network ("" if none): what the
## server binds to with bind_ip=auto, so it does not listen on VPN / container
## interfaces at all. `addresses` defaults to IP.get_local_addresses().
static func lan_address(route_table: String = "", addresses: PackedStringArray = PackedStringArray()) -> String:
	var addrs := addresses if not addresses.is_empty() else IP.get_local_addresses()
	for n: Dictionary in lan_networks(route_table):
		for a: String in addrs:
			var v := LanFilter.parse_ipv4(a)
			if v >= 0 and (v & int(n._mask)) == int(n._net):
				return a
	return ""


static func _swap32(v: int) -> int:
	return ((v & 0xFF) << 24) | ((v & 0xFF00) << 8) | ((v >> 8) & 0xFF00) | ((v >> 24) & 0xFF)


# =============================================================== Broadcaster ==

class Broadcaster:
	extends RefCounted
	## Server side. Call poll(dt) every tick; update the public fields as the
	## game state changes.

	var port := NetProtocol.DISCOVERY_PORT
	var interval_s := 1.5
	var game_port := NetProtocol.DEFAULT_PORT
	var server_name := "E-Bike LAN Server"
	var game_version := ""
	var players := 0
	var max_players := 8
	var weather := 0
	var time_of_day_s := 43200.0
	var map_id := ""                       ## map the server runs ("" with `lobby` = waiting for a choice)
	var lobby := false
	var targets := PackedStringArray()     ## explicit destinations; empty = auto
	var filter := LanFilter.new()
	var sent := 0
	var probes_answered := 0
	var last_error := OK

	var _udp := PacketPeerUDP.new()
	var _timer := 0.0
	var _resolved := PackedStringArray()
	var _resolve_timer := 0.0
	var _instance := randi()
	var _probe_limit := NetRateLimiter.new(20.0, 40.0)

	func start(bind_ip: String = "*") -> Error:
		_udp.close()
		# Ephemeral source port: 42420 itself stays free for a client on the same machine.
		var err := _udp.bind(0, bind_ip if not bind_ip.is_empty() else "*")
		_udp.set_broadcast_enabled(true)
		_timer = 0.0
		_resolve_timer = 0.0
		return err

	func stop() -> void:
		_udp.close()

	func resolved_targets() -> PackedStringArray:
		return _resolved

	func poll(dt: float) -> void:
		_resolve_timer -= dt
		if _resolve_timer <= 0.0:
			_resolve_timer = 30.0          # interfaces come and go (DHCP, cable)
			_resolve()
		_timer -= dt
		if _timer <= 0.0:
			_timer = interval_s
			var pkt := LanDiscovery.encode(LanDiscovery.KIND_BEACON, game_port, players, max_players,
					weather, time_of_day_s, _instance, game_version, server_name, map_id, lobby)
			for t: String in _resolved:
				_udp.set_dest_address(t, port)
				last_error = _udp.put_packet(pkt)
			sent += 1
		# Answer probes (ping measurement) from LAN addresses only.
		while _udp.get_available_packet_count() > 0:
			var buf := _udp.get_packet()
			var ip := _udp.get_packet_ip()
			var src_port := _udp.get_packet_port()
			if not filter.allows(ip) or not _probe_limit.allow(Time.get_ticks_msec()):
				continue
			var d := LanDiscovery.decode(buf)
			if d.is_empty() or d.kind != LanDiscovery.KIND_PROBE:
				continue
			_udp.set_dest_address(ip, src_port)
			_udp.put_packet(LanDiscovery.encode(LanDiscovery.KIND_PROBE_REPLY, game_port, players,
					max_players, weather, time_of_day_s, d.nonce, game_version, server_name, map_id, lobby))
			probes_answered += 1

	func _resolve() -> void:
		_resolved = PackedStringArray()
		if not targets.is_empty():
			_resolved = targets.duplicate()
			return
		_resolved = LanDiscovery.directed_broadcasts()
		if _resolved.is_empty():
			_resolved.append("255.255.255.255")
		_resolved.append("127.0.0.1")


# ================================================================== Listener ==

class Listener:
	extends RefCounted
	## Client side. Call poll() every frame while the LAN browser is open.

	signal servers_changed

	var port := NetProtocol.DISCOVERY_PORT
	var timeout_ms := 5000
	var probe_interval_ms := 2000
	var filter := LanFilter.new()
	## "ip:port" -> { name, ip, port, players, max_players, weather, time_min,
	##   game_version, proto, compatible, full, ping_ms (-1 unknown), last_seen_ms }
	var servers: Dictionary = {}
	var rejected := 0              ## datagrams dropped (non-LAN source or malformed)
	var received := 0
	var listening := false

	var _udp := PacketPeerUDP.new()
	var _src_port: Dictionary = {}     ## key -> beacon source port (probe destination)
	var _last_probe: Dictionary = {}

	func start() -> Error:
		_udp.close()
		var err := _udp.bind(port, "*")
		listening = err == OK
		return err

	func stop() -> void:
		_udp.close()
		listening = false

	func clear() -> void:
		servers.clear()
		servers_changed.emit()

	func poll() -> void:
		if not listening:
			return
		var now := Time.get_ticks_msec()
		var changed := false
		var budget := 64               # datagrams per poll: a flood cannot stall the frame
		while budget > 0 and _udp.get_available_packet_count() > 0:
			budget -= 1
			var buf := _udp.get_packet()
			var ip := _udp.get_packet_ip()
			var src_port := _udp.get_packet_port()
			if handle_datagram(buf, ip, src_port, now):
				changed = true
		for key: String in servers.keys():
			var s: Dictionary = servers[key]
			if now - int(s.last_seen_ms) > timeout_ms:
				servers.erase(key)
				_src_port.erase(key)
				_last_probe.erase(key)
				changed = true
			elif now - int(_last_probe.get(key, -probe_interval_ms)) >= probe_interval_ms and _src_port.has(key):
				_last_probe[key] = now
				_udp.set_dest_address(s.ip, _src_port[key])
				_udp.put_packet(LanDiscovery.encode(LanDiscovery.KIND_PROBE, 0, 0, 0, 0, 0.0, now, "", ""))
		if changed:
			servers_changed.emit()

	## Processes one datagram (also the unit-test entry point). True when the
	## server list changed.
	func handle_datagram(buf: PackedByteArray, ip: String, src_port: int, now: int) -> bool:
		if not filter.allows(ip):
			rejected += 1
			return false
		var d := LanDiscovery.decode(buf)
		if d.is_empty() or d.kind == LanDiscovery.KIND_PROBE:
			rejected += 1
			return false
		received += 1
		var v4 := LanFilter.extract_ipv4(ip)
		var clean_ip := LanFilter.ipv4_to_string(v4) if v4 >= 0 else ip
		var key := "%s:%d" % [clean_ip, d.port]
		var is_new := not servers.has(key)
		var s: Dictionary = servers.get(key, {"ping_ms": -1})
		var changed: bool = is_new or s.get("players") != d.players or s.get("name") != d.name \
				or s.get("weather") != d.weather or s.get("map") != d.map
		s["name"] = d.name
		s["ip"] = clean_ip
		s["port"] = d.port
		s["players"] = d.players
		s["max_players"] = d.max_players
		s["weather"] = d.weather
		s["time_min"] = d.time_min
		s["game_version"] = d.game_version
		s["proto"] = d.proto
		s["compatible"] = d.proto == NetProtocol.PROTOCOL_VERSION
		s["full"] = (d.flags & LanDiscovery.FLAG_FULL) != 0
		s["map"] = d.map
		s["lobby"] = (d.flags & LanDiscovery.FLAG_LOBBY) != 0
		s["last_seen_ms"] = now
		if d.kind == LanDiscovery.KIND_PROBE_REPLY:
			var rtt: int = (now - int(d.nonce)) & 0xFFFFFFFF
			if rtt < 2000:
				changed = changed or int(s.ping_ms) != rtt
				s["ping_ms"] = rtt
		else:
			_src_port[key] = src_port
		servers[key] = s
		return changed

	## Rows sorted by name then address, for the UI.
	func sorted_servers() -> Array:
		var rows: Array = servers.values()
		rows.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
			return a.name < b.name if a.name != b.name else a.ip < b.ip)
		return rows
