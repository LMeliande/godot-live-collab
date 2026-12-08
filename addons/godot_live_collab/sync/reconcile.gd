@tool
class_name GLCReconciler
extends RefCounted
## Conflicts between this machine's files and the session's (offline work on both sides, or two people
## changing the same closed file at the same moment).
##
## A path in conflict is *held*: its local file is left exactly as it is, local edits to it are not sent,
## and new versions from the session are kept aside (staged in res://.godot/glc/objects) instead of being
## written. Nothing is lost while a conflict waits; the session goes on for every other file.
##
## Each conflict gets a proposed result:
##   scenes/resources -> merged per node / property, text -> merged per line, binary -> choose a version.
## A clean merge is applied automatically when "Mesclar automaticamente" is on (default), otherwise the
## person decides in the Conflicts window: mine / theirs / merged / manual edit / later.
## Applying any decision first copies the replaced file to res://.glc_backup/ and records it in the
## history, so every decision can be undone.

signal changed()

var file_sync: GLCFileSync
var store: GLCSyncStore
var auto_merge: bool = true
## func(path) -> void : save the editor's copy of this file (open scene / script) before it is replaced
var before_apply: Callable = Callable()
## func(path) -> void : reload the editor's copy after the file was replaced on disk
var after_apply: Callable = Callable()

## path -> {path, kind, base, local, remote, who, t, state, method, clean, items, text, error, choices, note}
##   state: "fetching" (waiting for their version) | "ready" | "pushing" (decision sent, waiting for the host)
var conflicts: Dictionary = {}
var _merges: Dictionary = {}   # path -> last GLCFileMerger result (not persisted: recomputed)

func _init(p_file_sync: GLCFileSync, p_store: GLCSyncStore) -> void:
	file_sync = p_file_sync
	store = p_store

func clear() -> void:
	conflicts.clear()
	_merges.clear()
	_tmp_objects.clear()   # (staged versions are in the object store; nothing is kept pinned in memory)
	changed.emit()

func count() -> int:
	return conflicts.size()

func is_held(path: String) -> bool:
	return conflicts.has(path)

## Hashes that must survive the object store garbage collection.
func kept_hashes() -> Dictionary:
	var k := {}
	for c in conflicts.values():
		for f in ["base", "local", "remote"]:
			if not String(c[f]).is_empty():
				k[String(c[f])] = true
	return k

# ====================================================================== entering a conflict

## `item`: {path, kind, base, local, remote}; `who`: name of whoever made the other version.
func add(item: Dictionary, who: String, from_peer: int = 1) -> void:
	var path := String(item["path"])
	var c: Dictionary = conflicts.get(path, {})
	var fresh := c.is_empty()
	if fresh:
		c = {"path": path, "t": int(Time.get_unix_time_from_system()), "choices": {}, "note": ""}
		conflicts[path] = c
	c["kind"] = String(item.get("kind", "both_modified"))
	c["base"] = String(item.get("base", store.base_of(path)))
	c["local"] = String(item.get("local", ""))
	c["remote"] = String(item.get("remote", ""))
	c["who"] = who
	c["from"] = from_peer
	if fresh:
		GLCLog.warn("conflito", "%s: %s" % [path.trim_prefix("res://"), GLCReconcilePlan.describe(c["kind"])])
	_refresh(path)

## Our version moved while the conflict waits (you kept editing): the proposal is recomputed.
func note_local_change(path: String, hash: String) -> void:
	var c: Dictionary = conflicts.get(path, {})
	if c.is_empty() or String(c["local"]) == hash:
		return
	c["local"] = hash
	if String(c["state"]) == "pushing":
		c["state"] = "ready"
	_refresh(path)

func note_local_delete(path: String) -> void:
	note_local_change(path, "")

## A newer version arrived from the session while the conflict waits.
func note_remote_change(path: String, hash: String, from_peer: int) -> void:
	var c: Dictionary = conflicts.get(path, {})
	if c.is_empty():
		return
	if String(c["remote"]) == hash and String(c["state"]) != "pushing":
		return
	var old := String(c["remote"])
	if old != hash and old != String(c["base"]) and old != String(c["local"]):
		_tmp_objects.erase(old)   # superseded version: no longer needed in memory
	c["remote"] = hash
	c["from"] = from_peer
	c["state"] = "fetching"
	if String(c["local"]) == hash:
		_finish(path, hash, "as duas versões ficaram iguais")
		return
	_refresh(path)

## The host refused our decision (it changed the file again meanwhile): decide again against its version.
func note_rejected(path: String, remote_hash: String) -> void:
	var c: Dictionary = conflicts.get(path, {})
	if c.is_empty():
		return
	c["remote"] = remote_hash
	c["state"] = "fetching"
	c["note"] = "o host mudou o arquivo de novo enquanto você decidia; revise a nova versão"
	_refresh(path)

## The host accepted our version `hash` of `path` (or its deletion when hash == "").
func note_accepted(path: String, hash: String) -> void:
	if not conflicts.has(path):
		return
	var c: Dictionary = conflicts[path]
	if String(c["state"]) == "pushing":
		_finish(path, hash, "")
	elif String(c["base"]) != hash:
		# accepted, but a newer version from the session already arrived: that one is merged against
		# what was accepted (the closest common version), not against an older base
		c["base"] = hash
		_refresh(path)

## True when incoming bytes for `path` / `hash` must be kept aside instead of written.
func wants_staged(path: String, hash: String) -> bool:
	var c: Dictionary = conflicts.get(path, {})
	return not c.is_empty() and String(c["remote"]) == hash

## Their version of a held file arrived (asked for, or a newer one sent by the session).
func on_staged(path: String, hash: String, bytes: PackedByteArray, from_peer: int = 1) -> void:
	store.put_object(hash, bytes)
	_tmp_objects[hash] = bytes   # (kept in memory too: the store may refuse to write)
	if not conflicts.has(path):
		return
	if String(conflicts[path]["remote"]) == hash:
		_refresh(path)
	else:
		note_remote_change(path, hash, from_peer)

var _tmp_objects: Dictionary = {}

func _bytes_of(hash: String) -> Variant:
	if hash.is_empty():
		return PackedByteArray()
	if hash == GLCFileMerger.EMPTY_SHA:
		return PackedByteArray()
	if _tmp_objects.has(hash):
		return _tmp_objects[hash]
	var b := store.get_object(hash)
	if not b.is_empty():
		return b
	return null   # unknown

func _local_bytes(c: Dictionary) -> Variant:
	var path := String(c["path"])
	if String(c["local"]).is_empty():
		return PackedByteArray()
	if FileAccess.file_exists(path):
		var b := FileAccess.get_file_as_bytes(path)
		if GLCSyncStore.sha256(b) == String(c["local"]):
			return b
	return _bytes_of(String(c["local"]))

# ====================================================================== proposal

func _refresh(path: String) -> void:
	var c: Dictionary = conflicts.get(path, {})
	if c.is_empty():
		return
	var theirs: Variant = _bytes_of(String(c["remote"]))
	if theirs == null:
		c["state"] = "fetching"
		file_sync.fetch_for_conflict(path, String(c["remote"]), int(c.get("from", 1)))
		changed.emit()
		return
	if String(c.get("state", "")) != "pushing":
		c["state"] = "ready"
	var mine: Variant = _local_bytes(c)
	var base: Variant = _bytes_of(String(c["base"]))
	c["method"] = "binary"
	c["clean"] = false
	c["items"] = []
	c["text"] = ""
	c["error"] = ""
	if String(c["local"]).is_empty() or String(c["remote"]).is_empty():
		c["method"] = "delete"
	elif mine != null and _equivalent(path, mine, theirs):
		# same content written differently (line endings, ids / order Godot picks when saving): no conflict
		_finish(path, String(c["local"]), "as duas versões são equivalentes")
		return
	elif mine != null:
		var no_base := base == null
		var r := GLCFileMerger.merge(path, base if base != null else PackedByteArray(), mine, theirs, c.get("choices", {}),
			"", String(c.get("who", "host")))
		_merges[path] = r
		c["method"] = r["method"]
		c["clean"] = bool(r["clean"]) and not no_base
		c["items"] = r["items"]
		c["text"] = r["text"]
		c["error"] = r["error"] if not no_base else "sem versão comum guardada: a mesclagem trata tudo como adicionado pelos dois"
	changed.emit()
	if auto_merge and c["clean"] and String(c["kind"]) in ["both_modified", "concurrent"] and String(c["state"]) == "ready":
		resolve(path, "merged")

static func _equivalent(path: String, a: PackedByteArray, b: PackedByteArray) -> bool:
	if not (GLCDiff3.is_text(a) and GLCDiff3.is_text(b)):
		return false
	var ta := a.get_string_from_utf8().replace("\r\n", "\n")
	var tb := b.get_string_from_utf8().replace("\r\n", "\n")
	if ta == tb:
		return true
	if GLCProtocol.ext_of(path) in GLCFileMerger.SCENE_EXTS:
		return GLCTextResource.equivalent(ta, tb)
	return false

# ====================================================================== decisions

## choice: "mine" | "theirs" | "merged" | "manual" (with `text`).
## Returns "" when applied (or sent), otherwise why it could not be done.
func resolve(path: String, choice: String, text: String = "") -> String:
	var c: Dictionary = conflicts.get(path, {})
	if c.is_empty():
		return "não há conflito em " + path
	if String(c["state"]) == "fetching" and choice != "mine":
		return "a versão do host ainda está chegando"
	# the editor's copy goes to disk first, so what you see is what is merged / replaced
	if before_apply.is_valid():
		before_apply.call(path)
	var now_local := file_sync.disk_hash(path)
	if now_local != String(c["local"]):
		note_local_change(path, now_local)
		if not conflicts.has(path):
			return ""   # (the new local version settled it)
		if choice != "theirs":
			return "o arquivo mudou desde a revisão; a proposta foi atualizada, confira de novo"
	match choice:
		"theirs":
			return _apply_theirs(c)
		"mine":
			return _apply_bytes(c, null, "mantida a sua versão")
		"merged":
			if c["method"] == "binary" or c["method"] == "delete":
				return "não há mesclagem possível para este arquivo; escolha uma versão"
			var r: Dictionary = _merges.get(path, {})
			if not GLCFileMerger.fully_chosen(r, c.get("choices", {})):
				return "ainda há trechos em conflito sem escolha"
			return _apply_bytes(c, String(c["text"]).to_utf8_buffer(), "mesclagem aplicada" + (" (automática)" if c["clean"] and auto_merge else ""))
		"manual":
			if GLCDiff3.has_markers(text):
				return "o texto ainda tem marcadores de conflito (<<<<<<< ======= >>>>>>>)"
			if GLCProtocol.ext_of(path) in GLCFileMerger.SCENE_EXTS:
				var v := GLCTextResource.validate(text)
				if not v.is_empty():
					return "o texto não é uma cena/recurso válido: " + v
			return _apply_bytes(c, text.to_utf8_buffer(), "edição manual aplicada")
	return "escolha desconhecida: " + choice

## Per-conflict choice inside a merge (scene field id or text hunk index -> "a" | "b" | "ab" | "ba").
func set_choice(path: String, id: Variant, which: String) -> void:
	var c: Dictionary = conflicts.get(path, {})
	if c.is_empty():
		return
	(c["choices"] as Dictionary)[id] = which
	_refresh(path)

func merge_result(path: String) -> Dictionary:
	return _merges.get(path, {})

func resolve_all(choice: String) -> Array:
	var errors: Array = []
	for path in conflicts.keys():
		var c: Dictionary = conflicts.get(path, {})
		if c.is_empty() or String(c["state"]) == "pushing":
			continue
		var ch := choice
		if choice == "merged" and not bool(c.get("clean", false)):
			continue   # only the clean ones
		var e := resolve(path, ch)
		if not e.is_empty():
			errors.append("%s: %s" % [path.get_file(), e])
	return errors

func _apply_theirs(c: Dictionary) -> String:
	var path := String(c["path"])
	if String(c["remote"]).is_empty():
		var bk := file_sync.delete_local(path)
		if bk == "!":
			return "não foi possível apagar o arquivo (backup falhou)"
		store.erase_base(path)
		store.add_history(path, "conflito: usada a versão do host (apagado)", String(c["who"]), bk)
		_done(path)
		if after_apply.is_valid():
			after_apply.call(path)
		return ""
	var theirs: Variant = _bytes_of(String(c["remote"]))
	if theirs == null:
		return "a versão do host não está disponível"
	var bk2 := file_sync.write_local(path, theirs)
	if bk2 == "!":
		return "não foi possível gravar o arquivo"
	store.set_base(path, String(c["remote"]), theirs)
	store.add_history(path, "conflito: usada a versão de " + String(c["who"]), GLCReconcilePlan.describe(String(c["kind"])), bk2)
	_done(path)
	if after_apply.is_valid():
		after_apply.call(path)
	return ""

## Writes `bytes` (null = keep the local file as it is) and sends it to the session, based on their version.
func _apply_bytes(c: Dictionary, bytes: Variant, what: String) -> String:
	var path := String(c["path"])
	var bk := ""
	if bytes != null:
		bk = file_sync.write_local(path, bytes)
		if bk == "!":
			return "não foi possível gravar o arquivo"
		if after_apply.is_valid():
			after_apply.call(path)
	var h := file_sync.disk_hash(path)
	c["local"] = h
	if h == String(c["remote"]):
		store.set_base(path, h)
		store.add_history(path, "conflito: " + what, "igual à versão do host", bk)
		_done(path)
		return ""
	c["state"] = "pushing"
	c["note"] = ""
	store.add_history(path, "conflito: " + what, "enviado à sessão", bk)
	if h.is_empty():
		file_sync.push_delete(path, String(c["remote"]))
	else:
		file_sync.push_file(path, String(c["remote"]))
	changed.emit()
	return ""

func _finish(path: String, hash: String, why: String) -> void:
	if hash.is_empty():
		store.erase_base(path)
	else:
		store.set_base(path, hash)
	if not why.is_empty():
		store.add_history(path, "conflito resolvido", why)
	_done(path)

func _done(path: String) -> void:
	var c: Dictionary = conflicts.get(path, {})
	for f in ["base", "local", "remote"]:
		_tmp_objects.erase(String(c.get(f, "")))
	conflicts.erase(path)
	_merges.erase(path)
	GLCLog.info("conflito", "resolvido: " + path.trim_prefix("res://"))
	changed.emit()
	file_sync.on_conflict_closed(path)
