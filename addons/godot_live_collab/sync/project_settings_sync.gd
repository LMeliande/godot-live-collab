@tool
class_name GLCProjectSettingsSync
extends RefCounted
## Keeps the shared project configuration identical: Input Map, Autoloads, display, physics, layers,
## global groups... (see PREFIXES). Every change is replicated, and project.godot is saved a moment
## later so the file on disk follows too.
## Editor plugins (`editor_plugins/`) are deliberately NOT synchronized.
##
## Joining merges per setting, against the values both sides had at the last synchronization (kept in
## the sync store):
##   changed only here    -> kept and sent to the session (an input action added offline survives);
##   changed only on host -> the host's value;
##   changed on both      -> the host's value for now (the session needs one); your value is kept as a
##                           pending decision (Live Collab ▸ Conflitos: keep yours / use the host's) and
##                           in the backup of project.godot;
##   never synchronized   -> the host's values (first join), with the same backup.

## Pending decisions changed (settings changed on both sides).
signal conflicts_changed()

const OP_SET := "p.set"
const PREFIXES := [
	"application/", "display/", "rendering/", "physics/", "input/", "layer_names/", "audio/",
	"autoload/", "global_group/", "gui/", "internationalization/", "debug/", "navigation/",
	"shader_globals/", "xr/", "dotnet/",
]
const SAVE_DELAY_MS := 1500

var session: GLCSessionManager
var plugin: EditorPlugin
var codec: GLCPropertyResourceSync = GLCPropertyResourceSync.new()
var enabled: bool = true

## Per-machine record of the settings at the last synchronization (set by the plugin: file_sync.store).
var store: GLCSyncStore = null
## func(path) -> String : keeps a copy of a file before it changes (backup path, "" if it failed)
var backup: Callable = Callable()
## Result of the last join merge (tests / diagnostics): {taken, kept, both, backup}
var last_merge: Dictionary = {}
## Settings changed here AND on the host while apart: name -> {name, mine (your value, null = default),
## mine_default, host (text), who, t, backup}. Kept in the sync store until you decide.
var conflicts: Dictionary = {}

const DEFAULT_MARK := "<default>"

var _hashes: Dictionary = {}
var _applying: int = 0
var _save_at_ms: int = 0
var _started: bool = false
var _names_cache: Array = []

## Minimal "binding" for the codec: project settings only contain embedded resources (InputEvents...).
class Ctx extends RefCounted:
	var _by_iid: Dictionary = {}
	var _refs: Dictionary = {}
	func uid_of_node(_n: Node) -> String:
		return ""
	func node_of_uid(_u: String) -> Node:
		return null
	func ruid_of(r: Resource) -> String:
		var u: String = _by_iid.get(r.get_instance_id(), "")
		if u.is_empty():
			u = GLCProtocol.new_uid()
			_by_iid[r.get_instance_id()] = u
			_refs[u] = r
		return u
	func resource_of(u: String) -> Resource:
		return _refs.get(u, null)
	func register_resource(u: String, r: Resource) -> void:
		_by_iid[r.get_instance_id()] = u
		_refs[u] = r
	func watch_resource(_r: Resource) -> void:
		pass
	func res_cache(_u: String) -> Dictionary:
		return {}

func _init(p_session: GLCSessionManager, p_plugin: EditorPlugin) -> void:
	session = p_session
	plugin = p_plugin
	session.register(OP_SET, _on_set, "op", {"scope": "all"})
	session.register(GLCProtocol.P_STATE, _on_state, "direct")
	session.session_started.connect(_on_session_started)

func start() -> void:
	if _started:
		return
	_started = true
	ProjectSettings.settings_changed.connect(_on_settings_changed)
	_snapshot_hashes()
	load_conflicts()

func stop() -> void:
	if _started and ProjectSettings.settings_changed.is_connected(_on_settings_changed):
		ProjectSettings.settings_changed.disconnect(_on_settings_changed)
	_started = false
	_flush_save()

func _syncable_names() -> Array:
	var out: Array = []
	for info in ProjectSettings.get_property_list():
		var n: String = info["name"]
		if not (info["usage"] & PROPERTY_USAGE_STORAGE):
			continue
		for pre in PREFIXES:
			if n.begins_with(pre):
				out.append(n)
				break
	return out

func _snapshot_hashes() -> void:
	_hashes.clear()
	for n in _syncable_names():
		_hashes[n] = hash(ProjectSettings.get_setting(n))

func _on_session_started(is_host: bool) -> void:
	_snapshot_hashes()
	last_merge = {}
	_pending_full = {}
	load_conflicts()   # (the sync store was just loaded again for this session)
	if is_host:
		_record_base(_syncable_names())   # the host's settings are the session's
	else:
		session.send_to(1, GLCProtocol.P_STATE, {"req": true})

## Stable (cross-machine) hash of a setting's effective value; settings at their default all hash the same.
static func _value_hash(v: Variant, present: bool) -> int:
	return GLCProtocol.stable_hash(v) if present else DEFAULT_MARK.hash()

func _local_hash(n: String) -> int:
	var present := ProjectSettings.has_setting(n) and ProjectSettings.property_can_revert(n)
	return _value_hash(ProjectSettings.get_setting(n) if present else null, present)

func _record_base(names: Array) -> void:
	if store == null:
		return
	for n in names:
		store.set_setting_base(String(n), _local_hash(String(n)))

func process(_delta: float) -> void:
	if not _pending_full.is_empty():
		_try_pending_full()
	if _save_at_ms > 0 and Time.get_ticks_msec() >= _save_at_ms:
		_flush_save()

func _flush_save() -> void:
	if _save_at_ms > 0:
		_save_at_ms = 0
		ProjectSettings.save()

func _schedule_save() -> void:
	_save_at_ms = Time.get_ticks_msec() + SAVE_DELAY_MS

# ------------------------------------------------------------------ local change -> network

func _on_settings_changed() -> void:
	if not enabled or _applying > 0 or not session.is_active_session:
		return
	var ctx := Ctx.new()
	var res_ctx := {"b": ctx, "res_out": {}, "res_in": {}, "missing": []}
	var changed := {}
	var present := {}
	for n in _syncable_names():
		present[n] = true
		var v: Variant = ProjectSettings.get_setting(n)
		var h := hash(v)
		if _hashes.get(n, null) != h:
			_hashes[n] = h
			changed[n] = codec.encode(v, res_ctx)
	# settings that disappeared (input action, autoload, global group... removed)
	var removed: Array = []
	for n in _hashes.keys():
		if not present.has(n):
			_hashes.erase(n)
			removed.append(n)
	if changed.is_empty() and removed.is_empty():
		return
	_send_values(changed, res_ctx["res_out"], removed)

func _send_values(changed: Dictionary, res: Dictionary, removed: Array) -> void:
	var payload := {"s": changed, "res": res, "del": removed}
	if session.is_hosting:
		session.submit(0, OP_SET, payload)
		_record_base(changed.keys() + removed)
	else:
		# when the host confirms, re-apply our own values: a concurrent change by someone else may have
		# arrived (and been applied here) before the host ordered ours after it
		session.submit(session.next_op_id(), OP_SET, payload, func(_corr, _seq): _apply(payload))
	_schedule_save()

# ------------------------------------------------------------------ network -> local

func _apply(payload: Dictionary) -> void:
	var ctx := Ctx.new()
	var dctx := {"b": ctx, "res_out": {}, "res_in": payload.get("res", {}), "missing": []}
	_applying += 1
	var input_changed := false
	var s: Dictionary = payload.get("s", {})
	for n in s:
		var name := String(n)
		if not _is_allowed(name):
			continue
		var v: Variant = codec.decode(s[n], dctx)
		var cur: Variant = ProjectSettings.get_setting(name) if ProjectSettings.has_setting(name) else null
		if not GLCPropertyResourceSync.same_value(cur, v):
			ProjectSettings.set_setting(name, v)
			if name.begins_with("input/"):
				input_changed = true
		_hashes[name] = hash(ProjectSettings.get_setting(name))
	for n in payload.get("del", []):
		var dn := String(n)
		if not _is_allowed(dn) or not ProjectSettings.has_setting(dn):
			_hashes.erase(dn)
			continue
		ProjectSettings.set_setting(dn, null)   # null erases the setting
		_hashes.erase(dn)
		if dn.begins_with("input/"):
			input_changed = true
	_applying -= 1
	if input_changed:
		InputMap.load_from_project_settings()
	_record_base(s.keys() + Array(payload.get("del", [])))   # everybody in the session has these values now
	_schedule_save()

func _is_allowed(name: String) -> bool:
	for pre in PREFIXES:
		if name.begins_with(pre):
			return true
	return false

func _on_set(_sender: int, p: Dictionary, meta: Dictionary) -> Variant:
	if not enabled:
		return p if meta["stage"] == "host" else null
	_apply(p)
	return p if meta["stage"] == "host" else null

func _on_state(sender: int, p: Dictionary, _meta: Dictionary) -> void:
	if session.is_hosting:
		if p.get("req", false):
			var ctx := Ctx.new()
			var res_ctx := {"b": ctx, "res_out": {}, "res_in": {}, "missing": []}
			var all := {}
			for n in _syncable_names():
				if ProjectSettings.property_can_revert(n):
					all[n] = codec.encode(ProjectSettings.get_setting(n), res_ctx)
			session.send_to(sender, GLCProtocol.P_STATE, {"s": all, "res": res_ctx["res_out"], "full": true})
		return
	if not enabled:
		return
	if p.get("full", false):
		# applied once the project files are here: the host's main scene / autoloads point at files and
		# uids this project only knows after they arrived and were scanned
		_pending_full = p
		_pending_since = Time.get_ticks_msec()
		_try_pending_full()
	else:
		_apply(p)

var _pending_full: Dictionary = {}
var _pending_since: int = 0
const PENDING_FULL_MAX_MS := 60000
## func() -> bool : true when the project files are in step with the host (set by the plugin)
var ready_gate: Callable = Callable()

func _try_pending_full() -> void:
	if _pending_full.is_empty() or not session.is_active_session:
		return
	var waited := Time.get_ticks_msec() - _pending_since
	if ready_gate.is_valid() and not bool(ready_gate.call()) and waited < PENDING_FULL_MAX_MS:
		return
	var p := _pending_full
	_pending_full = {}
	_merge_full(p)

## Client, joining: the host's complete settings merged with ours (see the header).
func _merge_full(p: Dictionary) -> void:
	var dctx := {"b": Ctx.new(), "res_out": {}, "res_in": p.get("res", {}), "missing": []}
	var host_vals := {}
	var hs: Dictionary = p.get("s", {})
	for n in hs:
		if _is_allowed(String(n)):
			host_vals[String(n)] = codec.decode(hs[n], dctx)
	var names := {}
	for n in _syncable_names():
		names[n] = true
	for n in host_vals:
		names[n] = true
	var has_base := store != null and not store.settings.is_empty()
	if has_base:
		for n in store.settings:
			if _is_allowed(String(n)):
				names[String(n)] = true
	var take: Array = []
	var kept: Array = []
	var both: Array = []
	for n in names:
		var h_host := _value_hash(host_vals.get(n), host_vals.has(n))
		var h_mine := _local_hash(n)
		if h_host == h_mine:
			continue
		if not has_base:
			take.append(n)
			continue
		var h_base := int(store.settings.get(n, DEFAULT_MARK.hash()))
		if h_mine == h_base:
			take.append(n)
		elif h_host == h_base:
			kept.append(n)
		else:
			both.append(n)
			take.append(n)
	var bk := ""
	if not take.is_empty() and FileAccess.file_exists("res://project.godot"):
		bk = String(backup.call("res://project.godot")) if backup.is_valid() else ""
		if bk.is_empty():
			# no recoverable copy: your settings are not replaced (the session continues with them)
			last_merge = {"taken": [], "kept": [], "both": both, "backup": "", "error": "backup failed"}
			GLCLog.error("configurações", "não foi possível guardar uma cópia do project.godot; as configurações do host NÃO foram aplicadas aqui (%d diferentes). Verifique o espaço/permissões em res://.glc_backup e entre de novo." % take.size(), "settings-backup")
			return
	# your values of the settings changed on both sides wait for your decision (the session uses the host's)
	var mine_before := {}
	for n in both:
		var present := ProjectSettings.has_setting(n) and ProjectSettings.property_can_revert(n)
		mine_before[n] = {"present": present, "value": ProjectSettings.get_setting(n) if present else null}
	_applying += 1
	for n in take:
		if host_vals.has(n):
			ProjectSettings.set_setting(n, host_vals[n])
		elif ProjectSettings.has_setting(n):
			# the host has it at its default (or does not have it at all)
			ProjectSettings.set_setting(n, ProjectSettings.property_get_revert(n) if ProjectSettings.property_can_revert(n) else null)
	_applying -= 1
	InputMap.load_from_project_settings()
	_snapshot_hashes()
	var agreed: Array = names.keys().filter(func(n): return not kept.has(n))
	_record_base(agreed)
	last_merge = {"taken": take, "kept": kept, "both": both, "backup": bk}
	if not take.is_empty() and store != null:
		store.add_history("res://project.godot", "configurações do host aplicadas", "%d configuração(ões)%s" % [take.size(), (", %d mudadas dos dois lados (ficou a do host)" % both.size()) if not both.is_empty() else ""], bk)
	if not both.is_empty():
		var who := session.peer_name(1)
		for n in both:
			var mb: Dictionary = mine_before[n]
			_add_conflict(n, mb["value"], not bool(mb["present"]), describe_value(host_vals[n]) if host_vals.has(n) else "(padrão)", who, bk)
		GLCLog.warn("configurações", "%d configuração(ões) do projeto mudaram aqui e no host; a sessão usa a do host e a sua espera sua decisão em Live Collab ▸ Conflitos: %s" % [both.size(), ", ".join(PackedStringArray(both.slice(0, 8)))], "settings-conflicts")
	if not kept.is_empty():
		# changed only here while apart: they go to the session
		var ctx := {"b": Ctx.new(), "res_out": {}, "res_in": {}, "missing": []}
		var changed := {}
		var removed: Array = []
		for n in kept:
			if ProjectSettings.has_setting(n) and ProjectSettings.property_can_revert(n):
				changed[n] = codec.encode(ProjectSettings.get_setting(n), ctx)
			elif host_vals.has(n):
				removed.append(n)   # reset / removed here: the host's value goes away too
		GLCLog.info("configurações", "%d configuração(ões) que você mudou fora da sessão foram enviadas: %s" % [kept.size(), ", ".join(PackedStringArray(kept.slice(0, 8)))])
		_send_values(changed, ctx["res_out"], removed)
	if not take.is_empty():
		_schedule_save()

# ------------------------------------------------------------------ settings changed on both sides

func _add_conflict(n: String, mine: Variant, mine_default: bool, host_text: String, who: String, bk: String) -> void:
	var c := {"name": n, "mine": mine, "mine_default": mine_default, "host": host_text, "who": who,
		"t": int(Time.get_unix_time_from_system()), "backup": bk}
	conflicts[n] = c
	if store != null:
		store.set_pending_setting(n, {"mine": "" if mine_default else var_to_str(mine), "mine_default": mine_default,
			"host": host_text, "who": who, "t": c["t"], "backup": bk})
	conflicts_changed.emit()

## The pending decisions kept in the sync store (they survive restarting the editor).
func load_conflicts() -> void:
	conflicts.clear()
	if store != null:
		for n in store.pending_settings:
			var e: Variant = store.pending_settings[n]
			if not (e is Dictionary) or not _is_allowed(String(n)):
				continue
			var md := bool(e.get("mine_default", false))
			var mine: Variant = null if md else str_to_var(String(e.get("mine", "")))
			conflicts[String(n)] = {"name": String(n), "mine": mine, "mine_default": md, "host": String(e.get("host", "")),
				"who": String(e.get("who", "host")), "t": int(e.get("t", 0)), "backup": String(e.get("backup", ""))}
	conflicts_changed.emit()

## choice: "mine" (your value goes back, and to the session when connected) | "theirs" (keep the host's).
## Returns "" or why it could not be done.
func resolve(n: String, choice: String) -> String:
	var c: Dictionary = conflicts.get(n, {})
	if c.is_empty():
		return "não há decisão pendente para " + n
	if choice == "mine":
		# an ordinary local change: the settings watcher sends it to the session like any other
		if bool(c["mine_default"]):
			ProjectSettings.set_setting(n, ProjectSettings.property_get_revert(n) if ProjectSettings.property_can_revert(n) else null)
		else:
			ProjectSettings.set_setting(n, c["mine"])
		if n.begins_with("input/"):
			InputMap.load_from_project_settings()
		_schedule_save()
	elif choice != "theirs":
		return "escolha desconhecida: " + choice
	conflicts.erase(n)
	if store != null:
		store.erase_pending_setting(n)
		store.add_history("res://project.godot", "configuração %s: %s" % [n, "mantida a sua" if choice == "mine" else "mantida a do host"], "", "")
	GLCLog.info("configurações", "%s: %s" % [n, "mantido o seu valor" if choice == "mine" else "mantido o valor do host"])
	conflicts_changed.emit()
	return ""

## Text for a setting value (input actions as their keys / buttons).
static func describe_value(v: Variant) -> String:
	if v == null:
		return "(padrão)"
	if v is Dictionary and (v as Dictionary).has("events"):
		var evs := PackedStringArray()
		for e in v["events"]:
			if e is InputEvent:
				evs.append((e as InputEvent).as_text())
		return "ação: %s (zona morta %s)" % [", ".join(evs) if not evs.is_empty() else "sem teclas", str(v.get("deadzone", 0.5))]
	var s := var_to_str(v)
	return s.left(300) + ("…" if s.length() > 300 else "")

func describe_mine(n: String) -> String:
	var c: Dictionary = conflicts.get(n, {})
	if c.is_empty():
		return ""
	return "(padrão)" if bool(c["mine_default"]) else describe_value(c["mine"])
