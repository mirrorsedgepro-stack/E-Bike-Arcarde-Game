extends SceneTree
## LAN address filter: exhaustive unit test (pure logic, no sockets).
##   godot --headless --path game -s res://tests/net_lan_filter_test.gd

var t := NetTestUtil.new()


func _initialize() -> void:
	var accept: Array[String] = [
		"10.0.0.0", "10.0.0.1", "10.255.255.255", "10.128.7.9",
		"172.16.0.0", "172.16.0.1", "172.20.10.5", "172.31.255.255",
		"192.168.0.0", "192.168.0.1", "192.168.4.37", "192.168.255.255",
		"127.0.0.1", "127.0.0.0", "127.255.255.255", "127.1.2.3",
		"::1", "0:0:0:0:0:0:0:1", "0000:0000:0000:0000:0000:0000:0000:0001",
		"::ffff:192.168.1.5", "::FFFF:10.0.0.7", "::ffff:127.0.0.1",
		"0:0:0:0:0:ffff:c0a8:0105", "::ffff:c0a8:105", "::ffff:ac10:0001",
	]
	var reject: Array[String] = [
		# just outside each RFC 1918 block
		"9.255.255.255", "11.0.0.0", "11.1.2.3",
		"172.15.255.255", "172.15.0.1", "172.32.0.0", "172.32.0.1", "172.0.0.1", "171.16.0.1", "173.16.0.1",
		"192.167.255.255", "192.169.0.0", "192.169.1.1", "192.168.256.1", "191.168.0.1", "193.168.0.1",
		"126.255.255.255", "128.0.0.1",
		# public, special
		"8.8.8.8", "1.1.1.1", "203.0.113.9", "0.0.0.0", "255.255.255.255", "224.0.0.251", "239.255.255.250",
		"100.64.0.1", "100.67.124.120", "100.127.255.255", "169.254.1.1", "169.254.0.0",
		# IPv6: link-local, ULA, global, unspecified, multicast
		"fe80::1", "fe80:0:0:0:1f8b:d065:ba9f:5f51", "fe80::1%eth0", "febf::1",
		"fc00::1", "fd6c:ece4:b5ae:1:e74f:1a10:e26b:291", "fdff::1",
		"2403:5818:a803:0:26ff:4b3e:f723:13b1", "2001:db8::1", "::", "ff02::1",
		# mapped public / mapped special
		"::ffff:8.8.8.8", "::ffff:172.32.0.1", "::ffff:192.169.0.1", "::ffff:11.0.0.1",
		"::ffff:0808:0808", "::ffff:169.254.1.1", "::ffff:100.64.0.1",
		# not mapped: IPv4-compatible and other embeddings are not unwrapped
		"::192.168.1.5", "::c0a8:105", "64:ff9b::192.168.1.5", "2002:c0a8:0105::1",
		# malformed
		"", " ", "localhost", "192.168.1", "192.168.1.1.1", "192.168.1.", ".192.168.1.1", "192..168.1",
		"192.168.1.1 ", " 192.168.1.1", "192.168.1.1\n", "192.168.01.1", "010.0.0.1", "0x0a.0.0.1",
		"10.0.0.256", "10.0.0.-1", "10.0.0.1/8", "10,0,0,1", "1e1.0.0.1", "+10.0.0.1", "10.0.0.1:42421",
		"3232235777", "192.168.1.1%eth0", "１０.0.0.1",
		":::1", "::1::", "1::2::3", ":1", "1:", "12345::1", "g::1", "::ffff:192.168.1", "::ffff:192.168.1.256",
		"1:2:3:4:5:6:7", "1:2:3:4:5:6:7:8:9", "::1%", "%eth0", "::1%lo", "::ffff:10.0.0.1%eth0",
		"1:2:3:4:5:6:7:8::", "::ffff:1.2.3.4:5", "[::1]", "[::1]:42421",
	]
	for ip: String in accept:
		t.begin("accept %s" % ip)
		t.check(LanFilter.is_allowed(ip), "rejected, kind=%s" % LanFilter.Kind.keys()[LanFilter.classify(ip)])
	for ip: String in reject:
		t.begin("reject '%s'" % ip.c_escape())
		t.check(not LanFilter.is_allowed(ip), "accepted, kind=%s" % LanFilter.Kind.keys()[LanFilter.classify(ip)])

	t.begin("classification of each family")
	t.eq(LanFilter.classify("10.1.2.3"), LanFilter.Kind.PRIVATE_10, "10/8")
	t.eq(LanFilter.classify("172.16.0.1"), LanFilter.Kind.PRIVATE_172, "172.16/12")
	t.eq(LanFilter.classify("192.168.0.1"), LanFilter.Kind.PRIVATE_192, "192.168/16")
	t.eq(LanFilter.classify("127.0.0.1"), LanFilter.Kind.LOOPBACK, "loopback")
	t.eq(LanFilter.classify("::1"), LanFilter.Kind.LOOPBACK6, "::1")
	t.eq(LanFilter.classify("169.254.3.4"), LanFilter.Kind.LINK_LOCAL, "169.254/16")
	t.eq(LanFilter.classify("fe80::1"), LanFilter.Kind.LINK_LOCAL6, "fe80::/10")
	t.eq(LanFilter.classify("fd00::1"), LanFilter.Kind.ULA6, "fc00::/7")
	t.eq(LanFilter.classify("100.64.0.1"), LanFilter.Kind.CGNAT, "100.64/10")
	t.eq(LanFilter.classify("8.8.8.8"), LanFilter.Kind.PUBLIC, "public v4")
	t.eq(LanFilter.classify("2001:db8::1"), LanFilter.Kind.PUBLIC6, "public v6")
	t.eq(LanFilter.classify("::ffff:192.168.1.5"), LanFilter.Kind.PRIVATE_192, "mapped is judged as v4")
	t.eq(LanFilter.classify("nonsense"), LanFilter.Kind.INVALID, "garbage")

	t.begin("172.16/12 boundary sweep (second octet 0..255)")
	for b: int in 256:
		var ip := "172.%d.1.1" % b
		t.eq(LanFilter.is_allowed(ip), b >= 16 and b <= 31, ip)

	t.begin("first octet sweep: only 10 and 127 are accepted wholesale")
	for a: int in 256:
		var ip := "%d.1.1.1" % a
		t.eq(LanFilter.is_allowed(ip), a == 10 or a == 127, ip)

	t.begin("192.x sweep: only 192.168")
	for b: int in 256:
		t.eq(LanFilter.is_allowed("192.%d.0.1" % b), b == 168, "192.%d.0.1" % b)

	t.begin("flags: link-local and ULA are opt-in")
	t.check(LanFilter.is_allowed("169.254.1.1", LanFilter.ALLOW_LINK_LOCAL), "169.254 with flag")
	t.check(LanFilter.is_allowed("fe80::1", LanFilter.ALLOW_LINK_LOCAL), "fe80 with flag")
	t.check(LanFilter.is_allowed("fe80::1%eth0", LanFilter.ALLOW_LINK_LOCAL), "fe80 zone with flag")
	t.check(not LanFilter.is_allowed("fd00::1", LanFilter.ALLOW_LINK_LOCAL), "ULA without its flag")
	t.check(LanFilter.is_allowed("fd00::1", LanFilter.ALLOW_ULA), "ULA with flag")
	t.check(not LanFilter.is_allowed("8.8.8.8", LanFilter.ALLOW_LINK_LOCAL | LanFilter.ALLOW_ULA), "public never")
	t.check(not LanFilter.is_allowed("2001:db8::1", LanFilter.ALLOW_LINK_LOCAL | LanFilter.ALLOW_ULA), "public v6 never")

	t.begin("instance allow-list (CIDR)")
	var f := LanFilter.new()
	t.check(not f.allows("100.67.124.120"), "CGNAT rejected by default")
	t.check(f.add_allowed_cidr("100.64.0.0/10"), "add cidr")
	t.check(f.allows("100.67.124.120"), "CGNAT allowed after opt-in")
	t.check(f.allows("::ffff:100.67.124.120"), "mapped CGNAT allowed after opt-in")
	t.check(not f.allows("100.128.0.1"), "outside the cidr")
	t.check(f.allows("192.168.1.1"), "defaults still apply")
	t.check(not f.add_allowed_cidr("100.64.0.0"), "missing prefix length")
	t.check(not f.add_allowed_cidr("100.64.0.0/33"), "prefix > 32")
	t.check(not f.add_allowed_cidr("banana/8"), "garbage")

	t.begin("loopback helper")
	t.check(LanFilter.is_loopback("127.0.0.1") and LanFilter.is_loopback("::1") and LanFilter.is_loopback("::ffff:127.0.0.1"), "loopbacks")
	t.check(not LanFilter.is_loopback("192.168.1.1") and not LanFilter.is_loopback("128.0.0.1"), "non loopbacks")

	t.begin("directed broadcast")
	t.eq(LanFilter.directed_broadcast("192.168.4.37", "255.255.252.0"), "192.168.7.255", "/22")
	t.eq(LanFilter.directed_broadcast("10.1.2.3", "255.0.0.0"), "10.255.255.255", "/8")
	t.eq(LanFilter.directed_broadcast("x", "255.0.0.0"), "", "invalid")

	t.begin("/proc/net/route parsing")
	var table := "Iface\tDestination\tGateway \tFlags\tRefCnt\tUse\tMetric\tMask\t\tMTU\tWindow\tIRTT\n" \
		+ "wlan0\t00000000\t0104A8C0\t0003\t0\t0\t600\t00000000\t0\t0\t0\n" \
		+ "wlan0\t0004A8C0\t00000000\t0001\t0\t0\t600\t00FCFFFF\t0\t0\t0\n" \
		+ "docker0\t000011AC\t00000000\t0001\t0\t0\t0\t0000FFFF\t0\t0\t0\n" \
		+ "eth9\t00007BCB\t00000000\t0001\t0\t0\t0\t00FFFFFF\t0\t0\t0\n"
	var bc := LanDiscovery.directed_broadcasts(table)
	t.eq(bc.size(), 1, "one LAN broadcast (docker skipped, public skipped, default route skipped)")
	if bc.size() == 1:
		t.eq(bc[0], "192.168.7.255", "wlan0 /22")

	t.begin("Tailscale / CGNAT 100.64.0.0/10 is never LAN (the user's server is also reachable at 100.88.189.117)")
	for ip: String in ["100.88.189.117", "100.67.124.120", "100.64.0.0", "100.127.255.255", "::ffff:100.88.189.117"]:
		t.check(not LanFilter.is_allowed(ip), "%s must be refused" % ip)
		t.check(not LanFilter.new().allows(ip), "%s refused by a default filter instance" % ip)
	t.eq(LanFilter.classify("100.88.189.117"), LanFilter.Kind.CGNAT, "classified as CGNAT")
	t.check(LanFilter.is_allowed("100.63.255.255") == false and LanFilter.classify("100.63.255.255") == LanFilter.Kind.PUBLIC, "just below the range is public, also refused")
	t.check(LanFilter.is_allowed("192.168.4.35") and LanFilter.is_allowed("192.168.4.37"), "the LAN addresses of the same two machines are accepted")
	t.check(NetClient.not_lan_message("100.88.189.117").contains("not a LAN address") and NetClient.not_lan_message("100.88.189.117").contains("192.168"),
			"client explains: %s" % NetClient.not_lan_message("100.88.189.117"))

	t.begin("multi-homed host: only the real LAN interface is used for discovery and bind")
	# wlan0 192.168.4.0/22 (default route via it), docker0 172.17.0.0/16, tailscale0 100.64.0.0/10 and a /32, a veth.
	var routes := "Iface\tDestination\tGateway \tFlags\tRefCnt\tUse\tMetric\tMask\t\tMTU\tWindow\tIRTT\n" \
		+ "wlan0\t00000000\t0104A8C0\t0003\t0\t0\t600\t00000000\t0\t0\t0\n" \
		+ "docker0\t000011AC\t00000000\t0001\t0\t0\t0\t0000FFFF\t0\t0\t0\n" \
		+ "tailscale0\t00004064\t00000000\t0001\t0\t0\t0\t0000C0FF\t0\t0\t0\n" \
		+ "tailscale0\t75BD5864\t00000000\t0005\t0\t0\t0\tFFFFFFFF\t0\t0\t0\n" \
		+ "veth1a2b\t0000A8C0\t00000000\t0001\t0\t0\t0\t00FFFFFF\t0\t0\t0\n" \
		+ "wlan0\t0004A8C0\t00000000\t0001\t0\t0\t600\t00FCFFFF\t0\t0\t0\n"
	var nets := LanDiscovery.lan_networks(routes)
	t.eq(nets.size(), 1, "exactly one LAN network")
	if nets.size() == 1:
		t.eq(nets[0].iface, "wlan0", "interface")
		t.eq(nets[0].cidr, "192.168.4.0/22", "subnet from the real netmask")
		t.eq(nets[0].broadcast, "192.168.7.255", "/22 broadcast is 192.168.7.255, not x.x.4.255")
	t.eq(Array(LanDiscovery.directed_broadcasts(routes)), ["192.168.7.255"], "beacon targets: no docker, no tailscale, no veth")
	t.eq(LanDiscovery.lan_address(routes, PackedStringArray(["127.0.0.1", "100.67.124.120", "172.17.0.1", "192.168.4.37", "fe80::1"])),
			"192.168.4.37", "bind_ip=auto picks the LAN address, not tailscale / docker")
	t.eq(LanDiscovery.lan_address(routes, PackedStringArray(["127.0.0.1", "100.67.124.120", "172.17.0.1"])), "", "no LAN address -> empty (server falls back to * + filter)")
	# A tailscale-like interface under another name is still excluded: its range is not private.
	var odd := "eth9\t00004064\t00000000\t0001\t0\t0\t0\t0000C0FF\t0\t0\t0\n"
	t.eq(LanDiscovery.lan_networks(odd).size(), 0, "100.64.0.0/10 on any interface name is not a LAN")
	var p2p := "ppp0\t0100000A\t00000000\t0005\t0\t0\t0\tFFFFFFFF\t0\t0\t0\n"
	t.eq(LanDiscovery.lan_networks(p2p).size(), 0, "point-to-point / host routes have no broadcast: skipped")

	t.finish(self, "net_lan_filter_test")
