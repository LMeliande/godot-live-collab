@tool
class_name GLCDiff3
extends RefCounted
## Line diff (Myers) and three-way merge (diff3) for text files.
##
##   var r := GLCDiff3.merge_text(base, mine, theirs)
##   r.clean   -> true when no hunk changed the same lines in different ways
##   r.text    -> merged text (with conflict markers where r.clean is false)
##   r.hunks   -> [{kind, base, a, b}] kind: "same" | "a" | "b" | "both" | "conflict"
##                (a = mine, b = theirs; the arrays hold lines)
## `render(hunks, choices)` rebuilds the text with a choice per conflict hunk ("a", "b", "ab", "ba").
##
## The same algorithm merges any sequence of strings (e.g. the order of nodes in a scene).

## Edits with more differences than this fall back to "everything changed" (keeps memory bounded).
const MAX_EDIT_DISTANCE := 3000
const MARK_A := "<<<<<<< seu"
const MARK_BASE := "||||||| base"
const MARK_SEP := "======="
const MARK_B := ">>>>>>> deles"

# ------------------------------------------------------------------ text helpers

## True when the bytes look like text (no NUL byte anywhere, decodes as UTF-8).
static func is_text(bytes: PackedByteArray) -> bool:
	if bytes.is_empty():
		return true
	if bytes.has(0):
		return false
	var s := bytes.get_string_from_utf8()
	return not s.is_empty()

static func split_lines(text: String) -> PackedStringArray:
	return text.replace("\r\n", "\n").split("\n", true)

static func uses_crlf(text: String) -> bool:
	return text.contains("\r\n")

# ------------------------------------------------------------------ Myers diff

## Index pairs [i, j] (ascending) of a longest common subsequence of `a` and `b`.
static func lcs_pairs(a: PackedStringArray, b: PackedStringArray) -> Array:
	var n := a.size()
	var m := b.size()
	var pre := 0
	while pre < n and pre < m and a[pre] == b[pre]:
		pre += 1
	var suf := 0
	while suf < n - pre and suf < m - pre and a[n - 1 - suf] == b[m - 1 - suf]:
		suf += 1
	var pairs: Array = []
	for i in pre:
		pairs.append([i, i])
	pairs.append_array(_myers(a, b, pre, n - suf, pre, m - suf))
	for k in suf:
		pairs.append([n - suf + k, m - suf + k])
	return pairs

static func _myers(a: PackedStringArray, b: PackedStringArray, a0: int, a1: int, b0: int, b1: int) -> Array:
	var n := a1 - a0
	var m := b1 - b0
	if n <= 0 or m <= 0:
		return []
	var max_d := mini(n + m, MAX_EDIT_DISTANCE)
	var off := max_d + 1
	var v := PackedInt32Array()
	v.resize(2 * max_d + 3)
	v.fill(0)
	var trace: Array = []     # trace[d] = v[-d-1 .. d+1] BEFORE step d
	var found := false
	for d in range(0, max_d + 1):
		trace.append(v.slice(off - d - 1, off + d + 2))
		var k := -d
		while k <= d:
			var x: int
			if k == -d or (k != d and v[off + k - 1] < v[off + k + 1]):
				x = v[off + k + 1]
			else:
				x = v[off + k - 1] + 1
			var y := x - k
			while x < n and y < m and a[a0 + x] == b[b0 + y]:
				x += 1
				y += 1
			v[off + k] = x
			if x >= n and y >= m:
				found = true
				break
			k += 2
		if found:
			break
	if not found:
		return []   # too different: no common lines (the merge reports a conflict, nothing is lost)
	var pairs: Array = []
	var x2 := n
	var y2 := m
	for d in range(trace.size() - 1, -1, -1):
		var vt: PackedInt32Array = trace[d]
		var base := d + 1          # vt index of k = 0
		var k2 := x2 - y2
		var prev_k: int
		if k2 == -d or (k2 != d and vt[base + k2 - 1] < vt[base + k2 + 1]):
			prev_k = k2 + 1
		else:
			prev_k = k2 - 1
		var prev_x: int = vt[base + prev_k] if d > 0 else 0
		var prev_y := prev_x - prev_k
		if d == 0:
			prev_x = 0
			prev_y = 0
		while x2 > prev_x and y2 > prev_y:
			pairs.append([a0 + x2 - 1, b0 + y2 - 1])
			x2 -= 1
			y2 -= 1
		x2 = prev_x
		y2 = prev_y
	pairs.reverse()
	return pairs

# ------------------------------------------------------------------ three-way merge

## Merges two edited versions of `base`. Works on any sequences of strings.
static func merge(base: PackedStringArray, a: PackedStringArray, b: PackedStringArray) -> Dictionary:
	var ma := {}
	for p in lcs_pairs(base, a):
		ma[int(p[0])] = int(p[1])
	var mb := {}
	for p in lcs_pairs(base, b):
		mb[int(p[0])] = int(p[1])
	var hunks: Array = []
	var o := 0
	var ia := 0
	var ib := 0
	var nb := base.size()
	var same_run := PackedStringArray()
	while true:
		# stable line: the same base line is kept by both sides at the current positions
		if o < nb and ma.get(o, -1) == ia and mb.get(o, -1) == ib:
			same_run.append(base[o])
			o += 1
			ia += 1
			ib += 1
			continue
		# next base line kept by both sides
		var i := o
		while i < nb and not (ma.has(i) and mb.has(i) and int(ma[i]) >= ia and int(mb[i]) >= ib):
			i += 1
		var ea: int = int(ma[i]) if i < nb else a.size()
		var eb: int = int(mb[i]) if i < nb else b.size()
		var cb := base.slice(o, i)
		var ca := a.slice(ia, ea)
		var cbb := b.slice(ib, eb)
		if not cb.is_empty() or not ca.is_empty() or not cbb.is_empty():
			if not same_run.is_empty():
				hunks.append({"kind": "same", "base": same_run, "a": same_run, "b": same_run})
				same_run = PackedStringArray()
			hunks.append(_classify(cb, ca, cbb))
		o = i
		ia = ea
		ib = eb
		if i >= nb:
			break
	if not same_run.is_empty():
		hunks.append({"kind": "same", "base": same_run, "a": same_run, "b": same_run})
	var conflicts := 0
	for h in hunks:
		if h["kind"] == "conflict":
			conflicts += 1
	return {"clean": conflicts == 0, "conflicts": conflicts, "hunks": hunks}

static func _classify(base: PackedStringArray, a: PackedStringArray, b: PackedStringArray) -> Dictionary:
	var kind := "conflict"
	if a == base:
		kind = "b"
	elif b == base:
		kind = "a"
	elif a == b:
		kind = "both"
	return {"kind": kind, "base": base, "a": a, "b": b}

## Merged lines. `choices`: conflict index (0, 1, ...) -> "a" | "b" | "ab" | "ba"; unresolved conflicts get
## conflict markers (only for display / manual editing, never written to a project file silently).
static func render_lines(hunks: Array, choices: Dictionary = {}, label_a: String = "", label_b: String = "") -> PackedStringArray:
	var out := PackedStringArray()
	var ci := 0
	for h in hunks:
		match String(h["kind"]):
			"same", "a", "both":
				out.append_array(h["a"])
			"b":
				out.append_array(h["b"])
			_:
				var c := String(choices.get(ci, ""))
				match c:
					"a":
						out.append_array(h["a"])
					"b":
						out.append_array(h["b"])
					"ab":
						out.append_array(h["a"])
						out.append_array(h["b"])
					"ba":
						out.append_array(h["b"])
						out.append_array(h["a"])
					_:
						out.append(MARK_A + ("" if label_a.is_empty() else " (" + label_a + ")"))
						out.append_array(h["a"])
						out.append(MARK_BASE)
						out.append_array(h["base"])
						out.append(MARK_SEP)
						out.append_array(h["b"])
						out.append(MARK_B + ("" if label_b.is_empty() else " (" + label_b + ")"))
				ci += 1
	return out

## Three-way merge of text files. Line endings follow `mine` (CRLF stays CRLF).
static func merge_text(base: String, mine: String, theirs: String, label_a: String = "", label_b: String = "") -> Dictionary:
	var crlf := uses_crlf(mine)
	var r := merge(split_lines(base), split_lines(mine), split_lines(theirs))
	r["text"] = join_lines(render_lines(r["hunks"], {}, label_a, label_b), crlf)
	r["crlf"] = crlf
	return r

static func join_lines(lines: PackedStringArray, crlf: bool = false) -> String:
	return ("\r\n" if crlf else "\n").join(lines)

static func render_text(r: Dictionary, choices: Dictionary, label_a: String = "", label_b: String = "") -> String:
	return join_lines(render_lines(r["hunks"], choices, label_a, label_b), bool(r.get("crlf", false)))

## True if the text still contains conflict markers left by `render_lines`.
static func has_markers(text: String) -> bool:
	for l in split_lines(text):
		if l.begins_with(MARK_A) or l == MARK_SEP or l.begins_with(MARK_B) or l == MARK_BASE:
			return true
	return false
