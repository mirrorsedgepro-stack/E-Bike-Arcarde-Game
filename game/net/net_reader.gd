class_name NetReader
extends RefCounted
## Bounds-checked little-endian reader over an untrusted packet. Every getter
## returns a neutral value and clears `ok` once the data runs out or a field
## is invalid, so a decoder can read straight through and test `ok` once.

var ok := true
var _buf: PackedByteArray
var _pos := 0
var _end := 0


func _init(buf: PackedByteArray = PackedByteArray(), start: int = 0) -> void:
	reset(buf, start)


func reset(buf: PackedByteArray, start: int = 0) -> void:
	_buf = buf
	_pos = start
	_end = buf.size()
	ok = start <= _end


func remaining() -> int:
	return _end - _pos


func at_end() -> bool:
	return _pos >= _end


func _take(n: int) -> int:
	if not ok or n < 0 or _pos + n > _end:
		ok = false
		return -1
	var p := _pos
	_pos += n
	return p


func u8() -> int:
	var p := _take(1)
	return _buf.decode_u8(p) if p >= 0 else 0


## `n` raw bytes (empty and ok = false when they are not there).
func bytes(n: int) -> PackedByteArray:
	var p := _take(n)
	return _buf.slice(p, p + n) if p >= 0 else PackedByteArray()


func s8() -> int:
	var p := _take(1)
	return _buf.decode_s8(p) if p >= 0 else 0


func u16() -> int:
	var p := _take(2)
	return _buf.decode_u16(p) if p >= 0 else 0


func s16() -> int:
	var p := _take(2)
	return _buf.decode_s16(p) if p >= 0 else 0


func u32() -> int:
	var p := _take(4)
	return _buf.decode_u32(p) if p >= 0 else 0


func s32() -> int:
	var p := _take(4)
	return _buf.decode_s32(p) if p >= 0 else 0


func f32() -> float:
	var p := _take(4)
	if p < 0:
		return 0.0
	var v := _buf.decode_float(p)
	if is_nan(v) or is_inf(v):
		ok = false
		return 0.0
	return v


## String with a u8 length prefix; fails if longer than `max_bytes`.
func str8(max_bytes: int) -> String:
	return _str(u8(), max_bytes)


## String with a u16 length prefix; fails if longer than `max_bytes`.
func str16(max_bytes: int) -> String:
	return _str(u16(), max_bytes)


func _str(n: int, max_bytes: int) -> String:
	if not ok or n > max_bytes:
		ok = false
		return ""
	var p := _take(n)
	if p < 0:
		return ""
	if n == 0:
		return ""
	if not _utf8_valid(p, n):
		ok = false                     # also keeps the engine's UTF-8 error spam out of the log
		return ""
	return _buf.slice(p, p + n).get_string_from_utf8()


# Strict UTF-8 check: no stray continuation bytes, overlong forms, surrogates,
# code points above U+10FFFF or NUL.
func _utf8_valid(p: int, n: int) -> bool:
	var i := p
	var end := p + n
	while i < end:
		var c := _buf[i]
		var need := 0
		var min_cp := 0
		var cp := 0
		if c == 0:
			return false
		elif c < 0x80:
			i += 1
			continue
		elif (c & 0xE0) == 0xC0:
			need = 1; min_cp = 0x80; cp = c & 0x1F
		elif (c & 0xF0) == 0xE0:
			need = 2; min_cp = 0x800; cp = c & 0x0F
		elif (c & 0xF8) == 0xF0:
			need = 3; min_cp = 0x10000; cp = c & 0x07
		else:
			return false
		if i + need >= end:
			return false
		for k: int in need:
			var cc := _buf[i + 1 + k]
			if (cc & 0xC0) != 0x80:
				return false
			cp = (cp << 6) | (cc & 0x3F)
		if cp < min_cp or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF):
			return false
		i += need + 1
	return true


## Removes control characters (incl. newlines) and trims: for names and chat
## that end up in logs and UI.
static func sanitize(text: String, max_chars: int) -> String:
	var out := ""
	for i: int in text.length():
		var c := text.unicode_at(i)
		if c >= 32 and c != 127 and not (c >= 0x80 and c < 0xA0) and c != 0x2028 and c != 0x2029:
			out += text[i]
	out = out.strip_edges()
	return out.substr(0, max_chars)
