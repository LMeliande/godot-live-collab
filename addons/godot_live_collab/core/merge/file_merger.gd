@tool
class_name GLCFileMerger
extends RefCounted
## Three-way merge of one file, choosing the strategy from its type:
##   .tscn / .tres        -> GLCTextResource (per node / per property; ids of external resources rebuilt)
##   other text files     -> GLCDiff3 (per line)
##   binary files         -> no merge: one of the versions must be chosen
##
##   var r := GLCFileMerger.merge(path, base_bytes, mine_bytes, theirs_bytes)
##   r.method    "scene" | "text" | "binary"
##   r.clean     true: r.text can be used as is
##   r.text      merged text (scene: conflicts resolved with `choices`, default mine; text: conflict markers)
##   r.items     conflicts to show: [{id, where, field, base, a, b}]
##   r.error     why a structured merge fell back to a line merge ("" otherwise)

const SCENE_EXTS := ["tscn", "tres"]
const EMPTY_SHA := "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

static func is_text_bytes(b: PackedByteArray) -> bool:
	return GLCDiff3.is_text(b)

## `choices`: scene -> {conflict id: "a" | "b"}; text -> {hunk index: "a" | "b" | "ab" | "ba"}.
static func merge(path: String, base: PackedByteArray, mine: PackedByteArray, theirs: PackedByteArray, choices: Dictionary = {}, label_a: String = "seu", label_b: String = "deles") -> Dictionary:
	# only known text formats are merged: a binary file must never get text (or conflict markers) mixed in
	if not GLCSyncStore.is_mergeable(path) or not (is_text_bytes(mine) and is_text_bytes(theirs) and is_text_bytes(base)):
		return {"method": "binary", "clean": false, "text": "", "items": [], "error": ""}
	var bt := base.get_string_from_utf8()
	var mt := mine.get_string_from_utf8()
	var tt := theirs.get_string_from_utf8()
	var err := ""
	if GLCProtocol.ext_of(path) in SCENE_EXTS:
		var r := GLCTextResource.merge(bt, mt, tt, choices)
		if r["ok"]:
			var text := String(r["text"])
			if mt.contains("\r\n"):
				text = text.replace("\n", "\r\n")
			var v := GLCTextResource.validate(text)
			if v.is_empty():
				return {"method": "scene", "clean": r["clean"], "text": text, "items": r["conflicts"], "error": ""}
			err = "resultado estrutural inválido (%s); usando mesclagem por linhas" % v
		else:
			err = String(r["error"])
	var t := GLCDiff3.merge_text(bt, mt, tt, label_a, label_b)
	var items: Array = []
	var ci := 0
	for h in t["hunks"]:
		if h["kind"] == "conflict":
			items.append({"id": ci, "where": "linhas", "field": "trecho %d" % (ci + 1), "base": "\n".join(h["base"]), "a": "\n".join(h["a"]), "b": "\n".join(h["b"])})
			ci += 1
	var out := String(t["text"]) if choices.is_empty() else GLCDiff3.render_text(t, choices, label_a, label_b)
	return {"method": "text", "clean": t["clean"], "text": out, "items": items, "error": err, "hunks": t["hunks"], "crlf": t["crlf"]}

## True when every conflict of a merge result has a choice (the text can be written).
static func fully_chosen(r: Dictionary, choices: Dictionary) -> bool:
	if r.get("clean", false):
		return true
	if String(r.get("method", "")) == "binary":
		return false
	for it in r.get("items", []):
		if not choices.has(it["id"]):
			return false
	return true
