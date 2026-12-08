@tool
extends EditorPlugin
## Godot Live Collab — plugin entry point. Wires the modules together and hosts the dock.

var session_manager: GLCSessionManager
var scene_sync: GLCSceneTreeSync
var script_sync: GLCScriptLiveSync
var file_sync: GLCFileSync
var presence_sync: GLCAvatarPresenceSync
var project_sync: GLCProjectSettingsSync
## (loaded by path: works even before the editor has registered the class name of this newer module)
const LanDiscovery := preload("res://addons/godot_live_collab/core/lan_discovery.gd")
var discovery: LanDiscovery
var dock: GLCCollabDock
var _dock_wrapper: Control = null
var _classic_dock := false
var chat: GLCChat
## "Live Collab" menu in the editor's menu bar + status chip in the toolbar
var menu: GLCMainMenu
var session_dialog: GLCSessionDialog
var sync_window: GLCSyncWindow
var help_dialog: GLCHelpDialog
var _log_cb: Callable
var _chip_accum: float = 0.0

func _enter_tree() -> void:
	name = "GodotLiveCollabPlugin"
	set_force_draw_over_forwarding_enabled()
	session_manager = GLCSessionManager.new()
	session_manager.name = "GLCSessionManager"
	add_child(session_manager)

	scene_sync = GLCSceneTreeSync.new(session_manager, self)
	script_sync = GLCScriptLiveSync.new(session_manager, self)
	file_sync = GLCFileSync.new(session_manager, self)
	presence_sync = GLCAvatarPresenceSync.new(session_manager, self, scene_sync)
	project_sync = GLCProjectSettingsSync.new(session_manager, self)
	discovery = LanDiscovery.new(session_manager)
	chat = GLCChat.new(session_manager)
	project_sync.store = file_sync.store   # settings are merged against the last synchronized values
	project_sync.backup = Callable(file_sync, "backup_copy")
	project_sync.ready_gate = func() -> bool:
		if not file_sync.enabled:
			return true
		var efs := EditorInterface.get_resource_filesystem()
		return file_sync.baseline_done and file_sync.reconcile_state == "done" and (efs == null or not efs.is_scanning())
	file_sync.is_live_managed = Callable(self, "_is_live_managed")
	scene_sync.ensure_files = Callable(file_sync, "ensure_announced")
	# reconcile / merge <-> live layers
	file_sync.prepare_join = Callable(self, "_prepare_join")
	# (on the host also the scenes / scripts someone else is editing live: their authoritative state is here)
	file_sync.is_live_bound = func(p: String) -> bool: return scene_sync.bindings.has(p) or script_sync.docs.has(p) or scene_sync.models.has(p) or script_sync.server_docs.has(p)
	file_sync.live_dirty = Callable(self, "_live_dirty")
	file_sync.save_live = Callable(self, "_save_live")
	file_sync.reload_live = Callable(self, "_reload_live")
	file_sync.reconciler.before_apply = Callable(self, "_save_editor_copy")
	file_sync.reconciler.after_apply = Callable(self, "_reload_editor_copy")
	scene_sync.gate = Callable(file_sync, "live_gate")
	script_sync.gate = Callable(file_sync, "live_gate")
	_apply_options()

	scene_sync.start()
	project_sync.start()

	# editor events
	scene_changed.connect(_on_scene_changed)
	scene_saved.connect(_on_scene_saved)
	resource_saved.connect(_on_resource_saved)
	var efs := EditorInterface.get_resource_filesystem()
	if efs != null:
		efs.filesystem_changed.connect(_on_filesystem_changed)
		efs.script_classes_updated.connect(_on_scripts_reloaded)
	session_manager.peer_joined.connect(func(_id, _info): presence_sync.republish())
	session_manager.session_started.connect(_on_session_started_open_scene)

	# feedback: every module logs through GLCLog (levels, repeats counted instead of flooding the console);
	# the dock shows the feed, pop-ups are only for session events, errors, conflicts and chat
	_log_cb = Callable(self, "_on_glc_log")
	GLCLog.add_listener(_log_cb)
	session_manager.peer_joined.connect(func(_id, info): _toast("%s entrou" % info.get("name", "?")))
	session_manager.peer_left.connect(func(_id, info): _toast("%s saiu" % info.get("name", "?")))
	session_manager.session_started.connect(func(h): _toast("Sessão iniciada (%s)" % ("host" if h else "cliente")))
	session_manager.session_ended.connect(func(r): _notify("Sessão encerrada: %s" % r, 0 if r == "você saiu" or session_manager.is_handing_over() else 1))
	# planned host handover: everybody saves the open work, then follows the new host
	session_manager.handoff_prepare.connect(_prepare_join)
	session_manager.handoff_started.connect(func(n: String, me: bool):
		_toast("Você é o novo host da sessão" if me else "A sessão continua com %s como host" % n))
	scene_sync.activity.connect(func(t): GLCLog.info("cenas", t))       # routine activity: feed only
	script_sync.activity.connect(func(t): GLCLog.info("scripts", t))
	file_sync.activity.connect(func(t): GLCLog.info("arquivos", t))
	file_sync.reconciler.changed.connect(_on_conflicts_changed)
	project_sync.conflicts_changed.connect(_on_conflicts_changed)
	chat.message_added.connect(_on_chat_message)
	file_sync.file_arrived.connect(scene_sync.on_file_arrived)
	file_sync.local_file_changed.connect(scene_sync.on_scene_file_changed)
	scene_sync.saved_remotely.connect(func(p): file_sync.note_saved(p))
	script_sync.saved_remotely.connect(func(p): file_sync.note_saved(p))

	_install_dock()
	_install_ui()
	set_process(true)

func _exit_tree() -> void:
	set_process(false)
	_remove_ui()
	if _log_cb.is_valid():
		GLCLog.remove_listener(_log_cb)
	GLCLog.flush_repeats(true)
	if _saved_sleep_usec >= 0:
		_restore_sleep()
	var efs := EditorInterface.get_resource_filesystem()
	if efs != null:
		if efs.filesystem_changed.is_connected(_on_filesystem_changed):
			efs.filesystem_changed.disconnect(_on_filesystem_changed)
		if efs.script_classes_updated.is_connected(_on_scripts_reloaded):
			efs.script_classes_updated.disconnect(_on_scripts_reloaded)
	for m in [scene_sync, script_sync, file_sync, project_sync, discovery]:
		if m != null:
			m.stop()
	_remove_dock()
	if session_manager != null:
		session_manager.close_session("plugin desativado", false)
		session_manager.queue_free()

## The editor sleeps ~100 ms per frame when its window is not focused (to save CPU). During a session
## that would add up to 100 ms per network hop, so the idle sleep is capped while connected and the
## editor's own value is restored afterwards.
const SESSION_MAX_SLEEP_USEC := 8000
var _saved_sleep_usec: int = -1   # >= 0 while our cap is in place

func _keep_responsive() -> void:
	var live := session_manager.is_active_session and bool(GLCSettings.get_value("responsive_background"))
	if live:
		# (the editor sets its own value again on every focus change: re-apply the cap)
		if OS.low_processor_usage_mode_sleep_usec > SESSION_MAX_SLEEP_USEC:
			_saved_sleep_usec = OS.low_processor_usage_mode_sleep_usec
			OS.low_processor_usage_mode_sleep_usec = SESSION_MAX_SLEEP_USEC
	elif _saved_sleep_usec >= 0:
		_restore_sleep()

## Back to what the editor itself would use right now (focused / unfocused editor settings).
func _restore_sleep() -> void:
	_saved_sleep_usec = -1
	if OS.low_processor_usage_mode_sleep_usec != SESSION_MAX_SLEEP_USEC:
		return   # the editor already set its own value
	var es := EditorInterface.get_editor_settings()
	var key := "interface/editor/low_processor_mode_sleep_usec" if DisplayServer.window_is_focused() else "interface/editor/unfocused_low_processor_mode_sleep_usec"
	if es != null and es.has_setting(key):
		OS.low_processor_usage_mode_sleep_usec = int(es.get_setting(key))

## Joining: open the scene the host is editing as soon as its file is here.
const OPEN_HOST_SCENE_TIMEOUT_MS := 90000
var _open_host_scene_until: int = 0

var _open_host_scene_armed: bool = false   # set by "Entrar" (not by automatic reconnections)

func _on_session_started_open_scene(is_host: bool) -> void:
	_open_host_scene_until = 0
	if not is_host and _open_host_scene_armed and bool(GLCSettings.get_value("open_host_scene")):
		_open_host_scene_until = Time.get_ticks_msec() + OPEN_HOST_SCENE_TIMEOUT_MS
	_open_host_scene_armed = false

func _try_open_host_scene() -> void:
	if _open_host_scene_until == 0:
		return
	if not session_manager.is_active_session or Time.get_ticks_msec() > _open_host_scene_until:
		_open_host_scene_until = 0
		return
	var host: Dictionary = session_manager.peers.get(1, {})
	if not host.has("scene"):
		return   # the host's info has not arrived yet
	var path := String(host["scene"])
	if path.is_empty() or not GLCProtocol.is_syncable_path(path):
		_open_host_scene_until = 0   # the host has no saved scene open
		return
	# wait until the file is here and complete (the join download may still be running)
	if not FileAccess.file_exists(path) or not ResourceLoader.exists(path):
		return
	if file_sync.enabled and (file_sync.reconcile_state in ["waiting_manifest", "pulling"] or file_sync.is_receiving(path)):
		return
	_open_host_scene_until = 0
	var cur := EditorInterface.get_edited_scene_root()
	if cur != null and cur.scene_file_path == path:
		return
	EditorInterface.open_scene_from_path(path)
	GLCLog.info("sessão", "Abrindo a cena em que o host está: " + path.get_file())

func _process(delta: float) -> void:
	if session_manager == null:
		return
	_keep_responsive()
	_try_open_host_scene()
	scene_sync.process(delta)
	script_sync.process(delta)
	script_sync.process_carets()
	file_sync.process(delta)
	presence_sync.process(delta)
	project_sync.process(delta)
	discovery.process()
	GLCLog.flush_repeats()
	_chip_accum += delta
	if _chip_accum >= 0.5 and menu != null:
		_chip_accum = 0.0
		menu.refresh_chip()

# ---------------------------------------------------------------- overlays (presence)

func _forward_canvas_force_draw_over_viewport(overlay: Control) -> void:
	if presence_sync != null:
		presence_sync.draw_2d(overlay)

func _forward_3d_force_draw_over_viewport(overlay: Control) -> void:
	if presence_sync != null:
		presence_sync.draw_3d(overlay)

# ---------------------------------------------------------------- editor events

func _on_scene_changed(_root: Node) -> void:
	if scene_sync != null:
		scene_sync.on_editor_scene_changed()

func _on_scene_saved(path: String) -> void:
	scene_sync.codec.invalidate_instance_bases()   # instances of this scene inherit its new values
	scene_sync.notify_scene_saved(path)
	file_sync.note_saved(path)

func _on_resource_saved(res: Resource) -> void:
	script_sync.on_resource_saved(res)
	if res is Script:
		_on_scripts_reloaded()
	if res != null and not res.resource_path.is_empty() and not res.resource_path.contains("::"):
		file_sync.note_saved(res.resource_path)

func _on_filesystem_changed() -> void:
	file_sync.request_scan()

## Exported variables / signals of scripts may have changed: property lists must be read again.
func _on_scripts_reloaded() -> void:
	if scene_sync != null:
		scene_sync.codec.invalidate_lists()

## A file is "owned by the editor" while it is open in a tab here, whether or not it is (already) bound
## to live editing: its bytes are never replaced under an open editor (that would make the editor ask to
## reload it from disk).
func _is_live_managed(path: String) -> bool:
	if scene_sync.bindings.has(path) or script_sync.docs.has(path):
		return true
	var now := Time.get_ticks_msec()
	if now - _open_cache_ms > 250:
		_open_cache_ms = now
		_open_cache.clear()
		for p in EditorInterface.get_open_scenes():
			_open_cache[String(p)] = true
		var se := EditorInterface.get_script_editor()
		if se != null:
			for s in se.get_open_scripts():
				if s != null:
					_open_cache[String(s.resource_path)] = true
	return _open_cache.has(path)

var _open_cache: Dictionary = {}
var _open_cache_ms: int = -100000

# ---------------------------------------------------------------- reconcile <-> editor

## Before a join / reconnect: open scenes and scripts with unsaved edits are saved, so the reconcile
## compares (and merges) your latest work instead of an older file.
func _prepare_join() -> void:
	if not bool(GLCSettings.get_value("save_before_join")):
		return
	var saved := 0
	var unsaved_scenes := Array(EditorInterface.get_unsaved_scenes()).filter(func(p): return not String(p).is_empty())
	if not unsaved_scenes.is_empty():
		EditorInterface.save_all_scenes()
		saved += unsaved_scenes.size()
	var se := EditorInterface.get_script_editor()
	if se != null and not se.get_unsaved_files().is_empty():
		saved += se.get_unsaved_files().size()
		se.save_all_scripts()
	if saved > 0:
		GLCLog.info("sessão", "%d arquivo(s) aberto(s) salvo(s) antes de sincronizar" % saved)
	_open_cache_ms = -100000

func _is_open_scene(path: String) -> bool:
	return Array(EditorInterface.get_open_scenes()).has(path)

func _is_open_script(path: String) -> bool:
	var se := EditorInterface.get_script_editor()
	if se == null:
		return false
	for s in se.get_open_scripts():
		if s != null and s.resource_path == path:
			return true
	return false

## Host: the open copy of `path` has unsaved edits (live).
func _live_dirty(path: String) -> bool:
	if GLCProtocol.is_scene_ext(path):
		return scene_sync.is_dirty(path)
	return script_sync.is_dirty(path)

func _save_live(path: String) -> void:
	if GLCProtocol.is_scene_ext(path):
		scene_sync.save_open(path)
	else:
		script_sync.save_open(path)

## Host: the file was replaced by a version the session accepted -> the editor and live session follow.
func _reload_live(path: String) -> void:
	if GLCProtocol.is_scene_ext(path):
		scene_sync.host_replace_from_disk(path)
	else:
		script_sync.reload_from_disk(path)

## Before a conflict decision replaces `path`: what the editor shows goes to disk first.
func _save_editor_copy(path: String) -> void:
	if _is_open_scene(path) and Array(EditorInterface.get_unsaved_scenes()).has(path):
		scene_sync.save_open(path)
	elif _is_open_script(path):
		var se := EditorInterface.get_script_editor()
		if Array(se.get_unsaved_files()).has(path):
			se.save_all_scripts()

## After a conflict decision replaced `path` on disk: the open tab shows the new content.
func _reload_editor_copy(path: String) -> void:
	if _is_open_scene(path) and FileAccess.file_exists(path):
		EditorInterface.reload_scene_from_path(path)
	elif _is_open_script(path):
		EditorInterface.get_script_editor().reload_open_files()

# ---------------------------------------------------------------- options

func _apply_options() -> void:
	scene_sync.enabled = bool(GLCSettings.get_value("sync_scene"))
	script_sync.enabled = bool(GLCSettings.get_value("sync_scripts"))
	file_sync.enabled = bool(GLCSettings.get_value("sync_files"))
	file_sync.push_local_only = bool(GLCSettings.get_value("push_local_files"))
	project_sync.enabled = bool(GLCSettings.get_value("sync_scene"))
	presence_sync.enabled = true
	presence_sync.show_pointers = bool(GLCSettings.get_value("presence"))
	presence_sync.show_selection = bool(GLCSettings.get_value("selection"))
	discovery.enabled = bool(GLCSettings.get_value("discovery"))
	var v := bool(GLCSettings.get_value("verbose"))
	session_manager.verbose = v
	scene_sync.verbose = v
	script_sync.verbose = v
	session_manager.auto_reconnect = bool(GLCSettings.get_value("auto_reconnect"))
	session_manager.lan_only = bool(GLCSettings.get_value("lan_only"))
	file_sync.reconciler.auto_merge = bool(GLCSettings.get_value("auto_merge"))
	GLCLog.verbose = v

func _on_option_changed(_key: String, _value: Variant) -> void:
	_apply_options()
	update_overlays()

# ---------------------------------------------------------------- dock

func _install_dock() -> void:
	dock = GLCCollabDock.new()
	dock.session = session_manager
	dock.scenes = scene_sync
	dock.scripts = script_sync
	dock.files = file_sync
	dock.project_settings = project_sync
	dock.discovery = discovery
	dock.host_requested.connect(_on_host_requested)
	dock.join_requested.connect(_on_join_requested)
	dock.disconnect_requested.connect(_on_disconnect_requested)
	dock.reconnect_requested.connect(func(): session_manager.reconnect_now())
	dock.option_changed.connect(_on_option_changed)
	dock.resync_requested.connect(func():
		scene_sync.resync_all()
		_notify("Pedido de ressincronização enviado"))
	dock.rescan_files_requested.connect(func(): file_sync.request_scan())
	dock.open_backups_requested.connect(_open_backups)
	dock.open_conflicts_requested.connect(func(): sync_window.show_conflicts())
	dock.open_history_requested.connect(func(): sync_window.show_history())
	dock.open_file_requested.connect(_open_file)
	dock.handover_requested.connect(_confirm_handover)
	dock.chat = chat
	var output_was_open := _bottom_panel_open_dock()
	if ClassDB.class_exists("EditorDock") and has_method("add_dock"):
		_dock_wrapper = ClassDB.instantiate("EditorDock")
		_dock_wrapper.set("title", "Live Collab")
		_dock_wrapper.set("default_slot", DOCK_SLOT_RIGHT_UL)
		_dock_wrapper.add_child(dock)
		call("add_dock", _dock_wrapper)
	else:
		_classic_dock = true
		add_control_to_dock(DOCK_SLOT_RIGHT_UL, dock)
	_keep_output_panel(output_was_open)

func _remove_dock() -> void:
	if dock == null:
		return
	var output_was_open := _bottom_panel_open_dock()
	if _classic_dock:
		remove_control_from_docks(dock)
		dock.queue_free()
	elif _dock_wrapper != null and is_instance_valid(_dock_wrapper):
		call("remove_dock", _dock_wrapper)
		_dock_wrapper.queue_free()
	dock = null
	_dock_wrapper = null
	_keep_output_panel(output_was_open)

# ---------------------------------------------------------------- the bottom Output panel

## The editor's bottom panel (Output log, Debugger, Animation...): turning the plugin on/off (adding or
## removing our dock) must never close it. The dock that was open there is reopened if it got closed.
var _output_dock: Control = null
var _bottom_open: Control = null

func _find_output_dock(n: Node) -> Control:
	if n.get_class() == "EditorLog":
		return n as Control
	for c in n.get_children():
		var r := _find_output_dock(c)
		if r != null:
			return r
	return null

## The dock currently shown in the bottom panel (null if the panel is closed).
func _bottom_panel_open_dock() -> Control:
	if _output_dock == null or not is_instance_valid(_output_dock):
		_output_dock = _find_output_dock(EditorInterface.get_base_control())
	if _output_dock == null or _output_dock.get_parent() == null:
		return null
	for c in _output_dock.get_parent().get_children():
		if c is Control and (c as Control).is_visible_in_tree() and c.has_method("make_visible"):
			return c
	return null

func _keep_output_panel(was_open: Control) -> void:
	if was_open == null:
		return
	_bottom_open = was_open
	_reopen_output()
	# the dock layout may also settle over the next frames
	call_deferred("_reopen_output")
	var tree := get_tree()
	if tree != null:
		tree.create_timer(0.3).timeout.connect(_reopen_output)

func _reopen_output() -> void:
	if _bottom_open != null and is_instance_valid(_bottom_open) and not _bottom_open.is_visible_in_tree():
		_bottom_open.call("make_visible")

func _on_host_requested(port: int, password: String, user_name: String, color: Color) -> void:
	if user_name.is_empty():
		user_name = GLCSettings.default_name()
	var err := session_manager.host_session(port, password, user_name, color)
	if err != OK:
		_notify(session_manager.last_error, 2)

func _on_join_requested(address: String, port: int, password: String, user_name: String, color: Color) -> void:
	if user_name.is_empty():
		user_name = GLCSettings.default_name()
	if address.is_empty():
		_notify("Informe o endereço do host (ou escolha uma sessão encontrada na rede)", 1)
		return
	_open_host_scene_armed = true
	var err := session_manager.join_session(address, port, password, user_name, color)
	if err != OK:
		_open_host_scene_armed = false
		_notify(session_manager.last_error, 2)

func _on_disconnect_requested() -> void:
	session_manager.leave("você saiu")

# ---------------------------------------------------------------- menu, dialogs, chat

func _install_ui() -> void:
	var base := EditorInterface.get_base_control()
	session_dialog = GLCSessionDialog.new()
	session_dialog.discovery = discovery
	session_dialog.host_requested.connect(_on_host_requested)
	session_dialog.join_requested.connect(_on_join_requested)
	base.add_child(session_dialog)
	sync_window = GLCSyncWindow.new()
	sync_window.setup(file_sync, project_sync)
	sync_window.after_restore = Callable(self, "_reload_editor_copy")
	base.add_child(sync_window)
	help_dialog = GLCHelpDialog.new()
	help_dialog.diagnostics = Callable(self, "_diagnostics")
	base.add_child(help_dialog)
	menu = GLCMainMenu.new()
	menu.state_provider = Callable(self, "_ui_state")
	menu.action.connect(_on_menu_action)
	menu.install(self)
	# the short guide, once (never in headless runs nor in the automated tests' editors)
	var automated := Array(OS.get_cmdline_user_args()).any(func(a): return String(a).begins_with("--glc-"))
	if not bool(GLCSettings.get_value("welcome_shown")) and DisplayServer.get_name() != "headless" and not automated:
		GLCSettings.set_value("welcome_shown", true)
		help_dialog.call_deferred("popup_centered")

func _remove_ui() -> void:
	if menu != null:
		menu.uninstall()
		menu = null
	for w in [session_dialog, sync_window, help_dialog]:
		if w != null and is_instance_valid(w):
			w.queue_free()
	session_dialog = null
	sync_window = null
	help_dialog = null

## What the menu and the toolbar chip show.
func _ui_state() -> Dictionary:
	var st := session_manager.state
	var status := "Desconectado"
	match st:
		"hosting":
			status = "Hospedando · %d pessoa(s)" % session_manager.peers.size()
		"connected":
			status = "Conectado · %d pessoa(s) · %d ms" % [session_manager.peers.size(), session_manager.rtt_ms]
		"connecting", "authenticating":
			status = "Conectando…"
		"reconnecting":
			status = "Reconectando…"
		"error":
			status = "Erro: " + session_manager.last_error
		"disconnected":
			status = "Desconectado: " + session_manager.last_error
	if session_manager.is_active_session and file_sync.enabled:
		var fs := file_sync.status_text()
		if not fs.is_empty():
			status += " · " + fs
	var others: Array = []
	if session_manager.is_hosting:
		for id in session_manager.peers:
			if id != 1:
				others.append([id, session_manager.peer_name(id)])
	if session_manager.is_handing_over():
		status = "Trocando de host…"
	return {"state": st, "active": session_manager.is_active_session, "hosting": session_manager.is_hosting,
		"status": status, "people": session_manager.peers.size(), "conflicts": file_sync.reconciler.count() + project_sync.conflicts.size(),
		"unread": chat.unread, "can_reconnect": st in ["error", "disconnected"], "others": others,
		"handing_over": session_manager.is_handing_over()}

func _on_menu_action(a: String) -> void:
	if a.begins_with("handoff:"):
		_confirm_handover(int(a.trim_prefix("handoff:")))
		return
	if a.begins_with("toggle:"):
		var key := a.trim_prefix("toggle:")
		var on := not bool(GLCSettings.get_value(key))
		GLCSettings.set_value(key, on)
		if dock != null:
			dock.sync_check(key, on)
		_on_option_changed(key, on)
		return
	match a:
		"host":
			session_dialog.open("host")
		"join":
			session_dialog.open("join")
		"leave":
			_on_disconnect_requested()
		"reconnect":
			session_manager.reconnect_now()
		"chat":
			_show_dock("Chat")
		"dock":
			_show_dock("Pessoas")
		"options":
			_show_dock("Opções")
		"conflicts":
			sync_window.show_conflicts()
		"history":
			sync_window.show_history()
		"state":
			sync_window.show_state()
		"resync":
			scene_sync.resync_all()
			_notify("Pedido de ressincronização enviado")
		"backups":
			_open_backups()
		"help":
			help_dialog.popup_centered()

## Asks before handing the session over: everybody reconnects for a few seconds.
func _confirm_handover(peer_id: int) -> void:
	var who := session_manager.peer_name(peer_id)
	var dlg := ConfirmationDialog.new()
	dlg.title = "Passar o host"
	dlg.ok_button_text = "Passar para %s" % who
	dlg.dialog_text = "Passar o host da sessão para %s?\n\nTodos salvam as cenas e scripts abertos, %s abre a sessão na mesma porta e senha, e os outros (você também) reconectam a ele em alguns segundos. O trabalho de cada um é conferido e mesclado na entrada, como sempre." % [who, who]
	dlg.dialog_autowrap = true
	dlg.min_size = Vector2i(460, 0)
	dlg.confirmed.connect(func():
		var err := session_manager.hand_over(peer_id)
		if not err.is_empty():
			_notify("Não foi possível passar o host: " + err, 1))
	dlg.visibility_changed.connect(func():
		if not dlg.visible:
			dlg.queue_free())
	EditorInterface.get_base_control().add_child(dlg)
	dlg.popup_centered()

## Brings the dock (and one of its pages) to the front.
func _show_dock(tab: String) -> void:
	if dock == null:
		return
	if _dock_wrapper != null and is_instance_valid(_dock_wrapper):
		if _dock_wrapper.has_method("make_visible"):
			_dock_wrapper.call("make_visible")
	dock.show_tab(tab)

func _open_backups() -> void:
	var dir := ProjectSettings.globalize_path("res://.glc_backup")
	DirAccess.make_dir_recursive_absolute(dir)
	OS.shell_open(dir)

## A res:// link clicked in the chat: scenes open as scenes, everything else is selected in FileSystem
## (scripts open in the script editor).
func _open_file(path: String) -> void:
	if not path.begins_with("res://"):
		return
	if not FileAccess.file_exists(path) and not DirAccess.dir_exists_absolute(path):
		_notify("%s não existe neste projeto" % path, 1)
		return
	if GLCProtocol.ext_of(path) == "tscn" or GLCProtocol.ext_of(path) == "scn":
		EditorInterface.open_scene_from_path(path)
	elif ResourceLoader.exists(path) and (GLCProtocol.ext_of(path) in ["gd", "gdshader", "tres", "res"]):
		EditorInterface.edit_resource(load(path))
	EditorInterface.select_file(path)

func _diagnostics() -> String:
	var lines := PackedStringArray()
	lines.append("estado: %s%s · pessoas: %d · rtt: %d ms" % [session_manager.state, " (host)" if session_manager.is_hosting else "", session_manager.peers.size(), session_manager.rtt_ms])
	lines.append("opções: cenas=%s scripts=%s arquivos=%s lan_only=%s descoberta=%s auto_merge=%s" % [scene_sync.enabled, script_sync.enabled, file_sync.enabled, session_manager.lan_only, discovery.enabled, file_sync.reconciler.auto_merge])
	lines.append("arquivos: %d conhecidos · reconciliação: %s · conflitos: %d · %s" % [file_sync.manifest.size(), file_sync.reconcile_state, file_sync.reconciler.count(), file_sync.status_text()])
	lines.append("cenas ao vivo: %d · scripts ao vivo: %d" % [scene_sync.bindings.size(), script_sync.docs.size()])
	lines.append("tráfego: ↑ %s ↓ %s" % [GLCProtocol.human_bytes(session_manager.bytes_sent), GLCProtocol.human_bytes(session_manager.bytes_received)])
	return "\n".join(lines)

func _on_conflicts_changed() -> void:
	var n := file_sync.reconciler.count() + project_sync.conflicts.size()
	if n > _last_conflicts:
		_notify("%d arquivo(s) em conflito — Live Collab ▸ Conflitos para decidir (nada foi sobrescrito)" % n, 1, false)
	_last_conflicts = n

var _last_conflicts: int = 0

func _on_chat_message(m: Dictionary) -> void:
	if bool(m.get("system", false)) or bool(m.get("history", false)) or chat.visible:
		return
	if int(m.get("from", 0)) == session_manager.local_id():
		return
	var text := String(m.get("text", ""))
	_toast("%s%s: %s" % [m.get("name", "?"), " (privado)" if bool(m.get("private", false)) else "", text.left(80) + ("…" if text.length() > 80 else "")])

# ---------------------------------------------------------------- feedback

## Every GLCLog entry reaches the dock's activity feed; errors also pop up (critical ones always).
func _on_glc_log(e: Dictionary) -> void:
	var level := int(e.get("level", GLCLog.INFO))
	if level == GLCLog.DEBUG and not GLCLog.verbose:
		return
	var msg := String(e.get("msg", ""))
	if dock != null:
		dock.add_log(msg, 0 if level <= GLCLog.INFO else (1 if level == GLCLog.WARNING else 2))
	if level >= GLCLog.ERROR:
		_toast(msg, 2, level == GLCLog.CRITICAL)

## A session message: logged (feed + log file) and shown as a pop-up.
func _notify(text: String, level: int = 0, log_it: bool = true) -> void:
	if log_it:
		match level:
			0:
				GLCLog.info("sessão", text)
			1:
				GLCLog.warn("sessão", text)
			_:
				GLCLog.error("sessão", text)   # (the log listener pops it up)
				return
	_toast(text, level)

## Pop-ups: the same text is never shown twice within a few seconds; `force` ignores the option.
var _last_toast: Dictionary = {}

func _toast(text: String, level: int = 0, force: bool = false) -> void:
	var now := Time.get_ticks_msec()
	if now - int(_last_toast.get(text, -100000)) < 8000:
		return
	_last_toast[text] = now
	if _last_toast.size() > 64:
		_last_toast.clear()
	if force or bool(GLCSettings.get_value("toasts")):
		var toaster := EditorInterface.get_editor_toaster()
		if toaster != null:
			toaster.push_toast("Live Collab: " + text, level)
