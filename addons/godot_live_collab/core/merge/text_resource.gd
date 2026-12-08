@tool
class_name GLCTextResource
extends RefCounted
## Godot text resources (.tscn / .tres): parser, writer and a scene-aware three-way merge.
##
## The merge works on identities, not on lines:
##   nodes            -> `unique_id` (Godot 4.6+ writes it; survives renames and reparenting), else node path
##   ext_resource     -> the resource path (the local "1_ab3cd" ids differ between machines and are rebuilt)
##   sub_resource     -> its id
##   connection       -> signal + source node + target node + method
## Every field (node name, parent, type, each property, each attribute) is merged on its own:
## changed by one side -> taken; changed by both in the same way -> taken; changed differently -> conflict
## (default: mine; `choices[conflict_id] = "b"` takes theirs). Delete-vs-modify keeps the element by default.

const LINE_TAGS := ["ext_resource", "connection", "editable"]

# ====================================================================== parsing

## {ok, error, sections: [{tag, attrs: [[k, raw]], props: [[k, raw]], pre: PackedStringArray}]}
static func parse(text: String) -> Dictionary:
	var s := text.replace("\r\n", "\n")
	var n := s.length()
	var i := 0
	var sections: Array = []
	var cur: Variant = null
	var pre := PackedStringArray()
	while i < n:
		var c := s.unicode_at(i)
		if c == 10 or c == 32 or c == 9 or c == 13:
			i += 1
			continue
		if c == 59:   # ; comment line
			var e := s.find("\n", i)
			if e < 0:
				e = n
			pre.append(s.substr(i, e - i))
			i = e
			continue
		if c == 91:   # [ section header
			var h := _read_header(s, i)
			if not h["ok"]:
				return {"ok": false, "error": "cabeçalho inválido perto do caractere %d" % i, "sections": []}
			cur = {"tag": h["tag"], "attrs": h["attrs"], "props": [], "pre": pre}
			pre = PackedStringArray()
			sections.append(cur)
			i = int(h["end"])
			continue
		if cur == null:
			return {"ok": false, "error": "propriedade antes de qualquer seção", "sections": []}
		var k := _read_key(s, i)
		if not k["ok"]:
			return {"ok": false, "error": "propriedade inválida perto do caractere %d" % i, "sections": []}
		var v := _read_value(s, int(k["end"]), false)
		if not v["ok"]:
			return {"ok": false, "error": "valor não terminado na propriedade %s" % k["key"], "sections": []}
		(cur["props"] as Array).append([k["key"], v["raw"]])
		i = int(v["end"])
	return {"ok": true, "error": "", "sections": sections}

static func _read_header(s: String, i: int) -> Dictionary:
	var n := s.length()
	var j := i + 1
	var t0 := j
	while j < n and s.unicode_at(j) != 32 and s.unicode_at(j) != 93 and s.unicode_at(j) != 10:
		j += 1
	var tag := s.substr(t0, j - t0)
	if tag.is_empty():
		return {"ok": false}
	var attrs: Array = []
	while j < n:
		var c := s.unicode_at(j)
		if c == 32 or c == 9:
			j += 1
			continue
		if c == 93:
			return {"ok": true, "tag": tag, "attrs": attrs, "end": j + 1}
		if c == 10:
			return {"ok": false}
		var k0 := j
		while j < n and s.unicode_at(j) != 61 and s.unicode_at(j) != 93 and s.unicode_at(j) != 10:
			j += 1
		if j >= n or s.unicode_at(j) != 61:
			return {"ok": false}
		var key := s.substr(k0, j - k0).strip_edges()
		var v := _read_value(s, j + 1, true)
		if not v["ok"]:
			return {"ok": false}
		attrs.append([key, v["raw"]])
		j = int(v["end"])
	return {"ok": false}

static func _read_key(s: String, i: int) -> Dictionary:
	var n := s.length()
	var j := i
	var key := ""
	if s.unicode_at(j) == 34:   # "quoted key"
		var q := _skip_string(s, j)
		if q < 0:
			return {"ok": false}
		key = s.substr(j, q - j)
		j = q
	else:
		var k0 := j
		while j < n and s.unicode_at(j) != 61 and s.unicode_at(j) != 10:
			j += 1
		key = s.substr(k0, j - k0).strip_edges()
	while j < n and (s.unicode_at(j) == 32 or s.unicode_at(j) == 9):
		j += 1
	if j >= n or s.unicode_at(j) != 61 or key.is_empty():
		return {"ok": false}
	return {"ok": true, "key": key, "end": j + 1}

## Index just after the closing quote of the string starting at `i` (-1 if unterminated).
static func _skip_string(s: String, i: int) -> int:
	var n := s.length()
	var j := i + 1
	while j < n:
		var c := s.unicode_at(j)
		if c == 92:
			j += 2
			continue
		if c == 34:
			return j + 1
		j += 1
	return -1

## A value runs until a newline (or, in a header, a space / "]") outside strings and brackets.
static func _read_value(s: String, i: int, in_header: bool) -> Dictionary:
	var n := s.length()
	var j := i
	while j < n and (s.unicode_at(j) == 32 or s.unicode_at(j) == 9):
		j += 1
	var start := j
	var depth := 0
	while j < n:
		var c := s.unicode_at(j)
		if c == 34:
			var q := _skip_string(s, j)
			if q < 0:
				return {"ok": false}
			j = q
			continue
		if c == 40 or c == 91 or c == 123:
			depth += 1
		elif c == 41 or c == 125 or (c == 93 and depth > 0):
			depth -= 1
		elif depth == 0:
			if c == 10:
				break
			if in_header and (c == 32 or c == 93):
				break
		j += 1
	if depth != 0:
		return {"ok": false}
	return {"ok": true, "raw": s.substr(start, j - start).strip_edges(false, true), "end": j}

# ====================================================================== writing

static func write(sections: Array) -> String:
	var out := PackedStringArray()
	var prev_tag := ""
	for idx in sections.size():
		var sec: Dictionary = sections[idx]
		var tag := String(sec["tag"])
		if idx > 0 and not (tag == prev_tag and tag in LINE_TAGS and (sections[idx - 1]["props"] as Array).is_empty() and (sec["props"] as Array).is_empty()):
			out.append("")
		for c in sec.get("pre", PackedStringArray()):
			out.append(String(c))
		var hdr := "[" + tag
		for a in sec["attrs"]:
			hdr += " %s=%s" % [a[0], a[1]]
		out.append(hdr + "]")
		for p in sec["props"]:
			out.append("%s = %s" % [p[0], p[1]])
		prev_tag = tag
	return "\n".join(out) + "\n"

static func attr(sec: Dictionary, key: String, default: String = "") -> String:
	for a in sec["attrs"]:
		if a[0] == key:
			return String(a[1])
	return default

static func unquote(raw: String) -> String:
	if raw.length() >= 2 and raw.begins_with("\"") and raw.ends_with("\""):
		return raw.substr(1, raw.length() - 2).c_unescape()
	return raw

static func quote(s: String) -> String:
	return "\"" + s.c_escape() + "\""

## Replaces every `func("x")` call outside strings: `mapper.call(x)` gives the new argument (or null to keep).
static func _rewrite_calls(raw: String, fname: String, mapper: Callable) -> String:
	if not raw.contains(fname + "("):
		return raw
	var out := ""
	var n := raw.length()
	var i := 0
	var pat := fname + "(\""
	while i < n:
		var c := raw.unicode_at(i)
		if c == 34:
			var q := _skip_string(raw, i)
			if q < 0:
				q = n
			out += raw.substr(i, q - i)
			i = q
			continue
		if raw.substr(i, pat.length()) == pat and (i == 0 or not _is_ident_char(raw.unicode_at(i - 1))):
			var q2 := _skip_string(raw, i + fname.length() + 1)
			if q2 > 0 and q2 < n and raw.unicode_at(q2) == 41:
				var arg := raw.substr(i + fname.length() + 2, q2 - i - fname.length() - 3)
				var rep: Variant = mapper.call(arg)
				out += "%s(\"%s\")" % [fname, String(rep) if rep != null else arg]
				i = q2 + 1
				continue
		out += raw.substr(i, 1)
		i += 1
	return out

static func _is_ident_char(c: int) -> bool:
	return (c >= 48 and c <= 57) or (c >= 65 and c <= 90) or (c >= 97 and c <= 122) or c == 95

static func _refs_in(raw: String, fname: String, out: Dictionary) -> void:
	_rewrite_calls(raw, fname, func(arg):
		out[arg] = true
		return null)

# ====================================================================== structured model

## Everything keyed by identity, values canonical (ExtResource("@<resource path>")).
static func model_of(doc: Dictionary) -> Dictionary:
	var m := {"header": {}, "header_tag": "", "ext": {}, "ext_order": [], "sub": {}, "sub_order": [], "nodes": {},
		"node_order": [], "path_of": {}, "conns": {}, "conn_order": [], "edit": {}, "edit_order": [], "resource": {},
		"has_resource": false, "extra": []}
	var ext_key_of := {}   # local id -> key
	for sec in doc["sections"]:
		if sec["tag"] == "ext_resource":
			var path := unquote(attr(sec, "path"))
			var key := "path:" + path if not path.is_empty() else "uid:" + unquote(attr(sec, "uid"))
			ext_key_of[unquote(attr(sec, "id"))] = key
	var canon := func(raw: String) -> String:
		return _rewrite_calls(raw, "ExtResource", func(arg):
			return "@" + String(ext_key_of[arg]) if ext_key_of.has(arg) else null)
	# node paths -> keys
	var path_to_key := {}
	var node_secs: Array = []
	for sec in doc["sections"]:
		if sec["tag"] == "node":
			node_secs.append(sec)
	for sec in node_secs:
		var nm := unquote(attr(sec, "name"))
		var par_raw := attr(sec, "parent", "")
		var path := "."
		if not par_raw.is_empty():
			var par := unquote(par_raw)
			path = nm if par == "." else par + "/" + nm
		var uid := attr(sec, "unique_id", "")
		var key := ("u:" + uid) if not uid.is_empty() else ("p:" + path)
		path_to_key[path] = key
	for sec in doc["sections"]:
		var tag := String(sec["tag"])
		match tag:
			"gd_scene", "gd_resource":
				m["header_tag"] = tag
				m["header"] = _fields(sec, ["load_steps"], canon)
			"ext_resource":
				var key2: String = ext_key_of[unquote(attr(sec, "id"))]
				m["ext"][key2] = {"id": unquote(attr(sec, "id")), "f": _fields(sec, ["id"], canon)}
				m["ext_order"].append(key2)
			"sub_resource":
				var sid := unquote(attr(sec, "id"))
				m["sub"][sid] = {"f": _fields(sec, ["id"], canon), "p": _props(sec, canon)}
				m["sub_order"].append(sid)
			"node":
				var nm2 := unquote(attr(sec, "name"))
				var par_raw2 := attr(sec, "parent", "")
				var path2 := "."
				var pkey := ""
				if not par_raw2.is_empty():
					var par2 := unquote(par_raw2)
					path2 = nm2 if par2 == "." else par2 + "/" + nm2
					pkey = path_to_key.get(par2, "raw:" + par2)
				var key3: String = path_to_key[path2]
				var f := _fields(sec, ["name", "parent", "unique_id"], canon)
				f["@name"] = nm2
				f["@parent"] = pkey
				m["nodes"][key3] = {"f": f, "p": _props(sec, canon), "uid": attr(sec, "unique_id", ""), "attr_order": _attr_order(sec)}
				m["node_order"].append(key3)
				m["path_of"][key3] = path2
			"connection":
				var from := unquote(attr(sec, "from"))
				var to := unquote(attr(sec, "to"))
				var fk: String = path_to_key.get(from, "raw:" + from)
				var tk: String = path_to_key.get(to, "raw:" + to)
				var ckey := "%s|%s|%s|%s" % [unquote(attr(sec, "signal")), fk, tk, unquote(attr(sec, "method"))]
				var cf := _fields(sec, ["from", "to"], canon)
				cf["@from"] = fk
				cf["@to"] = tk
				m["conns"][ckey] = {"f": cf, "attr_order": _attr_order(sec)}
				m["conn_order"].append(ckey)
			"editable":
				var ep := unquote(attr(sec, "path"))
				var ek: String = path_to_key.get(ep, "raw:" + ep)
				m["edit"][ek] = {"f": {}}
				m["edit_order"].append(ek)
			"resource":
				m["has_resource"] = true
				m["resource"] = {"p": _props(sec, canon)}
			_:
				m["extra"].append(sec)
	return m

static func _fields(sec: Dictionary, skip: Array, canon: Callable) -> Dictionary:
	var f := {}
	for a in sec["attrs"]:
		if not skip.has(a[0]):
			f[a[0]] = canon.call(String(a[1]))
	return f

static func _props(sec: Dictionary, canon: Callable) -> Dictionary:
	var p := {}
	for kv in sec["props"]:
		p[kv[0]] = canon.call(String(kv[1]))
	return p

static func _attr_order(sec: Dictionary) -> Array:
	var o: Array = []
	for a in sec["attrs"]:
		o.append(a[0])
	return o

## Ordered keys of a dictionary-like record (helper for deterministic output).
static func _ordered_union(orders: Array) -> Array:
	var seen := {}
	var out: Array = []
	for o in orders:
		for k in o:
			if not seen.has(k):
				seen[k] = true
				out.append(k)
	return out

# ====================================================================== three-way merge

## Scene-aware merge. Returns {ok, clean, text, conflicts: [{id, where, field, base, a, b}], error}.
## `base_text` may be "" (both sides created the file independently).
static func merge(base_text: String, a_text: String, b_text: String, choices: Dictionary = {}) -> Dictionary:
	var pa := parse(a_text)
	var pb := parse(b_text)
	var po := parse(base_text) if not base_text.strip_edges().is_empty() else {"ok": true, "sections": []}
	if not (pa["ok"] and pb["ok"] and po["ok"]):
		return {"ok": false, "clean": false, "text": "", "conflicts": [], "error": "não foi possível ler o arquivo: %s" % [pa.get("error", "") + pb.get("error", "") + po.get("error", "")]}
	var mo := model_of(po)
	var ma := model_of(pa)
	var mb := model_of(pb)
	_align_node_keys([ma, mb, mo])
	var conflicts: Array = []
	var ctx := {"conflicts": conflicts, "choices": choices}
	# ---- header
	var header := _merge_fields(mo["header"], ma["header"], mb["header"], "header", "cabeçalho", ctx)
	# ---- nodes
	var nodes := _merge_records(mo["nodes"], ma["nodes"], mb["nodes"], "node", ctx, true)
	_restore_missing_parents(nodes, mo, ma, mb, ctx)
	var order: Array = _merge_order(mo["node_order"], ma["node_order"], mb["node_order"], nodes)
	order = _parents_first(order, nodes)
	# ---- sub resources, connections, editable
	var subs := _merge_records(mo["sub"], ma["sub"], mb["sub"], "sub", ctx, false)
	var sub_order := _merge_order(mo["sub_order"], ma["sub_order"], mb["sub_order"], subs)
	sub_order = _subs_dependency_order(sub_order, subs)
	var conns := _merge_records(mo["conns"], ma["conns"], mb["conns"], "conn", ctx, false)
	var conn_order := _merge_order(mo["conn_order"], ma["conn_order"], mb["conn_order"], conns)
	var edits := _merge_records(mo["edit"], ma["edit"], mb["edit"], "edit", ctx, false)
	var edit_order := _merge_order(mo["edit_order"], ma["edit_order"], mb["edit_order"], edits)
	var res_props := {}
	if ma["has_resource"] or mb["has_resource"]:
		res_props = _merge_fields(mo["resource"].get("p", {}), ma["resource"].get("p", {}), mb["resource"].get("p", {}), "resource", "recurso", ctx)
	# connections / editable entries pointing at nodes that no longer exist are dropped
	for ck in conns.keys():
		var cf: Dictionary = conns[ck]["f"]
		for side in ["@from", "@to"]:
			var nk := String(cf.get(side, ""))
			if not nk.begins_with("raw:") and not nodes.has(nk):
				conns.erase(ck)
				break
	for ek in edits.keys():
		if not String(ek).begins_with("raw:") and not nodes.has(ek):
			edits.erase(ek)
	# ---- external resources actually referenced by the result (ids rebuilt, mine kept when possible)
	var used := {}
	for k in header:
		_refs_in(String(header[k]), "ExtResource", used)
	for nk2 in nodes:
		for k in nodes[nk2]["f"]:
			_refs_in(String(nodes[nk2]["f"][k]), "ExtResource", used)
		for k in nodes[nk2]["p"]:
			_refs_in(String(nodes[nk2]["p"][k]), "ExtResource", used)
	for sk in subs:
		for k in subs[sk]["p"]:
			_refs_in(String(subs[sk]["p"][k]), "ExtResource", used)
	for k in res_props:
		_refs_in(String(res_props[k]), "ExtResource", used)
	for ck2 in conns:
		for k in conns[ck2]["f"]:
			_refs_in(String(conns[ck2]["f"][k]), "ExtResource", used)
	var ext_ids := {}       # key -> id
	var taken := {}
	var ext_list: Array = []
	for key in _ordered_union([ma["ext_order"], mb["ext_order"], mo["ext_order"]]):
		var ck := "@" + String(key)
		if not used.has(ck):
			continue
		var fo: Dictionary = mo["ext"].get(key, {}).get("f", {})
		var fa: Dictionary = ma["ext"].get(key, {}).get("f", {})
		var fb: Dictionary = mb["ext"].get(key, {}).get("f", {})
		var f: Dictionary
		if ma["ext"].has(key) and mb["ext"].has(key):
			f = _merge_fields(fo, fa, fb, "ext|" + key, "recurso externo " + String(key).trim_prefix("path:"), ctx)
		else:
			f = fa if ma["ext"].has(key) else fb
		var id := ""
		for src in [ma, mb, mo]:
			if (src["ext"] as Dictionary).has(key):
				var cand := String(src["ext"][key]["id"])
				if not taken.has(cand):
					id = cand
					break
		if id.is_empty():
			var n := ext_list.size() + 1
			id = "%d_glc%d" % [n, abs(String(key).hash()) % 100000]
			while taken.has(id):
				n += 1
				id = "%d_glc%d" % [n, abs(String(key).hash()) % 100000]
		taken[id] = true
		ext_ids[key] = id
		ext_list.append([key, id, f])
	var decanon := func(raw: String) -> String:
		return _rewrite_calls(raw, "ExtResource", func(arg):
			var a := String(arg)
			return ext_ids.get(a.substr(1), null) if a.begins_with("@") else null)
	# ---- write the result
	var out: Array = []
	var header_tag := String(ma["header_tag"]) if not String(ma["header_tag"]).is_empty() else String(mb["header_tag"])
	if not header_tag.is_empty():
		var hattrs: Array = []
		for k in _ordered_union([_keys_of(ma["header"]), _keys_of(mb["header"])]):
			if header.has(k):
				hattrs.append([k, decanon.call(String(header[k]))])
		out.append({"tag": header_tag, "attrs": hattrs, "props": [], "pre": PackedStringArray()})
	for e in ext_list:
		var ea: Array = []
		for k in e[2]:
			ea.append([k, decanon.call(String(e[2][k]))])
		ea.append(["id", quote(e[1])])
		out.append({"tag": "ext_resource", "attrs": ea, "props": [], "pre": PackedStringArray()})
	for sid in sub_order:
		var srec: Dictionary = subs[sid]
		var sa: Array = []
		for k in srec["f"]:
			sa.append([k, decanon.call(String(srec["f"][k]))])
		sa.append(["id", quote(sid)])
		out.append({"tag": "sub_resource", "attrs": sa, "props": _prop_list(srec["p"], decanon), "pre": PackedStringArray()})
	if ma["has_resource"] or mb["has_resource"]:
		out.append({"tag": "resource", "attrs": [], "props": _prop_list(res_props, decanon), "pre": PackedStringArray()})
	var paths := _node_paths(nodes)
	for nk3 in order:
		var rec: Dictionary = nodes[nk3]
		var f2: Dictionary = rec["f"]
		var na: Array = [["name", quote(String(f2["@name"]))]]
		var pk := String(f2.get("@parent", ""))
		for k in rec.get("attr_order", []):
			if k == "name":
				continue
			if k == "parent":
				if not pk.is_empty():
					na.append(["parent", quote(pk.substr(4) if pk.begins_with("raw:") else String(paths.get(pk, ".")))])
				continue
			if k == "unique_id":
				if not String(rec.get("uid", "")).is_empty():
					na.append(["unique_id", String(rec["uid"])])
				continue
			if f2.has(k):
				na.append([k, decanon.call(String(f2[k]))])
		# attributes the kept record did not have (added by the other side)
		var listed := {}
		for x in na:
			listed[x[0]] = true
		if not pk.is_empty() and not listed.has("parent"):
			na.insert(mini(2, na.size()), ["parent", quote(pk.substr(4) if pk.begins_with("raw:") else String(paths.get(pk, ".")))])
			listed["parent"] = true
		if not String(rec.get("uid", "")).is_empty() and not listed.has("unique_id"):
			var at := na.size()
			for xi in na.size():
				if na[xi][0] == "parent":
					at = xi + 1
			na.insert(at, ["unique_id", String(rec["uid"])])
			listed["unique_id"] = true
		for k in f2:
			if not String(k).begins_with("@") and not listed.has(k):
				na.append([k, decanon.call(String(f2[k]))])
		out.append({"tag": "node", "attrs": na, "props": _prop_list(rec["p"], decanon), "pre": PackedStringArray()})
	for ck3 in conn_order:
		var crec: Dictionary = conns[ck3]
		var cf2: Dictionary = crec["f"]
		var ca: Array = []
		for k in crec.get("attr_order", ["signal", "from", "to", "method"]):
			if k == "from" or k == "to":
				var tkey := String(cf2.get("@" + k, ""))
				ca.append([k, quote(tkey.substr(4) if tkey.begins_with("raw:") else String(paths.get(tkey, ".")))])
			elif cf2.has(k):
				ca.append([k, decanon.call(String(cf2[k]))])
		for k in cf2:
			if not String(k).begins_with("@") and not (crec.get("attr_order", []) as Array).has(k):
				ca.append([k, decanon.call(String(cf2[k]))])
		out.append({"tag": "connection", "attrs": ca, "props": [], "pre": PackedStringArray()})
	for ek2 in edit_order:
		var ep2 := String(ek2).substr(4) if String(ek2).begins_with("raw:") else String(paths.get(ek2, "."))
		out.append({"tag": "editable", "attrs": [["path", quote(ep2)]], "props": [], "pre": PackedStringArray()})
	out.append_array(ma["extra"])
	# (load_steps, written by older versions, is dropped: it is only a progress hint and would be stale)
	var text := write(out)
	return {"ok": true, "clean": conflicts.is_empty(), "text": text, "conflicts": conflicts, "error": ""}

static func _keys_of(d: Dictionary) -> Array:
	return d.keys()

static func _prop_list(props: Dictionary, decanon: Callable) -> Array:
	var out: Array = []
	for k in props:
		out.append([k, decanon.call(String(props[k]))])
	return out

## Field-by-field merge of two dictionaries against their base (absent = null).
static func _merge_fields(o: Dictionary, a: Dictionary, b: Dictionary, cid: String, where: String, ctx: Dictionary) -> Dictionary:
	var out := {}
	for k in _ordered_union([a.keys(), b.keys(), o.keys()]):
		var vo: Variant = o.get(k, null)
		var va: Variant = a.get(k, null)
		var vb: Variant = b.get(k, null)
		var v: Variant
		if va == vb:
			v = va
		elif va == vo:
			v = vb
		elif vb == vo:
			v = va
		else:
			var id := cid + "|" + String(k)
			(ctx["conflicts"] as Array).append({"id": id, "where": where, "field": String(k).trim_prefix("@"), "base": vo, "a": va, "b": vb})
			v = vb if String(ctx["choices"].get(id, "a")) == "b" else va
		if v != null:
			out[k] = v
	return out

static func _rec_equal(x: Dictionary, y: Dictionary) -> bool:
	# (Dictionary == compares contents, not insertion order)
	return x.get("f", {}) == y.get("f", {}) and x.get("p", {}) == y.get("p", {})

## A node saved by an older Godot has no unique_id (key "p:<path>"); the same node saved again by 4.6+
## gets one ("u:<id>"). Keys of nodes that only one version knows by path are moved to the unique_id key
## another version uses for that same path, so the merge does not see "deleted + added".
static func _align_node_keys(models: Array) -> void:
	var uid_for_path := {}
	for m in models:
		for key in m["nodes"]:
			if String(key).begins_with("u:"):
				var p := String(m["path_of"][key])
				if not uid_for_path.has(p):
					uid_for_path[p] = key
	for m in models:
		var remap := {}
		for key in m["nodes"]:
			var ks := String(key)
			if ks.begins_with("p:") and uid_for_path.has(ks.substr(2)) and not m["nodes"].has(uid_for_path[ks.substr(2)]):
				remap[ks] = uid_for_path[ks.substr(2)]
		if not remap.is_empty():
			_rekey_nodes(m, remap)

static func _rekey_nodes(m: Dictionary, remap: Dictionary) -> void:
	var nodes := {}
	var path_of := {}
	for key in m["nodes"]:
		var nk: String = remap.get(key, key)
		var rec: Dictionary = m["nodes"][key]
		var pk := String(rec["f"].get("@parent", ""))
		if remap.has(pk):
			rec["f"]["@parent"] = remap[pk]
		nodes[nk] = rec
		path_of[nk] = m["path_of"][key]
	m["nodes"] = nodes
	m["path_of"] = path_of
	var order: Array = []
	for key in m["node_order"]:
		order.append(remap.get(key, key))
	m["node_order"] = order
	var conns := {}
	var conn_order: Array = []
	for ck in m["conn_order"]:
		var rec2: Dictionary = m["conns"][ck]
		for side in ["@from", "@to"]:
			var k := String(rec2["f"].get(side, ""))
			if remap.has(k):
				rec2["f"][side] = remap[k]
		var parts := String(ck).split("|")
		var nck := "%s|%s|%s|%s" % [parts[0], rec2["f"]["@from"], rec2["f"]["@to"], parts[parts.size() - 1]]
		conns[nck] = rec2
		conn_order.append(nck)
	m["conns"] = conns
	m["conn_order"] = conn_order
	var edit := {}
	var edit_order: Array = []
	for ek in m["edit_order"]:
		var nek: String = remap.get(ek, ek)
		edit[nek] = m["edit"][ek]
		edit_order.append(nek)
	m["edit"] = edit
	m["edit_order"] = edit_order

## Merges keyed records ({f: fields, p: props}).
static func _merge_records(o: Dictionary, a: Dictionary, b: Dictionary, kind: String, ctx: Dictionary, is_node: bool) -> Dictionary:
	var out := {}
	for key in _ordered_union([a.keys(), b.keys(), o.keys()]):
		var ina := a.has(key)
		var inb := b.has(key)
		var ino := o.has(key)
		var label := _label(kind, key, a.get(key, b.get(key, o.get(key, {}))))
		if ina and inb:
			var base_rec: Dictionary = o.get(key, {})
			var ra: Dictionary = a[key]
			var rb: Dictionary = b[key]
			var rec := ra.duplicate()
			rec["f"] = _merge_fields(base_rec.get("f", {}), ra.get("f", {}), rb.get("f", {}), "%s|%s|f" % [kind, key], label, ctx)
			if ra.has("p") or rb.has("p"):
				rec["p"] = _merge_fields(base_rec.get("p", {}), ra.get("p", {}), rb.get("p", {}), "%s|%s|p" % [kind, key], label, ctx)
			if is_node and String(ra.get("uid", "")).is_empty():
				rec["uid"] = rb.get("uid", "")
			out[key] = rec
		elif ina or inb:
			var mine := ina
			var rec2: Dictionary = a[key] if ina else b[key]
			if not ino:
				out[key] = rec2   # created by one side only
				continue
			if _rec_equal(rec2, o[key]):
				continue   # deleted by the other side, untouched here: deletion wins
			# deleted by one side, modified by the other: keep it unless the user chooses the deletion
			var id := "%s|%s|del" % [kind, key]
			(ctx["conflicts"] as Array).append({"id": id, "where": label, "field": "(apagado por %s, alterado por %s)" % ["eles" if mine else "você", "você" if mine else "eles"],
				"base": "existe", "a": "alterado" if mine else "apagado", "b": "apagado" if mine else "alterado"})
			var ch := String(ctx["choices"].get(id, ""))
			var delete_it := (ch == "b" and mine) or (ch == "a" and not mine)
			if not delete_it:
				out[key] = rec2
	return out

static func _label(kind: String, key: String, rec: Variant) -> String:
	match kind:
		"node":
			var nm := ""
			if rec is Dictionary and (rec as Dictionary).has("f"):
				nm = String(rec["f"].get("@name", ""))
			return "nó %s" % (nm if not nm.is_empty() else key)
		"sub":
			return "sub-recurso %s" % key
		"conn":
			return "conexão %s" % String(key).get_slice("|", 0)
		"edit":
			return "filhos editáveis"
	return key

## A node kept by the merge whose parent was deleted by the other side: the parent is brought back.
static func _restore_missing_parents(nodes: Dictionary, mo: Dictionary, ma: Dictionary, mb: Dictionary, ctx: Dictionary) -> void:
	var guard := 0
	var changed := true
	while changed and guard < 64:
		guard += 1
		changed = false
		for key in nodes.keys():
			var pk := String(nodes[key]["f"].get("@parent", ""))
			if pk.is_empty() or pk.begins_with("raw:") or nodes.has(pk):
				continue
			for src in [ma, mb, mo]:
				if (src["nodes"] as Dictionary).has(pk):
					nodes[pk] = src["nodes"][pk]
					(ctx["conflicts"] as Array).append({"id": "node|%s|restored" % pk, "where": _label("node", pk, nodes[pk]), "field": "(pai restaurado: um nó novo ficou dentro dele)", "base": "existe", "a": "-", "b": "-"})
					changed = true
					break

## Order of keys: three-way merge of the sequences (my order wins on overlapping moves).
static func _merge_order(o: Array, a: Array, b: Array, keep: Dictionary) -> Array:
	var r := GLCDiff3.merge(PackedStringArray(o), PackedStringArray(a), PackedStringArray(b))
	var out: Array = []
	var seen := {}
	for h in r["hunks"]:
		var seq: Array = []
		match String(h["kind"]):
			"b":
				seq = Array(h["b"])
			"conflict":
				seq = Array(h["a"]) + Array(h["b"])
			_:
				seq = Array(h["a"])
		for k in seq:
			if keep.has(k) and not seen.has(k):
				seen[k] = true
				out.append(k)
	for k in keep:
		if not seen.has(k):
			out.append(k)
	return out

static func _parents_first(order: Array, nodes: Dictionary) -> Array:
	var out: Array = []
	var placed := {}
	var pending := order.duplicate()
	var guard := 0
	while not pending.is_empty() and guard < 100000:
		guard += 1
		var progressed := false
		var rest: Array = []
		for k in pending:
			var pk := String(nodes[k]["f"].get("@parent", ""))
			if pk.is_empty() or pk.begins_with("raw:") or placed.has(pk) or not nodes.has(pk):
				out.append(k)
				placed[k] = true
				progressed = true
			else:
				rest.append(k)
		pending = rest
		if not progressed:
			out.append_array(pending)   # (cycle: cannot happen with a valid tree)
			break
	# the root first
	for i in out.size():
		if String(nodes[out[i]]["f"].get("@parent", "")).is_empty() and i > 0:
			var r: Variant = out[i]
			out.remove_at(i)
			out.push_front(r)
			break
	return out

static func _subs_dependency_order(order: Array, subs: Dictionary) -> Array:
	var deps := {}
	for k in order:
		var d := {}
		for pk in subs[k]["p"]:
			_refs_in(String(subs[k]["p"][pk]), "SubResource", d)
		deps[k] = d
	var out: Array = []
	var placed := {}
	var pending := order.duplicate()
	var guard := 0
	while not pending.is_empty() and guard < 10000:
		guard += 1
		var rest: Array = []
		var progressed := false
		for k in pending:
			var ok := true
			for dk in deps[k]:
				if subs.has(dk) and not placed.has(dk) and dk != k:
					ok = false
			if ok:
				out.append(k)
				placed[k] = true
				progressed = true
			else:
				rest.append(k)
		pending = rest
		if not progressed:
			out.append_array(pending)
			break
	return out

## Relative node path (as written in "parent=") of every node key of the merged tree.
static func _node_paths(nodes: Dictionary) -> Dictionary:
	var paths := {}
	var guard := 0
	var changed := true
	while changed and guard < 512:
		guard += 1
		changed = false
		for k in nodes:
			if paths.has(k):
				continue
			var pk := String(nodes[k]["f"].get("@parent", ""))
			var nm := String(nodes[k]["f"].get("@name", ""))
			if pk.is_empty():
				paths[k] = "."
				changed = true
			elif pk.begins_with("raw:"):
				var rp := pk.substr(4)
				paths[k] = nm if rp == "." else rp + "/" + nm
				changed = true
			elif paths.has(pk):
				var pp := String(paths[pk])
				paths[k] = nm if pp == "." else pp + "/" + nm
				changed = true
	return paths

## Structural sanity of a text scene/resource (used before writing a merge result).
static func validate(text: String) -> String:
	var p := parse(text)
	if not p["ok"]:
		return String(p["error"])
	var ids := {}
	var subs := {}
	var roots := 0
	var paths := {".": true}
	for sec in p["sections"]:
		match String(sec["tag"]):
			"ext_resource":
				var id := unquote(attr(sec, "id"))
				if ids.has(id):
					return "id de recurso externo repetido: " + id
				ids[id] = true
			"sub_resource":
				subs[unquote(attr(sec, "id"))] = true
			"node":
				var par := attr(sec, "parent", "")
				var nm := unquote(attr(sec, "name"))
				if par.is_empty():
					roots += 1
				else:
					var pu := unquote(par)
					paths[nm if pu == "." else pu + "/" + nm] = true
	if (p["sections"] as Array).size() > 0 and String(p["sections"][0]["tag"]) == "gd_scene" and roots != 1:
		return "a cena precisa de exatamente um nó raiz (tem %d)" % roots
	for sec in p["sections"]:
		var raws: Array = []
		for a in sec["attrs"]:
			raws.append(String(a[1]))
		for kv in sec["props"]:
			raws.append(String(kv[1]))
		for raw in raws:
			var e := {}
			_refs_in(raw, "ExtResource", e)
			for id in e:
				if not ids.has(id):
					return "referência a recurso externo inexistente: " + String(id)
			var s := {}
			_refs_in(raw, "SubResource", s)
			for sid in s:
				if not subs.has(sid):
					return "referência a sub-recurso inexistente: " + String(sid)
	return ""

## True when both texts describe the same resource (ignores the machine-local ext_resource ids and order).
static func equivalent(a_text: String, b_text: String) -> bool:
	var pa := parse(a_text)
	var pb := parse(b_text)
	if not (pa["ok"] and pb["ok"]):
		return false
	var ma := model_of(pa)
	var mb := model_of(pb)
	_align_node_keys([ma, mb])
	for k in ["header", "nodes", "sub", "conns", "edit", "resource", "node_order", "header_tag"]:
		if var_to_str(_strip(ma[k])) != var_to_str(_strip(mb[k])):
			return false
	return true

static func _strip(v: Variant) -> Variant:
	if v is Dictionary:
		var out := {}
		var keys: Array = (v as Dictionary).keys()
		keys.sort()
		for k in keys:
			if k == "attr_order" or k == "id":
				continue
			out[k] = _strip(v[k])
		return out
	return v
