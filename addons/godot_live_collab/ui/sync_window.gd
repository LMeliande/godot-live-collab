@tool
class_name GLCSyncWindow
extends AcceptDialog
## "Live Collab ▸ Conflitos / Histórico": decide conflicts and undo past decisions.
##
## Conflicts tab: every held file with what happened (who, when, base / yours / theirs), the proposed
## result, per-conflict choices, and the decisions: keep mine / use theirs / apply the merge / edit by
## hand / later. History tab: every reconcile decision with the backup that undoes it.

var file_sync: GLCFileSync
var reconciler: GLCReconciler
var store: GLCSyncStore
var project_sync: GLCProjectSettingsSync = null
## func(path) -> void: reload the editor's copy after a restore (set by the plugin)
var after_restore: Callable = Callable()

var _tabs: TabContainer
var _list: ItemList
var _count: Label
var _title: Label
var _desc: RichTextLabel
var _items: Tree
var _preview: CodeEdit
var _msg: Label
var _btn_mine: Button
var _btn_theirs: Button
var _btn_merge: Button
var _btn_edit: Button
var _btn_apply_edit: Button
var _state: Tree
var _state_label: Label
var _state_sig: String = ""
var _state_accum: float = 0.0
var _hist: Tree
var _hist_msg: Label
var _btn_restore: Button
var _selected: String = ""
var _editing: bool = false

func _init() -> void:
	title = "Live Collab — Sincronização"
	ok_button_text = "Fechar"
	min_size = Vector2i(900, 560)
	_build()

func setup(p_file_sync: GLCFileSync, p_project_sync: GLCProjectSettingsSync = null) -> void:
	file_sync = p_file_sync
	reconciler = file_sync.reconciler
	store = file_sync.store
	if not reconciler.changed.is_connected(_on_changed):
		reconciler.changed.connect(_on_changed)
	project_sync = p_project_sync
	if project_sync != null and not project_sync.conflicts_changed.is_connected(_on_changed):
		project_sync.conflicts_changed.connect(_on_changed)

func show_conflicts() -> void:
	_tabs.current_tab = 0
	_refresh_list()
	popup_centered_clamped(Vector2i(1000, 640), 0.85)

func show_state() -> void:
	_tabs.current_tab = 1
	_refresh_state(true)
	popup_centered_clamped(Vector2i(1000, 640), 0.85)

func show_history() -> void:
	_tabs.current_tab = 2
	_refresh_history()
	popup_centered_clamped(Vector2i(1000, 640), 0.85)

# ------------------------------------------------------------------ construction

func _build() -> void:
	_tabs = TabContainer.new()
	add_child(_tabs)
	_tabs.tab_changed.connect(func(i):
		if i == 1:
			_refresh_state(true)
		elif i == 2:
			_refresh_history())

	# ---- Conflitos
	var split := HSplitContainer.new()
	split.name = "Conflitos"
	split.split_offset = 280
	_tabs.add_child(split)
	var left := VBoxContainer.new()
	left.custom_minimum_size = Vector2(240, 0)
	split.add_child(left)
	_count = Label.new()
	_count.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_count.custom_minimum_size = Vector2(230, 0)   # (wrapped text needs a width: see _build)
	left.add_child(_count)
	_list = ItemList.new()
	_list.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_list.item_selected.connect(func(i): _select(String(_list.get_item_metadata(i))))
	left.add_child(_list)
	var bulk_theirs := Button.new()
	bulk_theirs.text = "Usar as versões do host em todos"
	bulk_theirs.tooltip_text = "Cada arquivo seu substituído vai antes para res://.glc_backup/ (dá para restaurar no Histórico)."
	bulk_theirs.pressed.connect(func(): _bulk("theirs"))
	left.add_child(bulk_theirs)
	var bulk_mine := Button.new()
	bulk_mine.text = "Manter as minhas em todos"
	bulk_mine.tooltip_text = "Envia as suas versões para a sessão (as do host ficam em backup na máquina do host)."
	bulk_mine.pressed.connect(func(): _bulk("mine"))
	left.add_child(bulk_mine)
	var bulk_merge := Button.new()
	bulk_merge.text = "Aplicar as mesclagens sem conflito"
	bulk_merge.pressed.connect(func(): _bulk("merged"))
	left.add_child(bulk_merge)

	var right := VBoxContainer.new()
	right.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	# (a fixed minimum width: wrapped text measured at zero width would make the window thousands of
	# pixels tall and push the buttons off screen)
	right.custom_minimum_size = Vector2(520, 0)
	split.add_child(right)
	_title = Label.new()
	_title.add_theme_font_size_override("font_size", 16)
	_title.clip_text = true
	right.add_child(_title)
	_desc = RichTextLabel.new()
	_desc.bbcode_enabled = true
	_desc.fit_content = false
	_desc.scroll_active = true
	_desc.custom_minimum_size = Vector2(0, 96)
	_desc.selection_enabled = true
	right.add_child(_desc)
	var vs := VSplitContainer.new()
	vs.size_flags_vertical = Control.SIZE_EXPAND_FILL
	right.add_child(vs)
	_items = Tree.new()
	_items.columns = 5
	_items.column_titles_visible = true
	_items.hide_root = true
	_items.custom_minimum_size = Vector2(0, 120)
	for i in 5:
		_items.set_column_title(i, ["Onde", "Base (antes)", "Sua versão", "Versão do host", "Usar"][i])
		_items.set_column_expand(i, i != 4)
		_items.set_column_clip_content(i, true)
	_items.set_column_custom_minimum_width(4, 110)
	_items.item_edited.connect(_on_item_edited)
	vs.add_child(_items)
	var pv := VBoxContainer.new()
	vs.add_child(pv)
	var pl := Label.new()
	pl.text = "Resultado proposto:"
	pv.add_child(pl)
	_preview = CodeEdit.new()
	_preview.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_preview.custom_minimum_size = Vector2(0, 160)
	_preview.editable = false
	_preview.gutters_draw_line_numbers = true
	pv.add_child(_preview)
	_msg = Label.new()
	_msg.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_msg.custom_minimum_size = Vector2(400, 0)   # (wrapped text needs a width: see _build)
	_msg.add_theme_color_override("font_color", Color(0.95, 0.65, 0.35))
	right.add_child(_msg)
	var row := HBoxContainer.new()
	right.add_child(row)
	_btn_mine = _button(row, "Manter a minha", "Sua versão fica; ela é enviada para a sessão.", func(): _decide("mine"))
	_btn_theirs = _button(row, "Usar a do host", "A versão da sessão substitui a sua (a sua vai para o backup).", func(): _decide("theirs"))
	_btn_merge = _button(row, "Aplicar mesclagem", "Grava o resultado proposto (com as escolhas da tabela) e envia.", func(): _decide("merged"))
	_btn_edit = _button(row, "Editar à mão…", "Edite o resultado no quadro acima e aplique.", _start_edit)
	_btn_apply_edit = _button(row, "Aplicar edição", "", func(): _decide("manual"))
	_btn_apply_edit.visible = false
	var later := _button(row, "Decidir depois", "O arquivo continua como está aqui; a sessão segue para os outros arquivos.", func(): hide())
	later.size_flags_horizontal = Control.SIZE_SHRINK_END

	# ---- Estado (what the synchronization is working on right now)
	var sv := VBoxContainer.new()
	sv.name = "Estado"
	_tabs.add_child(sv)
	_state_label = Label.new()
	_state_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_state_label.custom_minimum_size = Vector2(700, 0)
	sv.add_child(_state_label)
	_state = Tree.new()
	_state.columns = 3
	_state.column_titles_visible = true
	_state.hide_root = true
	_state.size_flags_vertical = Control.SIZE_EXPAND_FILL
	for i in 3:
		_state.set_column_title(i, ["Arquivo", "Situação", "Detalhe"][i])
		_state.set_column_expand(i, true)
		_state.set_column_clip_content(i, true)
	_state.set_column_custom_minimum_width(1, 150)
	_state.item_activated.connect(func():
		var it := _state.get_selected()
		if it != null and String(it.get_text(1)) == "em conflito":
			show_conflicts()
			_select(String(it.get_metadata(0))))
	sv.add_child(_state)
	var shint := Label.new()
	shint.modulate = Color(1, 1, 1, 0.6)
	shint.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	shint.custom_minimum_size = Vector2(700, 0)
	shint.text = "Arquivos que ainda estão indo ou vindo, esperando o host ou esperando você fechá-los no editor. Vazio = tudo em dia. Clique duplo num conflito para decidir."
	sv.add_child(shint)

	# ---- Histórico
	var hv := VBoxContainer.new()
	hv.name = "Histórico"
	_tabs.add_child(hv)
	var hl := Label.new()
	hl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	hl.custom_minimum_size = Vector2(700, 0)
	hl.text = "Decisões de sincronização e mesclagem desta máquina. Uma linha com cópia anterior pode ser desfeita: a cópia volta para o projeto (o arquivo atual vai para o backup) e é enviada à sessão como uma alteração normal."
	hv.add_child(hl)
	_hist = Tree.new()
	_hist.columns = 4
	_hist.column_titles_visible = true
	_hist.hide_root = true
	_hist.size_flags_vertical = Control.SIZE_EXPAND_FILL
	for i in 4:
		_hist.set_column_title(i, ["Quando", "Arquivo", "O que aconteceu", "Cópia anterior"][i])
		_hist.set_column_expand(i, i != 0)
		_hist.set_column_clip_content(i, true)
	_hist.set_column_custom_minimum_width(0, 150)
	_hist.item_selected.connect(func(): _btn_restore.disabled = _hist.get_selected() == null or String(_hist.get_selected().get_metadata(0).get("backup", "")).is_empty())
	hv.add_child(_hist)
	var hrow := HBoxContainer.new()
	hv.add_child(hrow)
	_btn_restore = _button(hrow, "Restaurar a cópia anterior", "", _restore_selected)
	_btn_restore.disabled = true
	_button(hrow, "Abrir pasta de backups", "", func():
		var dir := ProjectSettings.globalize_path("res://.glc_backup")
		DirAccess.make_dir_recursive_absolute(dir)
		OS.shell_open(dir))
	_hist_msg = Label.new()
	_hist_msg.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_hist_msg.custom_minimum_size = Vector2(400, 0)   # (wrapped text needs a width: see _build)
	_hist_msg.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	hrow.add_child(_hist_msg)

func _button(parent: Control, text: String, tip: String, cb: Callable) -> Button:
	var b := Button.new()
	b.text = text
	b.tooltip_text = tip
	b.pressed.connect(cb)
	parent.add_child(b)
	return b

# ------------------------------------------------------------------ conflicts

func _on_changed() -> void:
	if visible:
		_refresh_list()

func _refresh_list() -> void:
	if reconciler == null:
		return
	_list.clear()
	var paths := reconciler.conflicts.keys()
	paths.sort()
	var keep := -1
	for p in paths:
		var c: Dictionary = reconciler.conflicts[p]
		var state := String(c.get("state", ""))
		var mark := "⟳ " if state in ["fetching", "pushing"] else ("✓ " if bool(c.get("clean", false)) else "⚠ ")
		var idx := _list.add_item(mark + String(p).trim_prefix("res://"))
		_list.set_item_metadata(idx, p)
		_list.set_item_tooltip(idx, GLCReconcilePlan.describe(String(c.get("kind", ""))))
		if p == _selected:
			keep = idx
	# project settings changed here and on the host
	var settings: Array = project_sync.conflicts.keys() if project_sync != null else []
	settings.sort()
	for n in settings:
		var key := "setting:" + String(n)
		var sidx := _list.add_item("⚙ " + String(n))
		_list.set_item_metadata(sidx, key)
		_list.set_item_tooltip(sidx, "Configuração do projeto mudada aqui e no host")
		paths.append(key)
		if key == _selected:
			keep = sidx
	_count.text = "Nenhum conflito. Tudo em dia." if paths.is_empty() else "%d conflito(s). Nada foi sobrescrito sem cópia: cada um espera a sua decisão (✓ = mesclagem sem conflito pronta, ⚙ = configuração do projeto)." % paths.size()
	if keep >= 0:
		_list.select(keep)
		_show(_selected)
	elif not paths.is_empty():
		_list.select(0)
		_select(String(paths[0]))
	else:
		_selected = ""
		_show("")

func _select(path: String) -> void:
	_selected = path
	_editing = false
	_msg.text = ""
	_show(path)

func _show(path: String) -> void:
	if path.begins_with("setting:"):
		_show_setting(path.trim_prefix("setting:"))
		return
	var c: Dictionary = reconciler.conflicts.get(path, {}) if reconciler != null else {}
	var has := not c.is_empty()
	for b in [_btn_mine, _btn_theirs, _btn_merge, _btn_edit]:
		b.disabled = not has
	_items.clear()
	if not has:
		_title.text = ""
		_desc.text = ""
		if not _editing:
			_preview.text = ""
		return
	var state := String(c.get("state", ""))
	_title.text = path.trim_prefix("res://")
	var when := Time.get_datetime_string_from_unix_time(int(c.get("t", 0)) + _tz_offset_s(), true)
	var method := String(c.get("method", ""))
	var how := {"scene": "mesclagem por nó e propriedade", "text": "mesclagem por linha", "binary": "arquivo binário: escolha uma versão", "delete": "um lado apagou o arquivo"}.get(method, "")
	var lines := PackedStringArray()
	lines.append("[b]%s[/b] — versão do outro lado: [b]%s[/b] · detectado %s" % [GLCReconcilePlan.describe(String(c.get("kind", ""))), String(c.get("who", "host")), when])
	if not how.is_empty():
		lines.append(how + ("" if not bool(c.get("clean", false)) else " — [color=#7fd27f]sem conflito[/color]"))
	if state == "fetching":
		lines.append("[color=#e8c46a]Buscando a versão do host…[/color]")
	elif state == "pushing":
		lines.append("[color=#e8c46a]Decisão enviada, aguardando o host confirmar…[/color]")
	if not String(c.get("note", "")).is_empty():
		lines.append("[color=#e8c46a]%s[/color]" % String(c["note"]))
	if not String(c.get("error", "")).is_empty():
		lines.append("[color=#9aa0a6]%s[/color]" % String(c["error"]).replace("[", "[lb]"))
	_desc.text = "\n".join(lines)
	var root := _items.create_item()
	var choices: Dictionary = c.get("choices", {})
	for it in c.get("items", []):
		var ti := _items.create_item(root)
		ti.set_text(0, "%s · %s" % [String(it.get("where", "")), String(it.get("field", ""))])
		for col in [1, 2, 3]:
			var v: Variant = it.get(["base", "a", "b"][col - 1], null)
			var s := "(não existia)" if v == null else String(v)
			ti.set_text(col, s.replace("\n", " ⏎ ").left(300))
			ti.set_tooltip_text(col, s.left(2000))
		ti.set_cell_mode(4, TreeItem.CELL_MODE_RANGE)
		var opts := "sua,do host" if method == "scene" else "sua,do host,sua + host,host + sua"
		ti.set_text(4, opts)
		ti.set_editable(4, true)
		var ch := String(choices.get(it["id"], "a"))
		ti.set_range(4, {"a": 0, "b": 1, "ab": 2, "ba": 3}.get(ch, 0))
		ti.set_metadata(0, it["id"])
	_btn_merge.disabled = method in ["binary", "delete"] or state == "fetching"
	_btn_edit.disabled = method in ["binary", "delete"] or state == "fetching"
	_btn_theirs.disabled = state == "fetching"
	if not _editing:
		_preview.text = String(c.get("text", "")) if method in ["scene", "text"] else ("(arquivo binário)" if method == "binary" else "")
		_preview.editable = false
	_btn_apply_edit.visible = _editing

func _show_setting(n: String) -> void:
	var c: Dictionary = project_sync.conflicts.get(n, {}) if project_sync != null else {}
	_items.clear()
	_btn_merge.disabled = true
	_btn_edit.disabled = true
	_btn_apply_edit.visible = false
	_btn_mine.disabled = c.is_empty()
	_btn_theirs.disabled = c.is_empty()
	if c.is_empty():
		_title.text = ""
		_desc.text = ""
		_preview.text = ""
		return
	_title.text = n
	var when := Time.get_datetime_string_from_unix_time(int(c.get("t", 0)) + _tz_offset_s(), true)
	_desc.text = "[b]Configuração do projeto mudada aqui e no host[/b] — host: [b]%s[/b] · detectado %s\nA sessão está usando o valor do host. [b]Manter a minha[/b] aplica o seu valor de novo e o envia para todos; [b]Usar a do host[/b] encerra a pendência.%s" % [
		String(c.get("who", "host")).replace("[", "[lb]"), when,
		("\n[color=#9aa0a6]O project.godot de antes está em %s[/color]" % String(c["backup"])) if not String(c.get("backup", "")).is_empty() else ""]
	var root := _items.create_item()
	var ti := _items.create_item(root)
	ti.set_text(0, n)
	ti.set_text(1, "—")
	ti.set_text(2, project_sync.describe_mine(n))
	ti.set_tooltip_text(2, project_sync.describe_mine(n))
	ti.set_text(3, String(c.get("host", "")))
	ti.set_tooltip_text(3, String(c.get("host", "")))
	_preview.text = ""
	_preview.editable = false

func _on_item_edited() -> void:
	var ti := _items.get_edited()
	if ti == null or _selected.is_empty():
		return
	var which: String = ["a", "b", "ab", "ba"][clampi(int(ti.get_range(4)), 0, 3)]
	reconciler.set_choice(_selected, ti.get_metadata(0), which)

func _start_edit() -> void:
	_editing = true
	_preview.editable = true
	_btn_apply_edit.visible = true
	_msg.text = "Edite o resultado acima (remova os marcadores <<<<<<< ======= >>>>>>>) e clique em Aplicar edição."
	_preview.grab_focus()

func _decide(choice: String) -> void:
	if _selected.is_empty():
		return
	var err := ""
	if _selected.begins_with("setting:"):
		err = project_sync.resolve(_selected.trim_prefix("setting:"), choice) if choice in ["mine", "theirs"] else "escolha uma das versões"
	else:
		err = reconciler.resolve(_selected, choice, _preview.text if choice == "manual" else "")
	_msg.text = err
	if err.is_empty():
		_editing = false
		_preview.editable = false
		_btn_apply_edit.visible = false
	_refresh_list()

func _bulk(choice: String) -> void:
	var errs: Array = reconciler.resolve_all(choice)
	if project_sync != null and choice in ["mine", "theirs"]:
		for n in project_sync.conflicts.keys():
			var e := project_sync.resolve(String(n), choice)
			if not e.is_empty():
				errs.append("%s: %s" % [n, e])
	_msg.text = "" if errs.is_empty() else "Alguns não puderam ser resolvidos:\n" + "\n".join(errs)
	_refresh_list()

# ------------------------------------------------------------------ state

func _process(delta: float) -> void:
	# only while the "Estado" page is on screen
	if not visible or _tabs.current_tab != 1:
		return
	_state_accum += delta
	if _state_accum >= 0.5:
		_state_accum = 0.0
		_refresh_state(false)

func _refresh_state(force: bool) -> void:
	if file_sync == null:
		return
	_state_label.text = file_sync.overview_text()
	var rows: Array = file_sync.status_rows()
	if project_sync != null:
		for n in project_sync.conflicts:
			rows.append({"path": "setting:" + String(n), "state": "em conflito", "detail": "configuração do projeto mudada aqui e no host"})
	var sig := str(rows)
	if sig == _state_sig and not force:
		return
	_state_sig = sig
	_state.clear()
	var root := _state.create_item()
	var colors := {"em conflito": Color(0.95, 0.6, 0.3), "baixando": Color(0.5, 0.75, 1.0), "enviando": Color(0.5, 0.75, 1.0),
		"aguardando host": Color(0.9, 0.8, 0.4), "aceito, chegando": Color(0.5, 0.75, 1.0),
		"aguardando fechar": Color(0.9, 0.8, 0.4), "apagar ao fechar": Color(0.9, 0.8, 0.4)}
	for r in rows:
		var it := _state.create_item(root)
		var p := String(r["path"])
		it.set_text(0, ("⚙ " + p.trim_prefix("setting:")) if p.begins_with("setting:") else p.trim_prefix("res://"))
		it.set_metadata(0, p)
		it.set_text(1, String(r["state"]))
		it.set_custom_color(1, colors.get(String(r["state"]), Color(0.8, 0.8, 0.8)))
		it.set_text(2, String(r["detail"]))
		it.set_tooltip_text(2, String(r["detail"]))
	if rows.is_empty():
		var it2 := _state.create_item(root)
		it2.set_text(0, "Tudo em dia." if file_sync.session.is_active_session else "—")

# ------------------------------------------------------------------ history

func _refresh_history() -> void:
	if store == null:
		return
	_hist.clear()
	var root := _hist.create_item()
	for i in range(store.history.size() - 1, -1, -1):
		var e: Dictionary = store.history[i]
		var ti := _hist.create_item(root)
		ti.set_text(0, Time.get_datetime_string_from_unix_time(int(e.get("t", 0)) + _tz_offset_s(), true))
		ti.set_text(1, String(e.get("path", "")).trim_prefix("res://"))
		ti.set_text(2, String(e.get("action", "")) + ("" if String(e.get("detail", "")).is_empty() else " — " + String(e["detail"])))
		ti.set_text(3, String(e.get("backup", "")).trim_prefix("res://"))
		ti.set_metadata(0, e)
	_btn_restore.disabled = true

func _restore_selected() -> void:
	var ti := _hist.get_selected()
	if ti == null:
		return
	var e: Dictionary = ti.get_metadata(0)
	var bk := String(e.get("backup", ""))
	var path := String(e.get("path", ""))
	if bk.is_empty() or not FileAccess.file_exists(bk):
		_hist_msg.text = "A cópia %s não existe mais." % bk
		return
	if path == "res://project.godot":
		# the editor keeps the settings in memory and would write them over a restored file
		_hist_msg.text = "As configurações do projeto não são restauradas por aqui (a Godot sobrescreveria o arquivo): abra a cópia em %s e ajuste os valores em Projeto ▸ Configurações do Projeto." % bk
		return
	if reconciler.is_held(path):
		_hist_msg.text = "Este arquivo está em conflito agora: decida o conflito primeiro."
		return
	var r := file_sync.write_local(path, FileAccess.get_file_as_bytes(bk))
	if r == "!":
		_hist_msg.text = "Não foi possível restaurar %s." % path
		return
	store.add_history(path, "restaurado a partir do backup", bk.trim_prefix("res://"), r)
	file_sync.announce_file(path)   # sent to the session as a normal change (version-checked by the host)
	if after_restore.is_valid():
		after_restore.call(path)
	_hist_msg.text = "%s restaurado." % path.trim_prefix("res://")
	_refresh_history()
	_refresh_history()

static func _tz_offset_s() -> int:
	return int(Time.get_time_zone_from_system().get("bias", 0)) * 60
