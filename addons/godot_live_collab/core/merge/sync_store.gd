@tool
class_name GLCSyncStore
extends RefCounted
## What this machine last agreed on with the group ("sync base"), kept between sessions in
## res://.godot/glc/ (machine-local: .godot is never synchronized nor committed).
##
## * base:     path -> sha256 of the version both sides had the last time they were in sync
## * objects/: the content of those versions for text files (compressed, content-addressed), so a
##             three-way merge has the common ancestor available next time
## * settings: project setting -> stable hash of its value at the last sync
## * history:  the last reconcile / conflict decisions, each with the backup that can undo it
##
## Writes are cheap and batched: the JSON index is saved at most every few seconds and at session end.

const DIR := "res://.godot/glc"
const INDEX := "res://.godot/glc/sync_base.json"
const OBJECTS := "res://.godot/glc/objects"
const HISTORY := "res://.godot/glc/history.json"
const FORMAT := 1
const MERGE_MAX_BYTES := 2 * 1024 * 1024
const TEXT_EXTS := ["gd", "cs", "gdshader", "gdshaderinc", "shader", "glsl", "tscn", "tres", "txt", "md", "json",
	"cfg", "ini", "csv", "xml", "html", "htm", "css", "js", "yml", "yaml", "toml", "po", "pot", "gdextension",
	"gdignore", "svg", "tsv", "lua", "py", "c", "h", "cpp", "hpp", "rst"]
const HISTORY_MAX := 300
const SAVE_DELAY_MS := 3000

var base: Dictionary = {}          # path -> hash
var settings: Dictionary = {}      # setting -> stable hash
var history: Array = []            # [{t, path, action, detail, backup}]
## Project settings changed here and on the host, waiting for a decision: name -> {mine (var_to_str),
## mine_default, host (text), who, t, backup}
var pending_settings: Dictionary = {}
## True once this machine has synchronized this project at least once (a base exists).
var has_base: bool = false
var root: String = DIR             # (tests use another folder)

var _dirty: bool = false
var _hist_dirty: bool = false
var _save_at_ms: int = 0

func _init(p_root: String = DIR) -> void:
	root = p_root

func _index_path() -> String:
	return root + "/sync_base.json"

func _objects_dir() -> String:
	return root + "/objects"

func _history_path() -> String:
	return root + "/history.json"

# ------------------------------------------------------------------ persistence

func load_state() -> void:
	base.clear()
	settings.clear()
	history.clear()
	pending_settings.clear()
	has_base = false
	var ip := _index_path()
	if FileAccess.file_exists(ip):
		var v: Variant = JSON.parse_string(FileAccess.get_file_as_string(ip))
		if v is Dictionary and int(v.get("format", 0)) == FORMAT:
			base = v.get("files", {})
			settings = v.get("settings", {})
			pending_settings = v.get("pending_settings", {}) if v.get("pending_settings", {}) is Dictionary else {}
			has_base = bool(v.get("synced", false))
		elif v != null:
			GLCLog.warn("merge", "base de sincronização em formato desconhecido; será recriada")
	var hp := _history_path()
	if FileAccess.file_exists(hp):
		var h: Variant = JSON.parse_string(FileAccess.get_file_as_string(hp))
		if h is Array:
			history = h

func save_state(force: bool = false) -> void:
	if not (_dirty or _hist_dirty):
		return
	if not force and Time.get_ticks_msec() < _save_at_ms:
		return
	DirAccess.make_dir_recursive_absolute(root)
	if _dirty:
		_dirty = false
		_atomic_write(_index_path(), JSON.stringify({"format": FORMAT, "synced": has_base, "files": base,
			"settings": settings, "pending_settings": pending_settings, "saved": Time.get_unix_time_from_system()}))
	if _hist_dirty:
		_hist_dirty = false
		_atomic_write(_history_path(), JSON.stringify(history))

func _atomic_write(path: String, text: String) -> void:
	var tmp := path + ".tmp"
	var f := FileAccess.open(tmp, FileAccess.WRITE)
	if f == null:
		GLCLog.error("merge", "não foi possível gravar %s (%s)" % [path, error_string(FileAccess.get_open_error())], "store-write")
		return
	f.store_string(text)
	f.close()
	if FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)
	DirAccess.rename_absolute(tmp, path)

func _touch() -> void:
	_dirty = true
	if _save_at_ms <= Time.get_ticks_msec():
		_save_at_ms = Time.get_ticks_msec() + SAVE_DELAY_MS

## Call regularly: saves the index a few seconds after the last change.
func process() -> void:
	if (_dirty or _hist_dirty) and Time.get_ticks_msec() >= _save_at_ms:
		save_state(true)

# ------------------------------------------------------------------ base

## The file `path` is now in sync with the group at version `hash`. `bytes` (optional) is its content;
## text files keep a copy as the ancestor of future merges.
func set_base(path: String, hash: String, bytes: Variant = null) -> void:
	if hash.is_empty():
		return
	if String(base.get(path, "")) != hash:
		base[path] = hash
		_touch()
	if is_mergeable(path) and not has_object(hash):
		var b: PackedByteArray
		if bytes is PackedByteArray:
			b = bytes
		elif FileAccess.file_exists(path) and FileAccess.get_size(path) <= MERGE_MAX_BYTES:
			b = FileAccess.get_file_as_bytes(path)
		if b.size() <= MERGE_MAX_BYTES and not b.is_empty() and sha256(b) == hash:
			put_object(hash, b)

func erase_base(path: String) -> void:
	if base.has(path):
		base.erase(path)
		_touch()

func base_of(path: String) -> String:
	return String(base.get(path, ""))

## A whole synchronization finished: from now on differences can be told apart from changes.
func mark_synced() -> void:
	if not has_base:
		has_base = true
		_touch()

func set_setting_base(name: String, h: int) -> void:
	if int(settings.get(name, 0)) != h or not settings.has(name):
		settings[name] = h
		_touch()

func set_pending_setting(name: String, entry: Dictionary) -> void:
	pending_settings[name] = entry
	_touch()

func erase_pending_setting(name: String) -> void:
	if pending_settings.has(name):
		pending_settings.erase(name)
		_touch()

func erase_setting_base(name: String) -> void:
	if settings.has(name):
		settings.erase(name)
		_touch()

# ------------------------------------------------------------------ objects (ancestors for merges)

static func sha256(bytes: PackedByteArray) -> String:
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	ctx.update(bytes)
	return ctx.finish().hex_encode()


static func is_mergeable(path: String) -> bool:
	return GLCProtocol.ext_of(path) in TEXT_EXTS

func _object_path(hash: String) -> String:
	return "%s/%s/%s" % [_objects_dir(), hash.substr(0, 2), hash]

func has_object(hash: String) -> bool:
	return not hash.is_empty() and FileAccess.file_exists(_object_path(hash))

func put_object(hash: String, bytes: PackedByteArray) -> void:
	if hash.is_empty() or has_object(hash):
		return
	var p := _object_path(hash)
	DirAccess.make_dir_recursive_absolute(p.get_base_dir())
	var f := FileAccess.open(p, FileAccess.WRITE)
	if f == null:
		GLCLog.warn("merge", "não foi possível guardar a versão base de um arquivo (%s)" % error_string(FileAccess.get_open_error()), "store-obj")
		return
	f.store_32(bytes.size())
	f.store_buffer(bytes.compress(FileAccess.COMPRESSION_ZSTD))
	f.close()

## Content of a stored version (empty PackedByteArray when unknown).
func get_object(hash: String) -> PackedByteArray:
	if not has_object(hash):
		return PackedByteArray()
	var f := FileAccess.open(_object_path(hash), FileAccess.READ)
	if f == null:
		return PackedByteArray()
	var n := f.get_32()
	var data := f.get_buffer(f.get_length() - 4)
	f.close()
	var out := data.decompress(n, FileAccess.COMPRESSION_ZSTD)
	if out.size() != n or sha256(out) != hash:
		GLCLog.warn("merge", "cópia base corrompida descartada", "store-corrupt")
		DirAccess.remove_absolute(_object_path(hash))
		return PackedByteArray()
	return out

## Deletes stored versions nobody refers to any more (`keep`: extra hashes still needed, e.g. conflicts).
## Cheap when there is little garbage; meant for session start / end.
func collect_garbage(keep: Dictionary = {}) -> int:
	var live := {}
	for p in base:
		live[String(base[p])] = true
	for h in keep:
		live[String(h)] = true
	var removed := 0
	var od := _objects_dir()
	if not DirAccess.dir_exists_absolute(od):
		return 0
	for sub in DirAccess.get_directories_at(od):
		var sd := od + "/" + sub
		for f in DirAccess.get_files_at(sd):
			if not live.has(f):
				DirAccess.remove_absolute(sd + "/" + f)
				removed += 1
	return removed

# ------------------------------------------------------------------ history

## Records a decision. `backup`: res:// path of the copy that undoes it ("" when there is nothing to undo).
func add_history(path: String, action: String, detail: String, backup: String = "") -> void:
	history.append({"t": int(Time.get_unix_time_from_system()), "path": path, "action": action, "detail": detail, "backup": backup})
	if history.size() > HISTORY_MAX:
		history = history.slice(history.size() - HISTORY_MAX)
	_hist_dirty = true
	if _save_at_ms <= Time.get_ticks_msec():
		_save_at_ms = Time.get_ticks_msec() + SAVE_DELAY_MS
