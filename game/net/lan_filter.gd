class_name LanFilter
extends RefCounted
## Strict LAN address filter (pure functions, no sockets).
##
## Default policy - ACCEPT only:
##   10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16   (RFC 1918)
##   127.0.0.0/8, ::1                             (loopback)
##   IPv4-mapped IPv6 (::ffff:a.b.c.d) is unwrapped and judged as the IPv4.
## Default REJECT: everything else, including link-local 169.254.0.0/16 and
## fe80::/10, IPv6 ULA fc00::/7, CGNAT 100.64.0.0/10 (Tailscale), multicast,
## unspecified, global addresses and anything that does not parse strictly.
## Link-local and ULA can be enabled with flags; extra IPv4 CIDRs can be
## listed (e.g. "100.64.0.0/10" to let a tailnet in - then it is no longer LAN-only).
##
## This is a guard rail against misconfiguration (a port forward, a routed
## VPN), NOT authentication: see docs/NETWORK.md "Security model".

enum Kind {
	INVALID, LOOPBACK, PRIVATE_10, PRIVATE_172, PRIVATE_192, LINK_LOCAL,
	CGNAT, UNSPECIFIED, MULTICAST, BROADCAST, PUBLIC,
	LOOPBACK6, LINK_LOCAL6, ULA6, PUBLIC6,
}

const ALLOW_LINK_LOCAL := 1    ## 169.254.0.0/16 and fe80::/10
const ALLOW_ULA := 2           ## fc00::/7
const POLICY_DEFAULT := 0

var flags := POLICY_DEFAULT
## Extra allowed IPv4 networks as [network_u32, mask_u32] pairs.
var _extra: Array[PackedInt64Array] = []
var _lan: Array[PackedInt64Array] = []


## Adds an IPv4 CIDR ("a.b.c.d/n") to this filter's allow-list. False = malformed.
func add_allowed_cidr(cidr: String) -> bool:
	var parts := cidr.split("/")
	if parts.size() != 2 or not parts[1].is_valid_int():
		return false
	var bits := parts[1].to_int()
	var ip := parse_ipv4(parts[0])
	if ip < 0 or bits < 0 or bits > 32 or parts[1].length() > 2:
		return false
	var mask := 0 if bits == 0 else (0xFFFFFFFF << (32 - bits)) & 0xFFFFFFFF
	_extra.append(PackedInt64Array([ip & mask, mask]))
	return true


## Narrows "LAN" to specific subnets (e.g. 192.168.4.0/22): afterwards a
## private address outside them is refused, loopback stays allowed. Needed on
## hosts with container bridges, whose 172.16/12 and 192.168/16 networks are
## RFC 1918 but are not the LAN. Only RFC 1918 subnets are accepted here: this
## can narrow the default policy, never widen it. Returns false (and changes
## nothing) for anything else.
func add_lan_cidr(cidr: String) -> bool:
	var parts := cidr.split("/")
	if parts.size() != 2 or not parts[1].is_valid_int() or parts[1].length() > 2:
		return false
	var bits := parts[1].to_int()
	var ip := parse_ipv4(parts[0])
	if ip < 0 or bits < 8 or bits > 32:
		return false
	var mask := (0xFFFFFFFF << (32 - bits)) & 0xFFFFFFFF
	var net := ip & mask
	var last := net | (~mask & 0xFFFFFFFF)
	var k0 := classify(ipv4_to_string(net))
	var k1 := classify(ipv4_to_string(last))
	if k0 != k1 or not (k0 == Kind.PRIVATE_10 or k0 == Kind.PRIVATE_172 or k0 == Kind.PRIVATE_192):
		return false
	_lan.append(PackedInt64Array([net, mask]))
	return true


func lan_cidr_count() -> int:
	return _lan.size()


## Why allows() said no (for logs): "not_lan" or "outside_lan_cidr".
func refusal_reason(ip: String) -> String:
	return "outside_lan_cidr" if is_allowed(ip, flags) else "not_lan"


## Instance check: default policy + this filter's flags, LAN subnets and extra CIDRs.
func allows(ip: String) -> bool:
	if is_allowed(ip, flags):
		var a := extract_ipv4(ip)
		# Narrowing applies to private IPv4 only; loopback always passes and
		# link-local / ULA pass only because a flag enabled them.
		if _lan.is_empty() or is_loopback(ip) or a < 0 or not _is_private_v4(ipv4_to_string(a)):
			return true
		for e: PackedInt64Array in _lan:
			if (a & e[1]) == e[0]:
				return true
	if _extra.is_empty():
		return false
	var v4 := extract_ipv4(ip)
	if v4 < 0:
		return false
	for e: PackedInt64Array in _extra:
		if (v4 & e[1]) == e[0]:
			return true
	return false


## True when `ip` may talk to the server under `policy_flags`.
static func is_allowed(ip: String, policy_flags: int = POLICY_DEFAULT) -> bool:
	match classify(ip):
		Kind.LOOPBACK, Kind.PRIVATE_10, Kind.PRIVATE_172, Kind.PRIVATE_192, Kind.LOOPBACK6:
			return true
		Kind.LINK_LOCAL, Kind.LINK_LOCAL6:
			return (policy_flags & ALLOW_LINK_LOCAL) != 0
		Kind.ULA6:
			return (policy_flags & ALLOW_ULA) != 0
	return false


static func is_loopback(ip: String) -> bool:
	var k := classify(ip)
	return k == Kind.LOOPBACK or k == Kind.LOOPBACK6


static func classify(ip: String) -> Kind:
	var v4 := extract_ipv4(ip)
	if v4 >= 0:
		return _classify_v4(v4)
	var b := parse_ipv6(ip)
	if b.is_empty():
		return Kind.INVALID
	var all_zero_15 := true
	for i: int in 15:
		if b[i] != 0:
			all_zero_15 = false
			break
	if all_zero_15:
		if b[15] == 1:
			return Kind.LOOPBACK6
		if b[15] == 0:
			return Kind.UNSPECIFIED
	if b[0] == 0xFE and (b[1] & 0xC0) == 0x80:
		return Kind.LINK_LOCAL6
	if (b[0] & 0xFE) == 0xFC:
		return Kind.ULA6
	if b[0] == 0xFF:
		return Kind.MULTICAST
	return Kind.PUBLIC6


## IPv4 value (0..2^32-1) of a dotted quad or of an IPv4-mapped IPv6 address
## (::ffff:a.b.c.d in any textual form). -1 when `ip` is neither.
static func extract_ipv4(ip: String) -> int:
	var v4 := parse_ipv4(ip)
	if v4 >= 0:
		return v4
	if not ip.contains(":"):
		return -1
	var b := parse_ipv6(ip)
	if b.is_empty():
		return -1
	for i: int in 10:
		if b[i] != 0:
			return -1
	if b[10] != 0xFF or b[11] != 0xFF:
		return -1
	return (b[12] << 24) | (b[13] << 16) | (b[14] << 8) | b[15]


## Strict dotted-quad parser: exactly four decimal octets 0..255, digits only,
## no leading zeros ("010" is ambiguous octal), no whitespace. -1 = invalid.
static func parse_ipv4(ip: String) -> int:
	var n := ip.length()
	if n < 7 or n > 15:
		return -1
	var value := 0
	var octet := -1
	var digits := 0
	var dots := 0
	for i: int in n:
		var c := ip.unicode_at(i)
		if c >= 48 and c <= 57:
			if digits == 0:
				octet = c - 48
			else:
				if octet == 0:
					return -1          # leading zero
				octet = octet * 10 + (c - 48)
			digits += 1
			if digits > 3 or octet > 255:
				return -1
		elif c == 46:
			if digits == 0:
				return -1
			value = (value << 8) | octet
			dots += 1
			digits = 0
			if dots > 3:
				return -1
		else:
			return -1
	if dots != 3 or digits == 0:
		return -1
	return (value << 8) | octet


## Strict IPv6 parser -> 16 bytes, or empty when invalid. Supports "::"
## compression and a trailing dotted quad. A zone id ("%eth0") is accepted
## and ignored only on fe80::/10.
static func parse_ipv6(ip: String) -> PackedByteArray:
	var empty := PackedByteArray()
	var s := ip
	var zone := s.find("%")
	var had_zone := zone >= 0
	if had_zone:
		if zone == 0 or zone == s.length() - 1:
			return empty
		s = s.substr(0, zone)
	if s.length() < 2 or s.length() > 45 or not s.contains(":"):
		return empty
	var dbl := s.find("::")
	if dbl >= 0 and s.find("::", dbl + 1) >= 0:
		return empty
	var head: PackedStringArray
	var tail: PackedStringArray
	if dbl >= 0:
		var h := s.substr(0, dbl)
		var t := s.substr(dbl + 2)
		head = h.split(":") if not h.is_empty() else PackedStringArray()
		tail = t.split(":") if not t.is_empty() else PackedStringArray()
	else:
		head = s.split(":")
		tail = PackedStringArray()
	var words := PackedInt32Array()
	var head_words := _v6_groups(head, dbl < 0, words)
	if head_words < 0:
		return empty
	var tail_start := words.size()
	if dbl >= 0:
		if _v6_groups(tail, true, words) < 0:
			return empty
		if words.size() > 7:
			return empty
	elif words.size() != 8:
		return empty
	var out := PackedByteArray()
	out.resize(16)
	var fill := 8 - words.size()
	var w := 0
	for i: int in words.size():
		if dbl >= 0 and i == tail_start:
			w += fill
		out[w * 2] = (words[i] >> 8) & 0xFF
		out[w * 2 + 1] = words[i] & 0xFF
		w += 1
	if had_zone and not (out[0] == 0xFE and (out[1] & 0xC0) == 0x80):
		return empty
	return out


# Parses colon-separated groups into 16-bit words appended to `words`.
# The last group may be a dotted quad when `allow_v4_last`. Returns the number
# of words added or -1.
static func _v6_groups(groups: PackedStringArray, allow_v4_last: bool, words: PackedInt32Array) -> int:
	var added := 0
	for gi: int in groups.size():
		var g := groups[gi]
		if g.contains("."):
			if not allow_v4_last or gi != groups.size() - 1:
				return -1
			var v4 := parse_ipv4(g)
			if v4 < 0:
				return -1
			words.append((v4 >> 16) & 0xFFFF)
			words.append(v4 & 0xFFFF)
			added += 2
			continue
		var n := g.length()
		if n < 1 or n > 4:
			return -1
		var v := 0
		for i: int in n:
			var c := g.unicode_at(i)
			var d := -1
			if c >= 48 and c <= 57:
				d = c - 48
			elif c >= 97 and c <= 102:
				d = c - 87
			elif c >= 65 and c <= 70:
				d = c - 55
			if d < 0:
				return -1
			v = (v << 4) | d
		words.append(v)
		added += 1
	return added


static func _classify_v4(v: int) -> Kind:
	var a := (v >> 24) & 0xFF
	var b := (v >> 16) & 0xFF
	if a == 127:
		return Kind.LOOPBACK
	if a == 10:
		return Kind.PRIVATE_10
	if a == 172 and b >= 16 and b <= 31:
		return Kind.PRIVATE_172
	if a == 192 and b == 168:
		return Kind.PRIVATE_192
	if a == 169 and b == 254:
		return Kind.LINK_LOCAL
	if a == 100 and b >= 64 and b <= 127:
		return Kind.CGNAT
	if v == 0xFFFFFFFF:
		return Kind.BROADCAST
	if a == 0:
		return Kind.UNSPECIFIED
	if a >= 224 and a <= 239:
		return Kind.MULTICAST
	return Kind.PUBLIC


## Directed broadcast address of `ip` under `mask` (both dotted quads), "" if invalid.
static func directed_broadcast(ip: String, mask: String) -> String:
	var a := parse_ipv4(ip)
	var m := parse_ipv4(mask)
	if a < 0 or m < 0:
		return ""
	return ipv4_to_string((a & m) | (~m & 0xFFFFFFFF))


static func ipv4_to_string(v: int) -> String:
	return "%d.%d.%d.%d" % [(v >> 24) & 0xFF, (v >> 16) & 0xFF, (v >> 8) & 0xFF, v & 0xFF]


static func _is_private_v4(ip: String) -> bool:
	var k := classify(ip)
	return k == Kind.PRIVATE_10 or k == Kind.PRIVATE_172 or k == Kind.PRIVATE_192
