@tool
class_name GLCCollabDock
extends VBoxContainer
## Control panel of the plugin (hosted inside an EditorDock, or a classic dock on older versions).

signal host_requested(port: int, password: String, user_name: String, color: Color)
signal join_requested(address: String, port: int, password: String, user_name: String, color: Color)
signal disconnect_requested()
signal reconnect_requested()
signal option_changed(key: String, value: Variant)
signal resync_requested()
signal rescan_files_requested()
signal open_backups_requested()
signal open_conflicts_requested()
signal open_history_requested()
signal open_file_requested(path: String)
signal handover_requested(peer_id: int)

var session: GLCSessionManager
var scenes: GLCSceneTreeSync
var scripts: GLCScriptLiveSync
var files: GLCFileSync
var project_settings: GLCProjectSettingsSync
var chat: GLCChat:
	set(v):
		chat = v
		if chat != null:
			chat.message_added.connect(_on_chat_message)
			chat.unread_changed.connect(func(_n): _update_chat_title())
			_render_chat()
const LanDiscovery := preload("res://addons/godot_live_collab/core/lan_discovery.gd")
var discovery: LanDiscovery

var _tabs: TabContainer
var _chat_page: Control
var _chat_log: RichTextLabel
var _chat_to: OptionButton
var _chat_input: LineEdit
var _chat_hint: Label
var _chat_peers_sig: String = ""
var _people_sig: String = ""
var _conflicts_label: Label
var _conflicts_btn: Button
var _handover_btn: Button

var _status: Label
var _status_dot: ColorRect
var _name_edit: LineEdit
var _color_btn: ColorPickerButton
var _found_box: VBoxContainer
var _found: ItemList
var _found_hint: Label
var _found_sig: String = ""
var _copy_btn: Button
var _address: LineEdit
var _port: SpinBox
var _password: LineEdit
var _btn_host: Button
var _btn_join: Button
var _btn_leave: Button
var _btn_reconnect: Button
var _share_label: RichTextLabel
var _people: Tree
var _log: RichTextLabel
var _files_label: Label
var _scenes_label: Label
var _checks: Dictionary = {}
var _refresh_accum: float = 0.0
var _log_lines: int = 0

func _ready() -> void:
	name = "Live Collab"
	# small minimum height: long pages scroll instead of forcing the editor layout (docks, bottom panel)
	custom_minimum_size = Vector2(260, 160)
	size_flags_horizontal = Control.SIZE_EXPAND_FILL
	size_flags_vertical = Control.SIZE_EXPAND_FILL
	_build()
	_render_chat()
	set_process(true)

func _process(delta: float) -> void:
	# nothing to draw while the dock is hidden (another tab in front, collapsed...): no work at all
	var shown := is_visible_in_tree()
	if chat != null:
		var chat_shown := shown and _tabs != null and _tabs.get_current_tab_control() == _chat_page
		if chat.visible != chat_shown:
			chat.visible = chat_shown
			if chat_shown:
				chat.mark_read()
	if not shown:
		return
	_refresh_accum += delta
	if _refresh_accum >= 0.5:
		_refresh_accum = 0.0
		refresh()

## Brings one page of the dock to the front ("Sessão", "Chat", "Pessoas", "Atividade", "Arquivos", "Opções").
func show_tab(tab_name: String) -> void:
	if _tabs == null:
		return
	for i in _tabs.get_tab_count():
		if _tabs.get_tab_control(i).name == tab_name:
			_tabs.current_tab = i
			break
	if tab_name == "Chat" and _chat_input != null:
		_chat_input.call_deferred("grab_focus")

# ------------------------------------------------------------------ construction

func _build() -> void:
	var head := HBoxContainer.new()
	_status_dot = ColorRect.new()
	_status_dot.custom_minimum_size = Vector2(10, 10)
	_status_dot.color = Color(0.5, 0.5, 0.5)
	var dot_holder := CenterContainer.new()
	dot_holder.add_child(_status_dot)
	head.add_child(dot_holder)
	_status = Label.new()
	_status.text = "Desconectado"
	_status.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_status.clip_text = true
	head.add_child(_status)
	add_child(head)

	var tabs := TabContainer.new()
	tabs.size_flags_vertical = Control.SIZE_EXPAND_FILL
	add_child(tabs)
	_tabs = tabs

	# ---- Sessão
	var sess := VBoxContainer.new()
	sess.name = "Sessão"
	_add_scroll_page(tabs, sess)
	var grid := GridContainer.new()
	grid.columns = 2
	sess.add_child(grid)
	_name_edit = _row(grid, "Seu nome", LineEdit.new())
	_name_edit.text = GLCSettings.default_name()
	_name_edit.text_changed.connect(func(t): GLCSettings.set_value("name", t))
	_color_btn = ColorPickerButton.new()
	_color_btn.color = GLCSettings.get_value("color")
	_color_btn.custom_minimum_size = Vector2(0, 26)
	_color_btn.color_changed.connect(func(c): GLCSettings.set_value("color", c))
	_row(grid, "Sua cor", _color_btn)

	# sessions found on the LAN / VPN
	_found_box = VBoxContainer.new()
	sess.add_child(_found_box)
	var found_title := Label.new()
	found_title.text = "Sessões encontradas na rede local / VPN:"
	_found_box.add_child(found_title)
	_found = ItemList.new()
	_found.custom_minimum_size = Vector2(0, 64)
	_found.auto_height = true
	_found.tooltip_text = "Clique para preencher o endereço; clique duplo para entrar."
	_found.item_selected.connect(_on_found_selected)
	_found.item_activated.connect(_on_found_activated)
	_found_box.add_child(_found)
	_found_hint = Label.new()
	_found_hint.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_found_hint.custom_minimum_size = Vector2(200, 0)   # (wrapped text measured at zero width grows one character per line)
	_found_hint.modulate = Color(1, 1, 1, 0.6)
	_found_hint.text = "Procurando… (ou digite o IP do host abaixo)"
	_found_box.add_child(_found_hint)

	var grid2 := GridContainer.new()
	grid2.columns = 2
	sess.add_child(grid2)
	_address = _row(grid2, "IP do host", LineEdit.new())
	_address.text = String(GLCSettings.get_value("address"))
	_address.placeholder_text = "ex.: 192.168.0.10 ou 26.x.x.x (Radmin)"
	_address.text_changed.connect(func(t): GLCSettings.set_value("address", t))
	grid = grid2
	_port = _row(grid, "Porta", SpinBox.new())
	_port.min_value = 1024
	_port.max_value = 65535
	_port.value = int(GLCSettings.get_value("port"))
	_port.value_changed.connect(func(v): GLCSettings.set_value("port", int(v)))
	_password = _row(grid, "Senha", LineEdit.new())
	_password.secret = true
	_password.placeholder_text = "(opcional, não é salva)"
	var buttons := HBoxContainer.new()
	sess.add_child(buttons)
	_btn_host = Button.new()
	_btn_host.text = "Hospedar"
	_btn_host.tooltip_text = "Você vira o host: a sessão passa por você e outros entram no seu endereço."
	_btn_host.pressed.connect(_on_host_pressed)
	buttons.add_child(_btn_host)
	_btn_join = Button.new()
	_btn_join.text = "Entrar"
	_btn_join.pressed.connect(_on_join_pressed)
	buttons.add_child(_btn_join)
	_btn_leave = Button.new()
	_btn_leave.text = "Sair"
	_btn_leave.pressed.connect(func(): disconnect_requested.emit())
	buttons.add_child(_btn_leave)
	_btn_reconnect = Button.new()
	_btn_reconnect.text = "Reconectar"
	_btn_reconnect.pressed.connect(func(): reconnect_requested.emit())
	buttons.add_child(_btn_reconnect)
	_share_label = RichTextLabel.new()
	_share_label.bbcode_enabled = true
	_share_label.fit_content = true
	_share_label.selection_enabled = true
	_share_label.scroll_active = false
	sess.add_child(_share_label)
	_copy_btn = Button.new()
	_copy_btn.text = "Copiar endereço"
	_copy_btn.tooltip_text = "Copia IP:porta para a área de transferência (prefere o IP do Radmin VPN, se houver)."
	_copy_btn.pressed.connect(_on_copy_pressed)
	_copy_btn.visible = false
	sess.add_child(_copy_btn)
	_scenes_label = Label.new()
	_scenes_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_scenes_label.custom_minimum_size = Vector2(200, 0)   # (wrapped text measured at zero width grows one character per line)
	sess.add_child(_scenes_label)

	# ---- Chat
	var ch := VBoxContainer.new()
	ch.name = "Chat"
	tabs.add_child(ch)
	_chat_page = ch
	_chat_log = RichTextLabel.new()
	_chat_log.bbcode_enabled = true
	_chat_log.scroll_following = true
	_chat_log.selection_enabled = true
	_chat_log.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_chat_log.meta_clicked.connect(func(m): open_file_requested.emit(String(m)))
	ch.add_child(_chat_log)
	_chat_hint = Label.new()
	_chat_hint.modulate = Color(1, 1, 1, 0.6)
	_chat_hint.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_chat_hint.custom_minimum_size = Vector2(200, 0)   # (wrapped text measured at zero width grows one character per line)
	_chat_hint.text = "Entre numa sessão para conversar. Caminhos res://… viram links que abrem o arquivo."
	ch.add_child(_chat_hint)
	var crow := HBoxContainer.new()
	ch.add_child(crow)
	_chat_to = OptionButton.new()
	_chat_to.tooltip_text = "Para todos, ou mensagem privada para uma pessoa."
	_chat_to.fit_to_longest_item = false
	_chat_to.custom_minimum_size = Vector2(90, 0)
	_chat_to.add_item("Todos", 0)
	crow.add_child(_chat_to)
	_chat_input = LineEdit.new()
	_chat_input.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_chat_input.placeholder_text = "Mensagem (Enter envia)"
	_chat_input.max_length = GLCChat.MAX_LEN
	_chat_input.text_submitted.connect(func(_t): _send_chat())
	crow.add_child(_chat_input)
	var send := Button.new()
	send.text = "Enviar"
	send.pressed.connect(_send_chat)
	crow.add_child(send)

	# ---- Pessoas
	var ppl := VBoxContainer.new()
	ppl.name = "Pessoas"
	tabs.add_child(ppl)
	_people = Tree.new()
	_people.columns = 4
	_people.set_column_title(0, "Nome")
	_people.set_column_title(1, "Cena")
	_people.set_column_title(2, "IP")
	_people.set_column_title(3, "ms")
	_people.column_titles_visible = true
	_people.hide_root = true
	_people.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_people.set_column_expand(0, true)
	_people.set_column_expand(1, true)
	_people.set_column_expand(2, true)
	_people.set_column_expand(3, false)
	_people.set_column_custom_minimum_width(3, 44)
	ppl.add_child(_people)
	_handover_btn = Button.new()
	_handover_btn.text = "Passar o host para a pessoa selecionada"
	_handover_btn.tooltip_text = "Todos salvam o trabalho aberto e reconectam nessa pessoa, que vira o host (alguns segundos)."
	_handover_btn.visible = false
	_handover_btn.pressed.connect(func():
		var sel := _people.get_selected()
		if sel != null and int(sel.get_metadata(0)) > 1:
			handover_requested.emit(int(sel.get_metadata(0))))
	ppl.add_child(_handover_btn)

	# ---- Atividade
	var act := VBoxContainer.new()
	act.name = "Atividade"
	tabs.add_child(act)
	_log = RichTextLabel.new()
	_log.bbcode_enabled = true
	_log.scroll_following = true
	_log.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_log.selection_enabled = true
	act.add_child(_log)
	var clear := Button.new()
	clear.text = "Limpar"
	clear.pressed.connect(func():
		_log.clear()
		_log_lines = 0)
	act.add_child(clear)

	# ---- Arquivos
	var fl := VBoxContainer.new()
	fl.name = "Arquivos"
	_add_scroll_page(tabs, fl)
	_files_label = Label.new()
	_files_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_files_label.custom_minimum_size = Vector2(200, 0)   # (wrapped text measured at zero width grows one character per line)
	fl.add_child(_files_label)
	_conflicts_label = Label.new()
	_conflicts_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_conflicts_label.custom_minimum_size = Vector2(200, 0)   # (wrapped text measured at zero width grows one character per line)
	_conflicts_label.add_theme_color_override("font_color", Color(0.95, 0.65, 0.3))
	_conflicts_label.visible = false
	fl.add_child(_conflicts_label)
	_conflicts_btn = Button.new()
	_conflicts_btn.text = "Resolver conflitos…"
	_conflicts_btn.visible = false
	_conflicts_btn.pressed.connect(func(): open_conflicts_requested.emit())
	fl.add_child(_conflicts_btn)
	var hist := Button.new()
	hist.text = "Histórico de sincronização…"
	hist.tooltip_text = "O que foi recebido, mesclado ou substituído — e a cópia anterior de cada arquivo, para desfazer."
	hist.pressed.connect(func(): open_history_requested.emit())
	fl.add_child(hist)
	var rescan := Button.new()
	rescan.text = "Verificar arquivos agora"
	rescan.pressed.connect(func(): rescan_files_requested.emit())
	fl.add_child(rescan)
	var backups := Button.new()
	backups.text = "Abrir pasta de backups"
	backups.tooltip_text = "Cópias de arquivos sobrescritos ou apagados por outras pessoas ficam em res://.glc_backup"
	backups.pressed.connect(func(): open_backups_requested.emit())
	fl.add_child(backups)
	_check(fl, "sync_files", "Sincronizar arquivos do projeto (pasta compartilhada)")
	_check(fl, "push_local_files", "Enviar ao host arquivos que só existem aqui")
	_check(fl, "auto_merge", "Mesclar sozinho mudanças dos dois lados que não conflitam")
	_check(fl, "save_before_join", "Salvar cenas e scripts abertos antes de sincronizar")

	# ---- Opções
	var opt := VBoxContainer.new()
	opt.name = "Opções"
	_add_scroll_page(tabs, opt)
	_check(opt, "sync_scene", "Sincronizar cenas e propriedades")
	_check(opt, "sync_scripts", "Sincronizar scripts ao vivo")
	_check(opt, "presence", "Mostrar ponteiros e câmeras de outras pessoas")
	_check(opt, "selection", "Mostrar seleção de outras pessoas")
	_check(opt, "toasts", "Avisos no canto do editor")
	_check(opt, "auto_reconnect", "Reconectar automaticamente")
	_check(opt, "responsive_background", "Tempo real mesmo com a janela da Godot em segundo plano")
	_check(opt, "open_host_scene", "Ao entrar numa sessão, abrir a cena em que o host está")
	_check(opt, "lan_only", "Somente rede local / VPN (Radmin, Hamachi...) — recomendado")
	_check(opt, "discovery", "Procurar e anunciar sessões na rede local")
	_check(opt, "verbose", "Log detalhado no console")
	var resync := Button.new()
	resync.text = "Forçar ressincronização das cenas"
	resync.tooltip_text = "Pede ao host o estado atual de todas as cenas abertas."
	resync.pressed.connect(func(): resync_requested.emit())
	opt.add_child(resync)

## A tab page that scrolls vertically (the tab keeps the page's name as its title).
func _add_scroll_page(tabs: TabContainer, page: Control) -> void:
	var sc := ScrollContainer.new()
	sc.name = page.name
	sc.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	sc.size_flags_vertical = Control.SIZE_EXPAND_FILL
	page.name = "Content"
	page.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	sc.add_child(page)
	tabs.add_child(sc)

func _row(grid: GridContainer, label: String, ctl: Control) -> Variant:
	var l := Label.new()
	l.text = label
	grid.add_child(l)
	ctl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	grid.add_child(ctl)
	return ctl

func _check(parent: Control, key: String, text: String) -> void:
	var c := CheckBox.new()
	c.text = text
	c.button_pressed = bool(GLCSettings.get_value(key))
	c.toggled.connect(func(on):
		GLCSettings.set_value(key, on)
		option_changed.emit(key, on))
	parent.add_child(c)
	_checks[key] = c

# ------------------------------------------------------------------ actions

func _on_host_pressed() -> void:
	host_requested.emit(int(_port.value), _password.text, _name_edit.text.strip_edges(), _color_btn.color)

func _on_join_pressed() -> void:
	join_requested.emit(_address.text.strip_edges(), int(_port.value), _password.text, _name_edit.text.strip_edges(), _color_btn.color)

## An option changed elsewhere (the Live Collab menu): the checkbox follows without emitting again.
func sync_check(key: String, on: bool) -> void:
	var c: CheckBox = _checks.get(key, null)
	if c != null:
		c.set_pressed_no_signal(on)

func _found_entry(index: int) -> Dictionary:
	if index < 0 or index >= _found.item_count:
		return {}
	var md: Variant = _found.get_item_metadata(index)
	return md if md is Dictionary else {}

func _on_found_selected(index: int) -> void:
	var e := _found_entry(index)
	if e.is_empty():
		return
	_address.text = String(e["ip"])
	GLCSettings.set_value("address", _address.text)
	_port.value = int(e["port"])
	if bool(e.get("pw", false)) and _password.text.is_empty():
		_password.grab_focus()

func _on_found_activated(index: int) -> void:
	_on_found_selected(index)
	var e := _found_entry(index)
	if e.is_empty() or session.is_active_session:
		return
	if bool(e.get("pw", false)) and _password.text.is_empty():
		add_log("Essa sessão tem senha: digite-a e clique em Entrar.", 1)
		return
	_on_join_pressed()

func _on_copy_pressed() -> void:
	var addrs := GLCProtocol.local_lan_addresses()
	if addrs.is_empty():
		return
	var best: Dictionary = addrs[0]
	for a in addrs:
		if String(a["label"]) == "Radmin VPN":
			best = a
	DisplayServer.clipboard_set("%s:%d" % [best["ip"], session.session_port])
	add_log("Copiado: %s:%d" % [best["ip"], session.session_port])

func _refresh_found() -> void:
	if discovery == null or _found == null:
		return
	var browsing: bool = not session.is_active_session and discovery.enabled
	_found_box.visible = browsing
	if not browsing:
		return
	# the LAN is only queried while this list is on screen (an idle editor sends nothing)
	if _found_box.is_visible_in_tree():
		discovery.keep_browsing(3.0)
	var lst: Array = discovery.list()
	var sig := ""
	for e in lst:
		sig += "%s|%s|%d|%d|%s;" % [e["sid"], e["ip"], int(e["port"]), int(e["peers"]), e["name"]]
	if sig == _found_sig:
		return
	_found_sig = sig
	var keep_ip := _address.text
	_found.clear()
	for e in lst:
		var proj := String(e["project"])
		var txt := "%s%s — %s:%d (%s) • %d pessoa(s)%s" % [e["name"], (" · " + proj) if not proj.is_empty() else "", e["ip"], int(e["port"]), e["label"], int(e["peers"]), "  [com senha]" if bool(e["pw"]) else ""]
		if int(e.get("version", 0)) != GLCProtocol.VERSION:
			txt += "  (versão diferente do plugin!)"
		var idx := _found.add_item(txt)
		_found.set_item_metadata(idx, e)
		if String(e["ip"]) == keep_ip:
			_found.select(idx)
	_found_hint.text = "Nenhuma sessão encontrada ainda. Dica: com Radmin VPN, todos na mesma rede do Radmin aparecem aqui; ou digite o IP." if lst.is_empty() else "Clique para preencher, clique duplo para entrar."

func add_log(text: String, level: int = 0) -> void:
	if _log == null:
		return
	var col := "#cfd3d8" if level == 0 else ("#e8c46a" if level == 1 else "#ff7b72")
	_log.append_text("[color=#7d8590]%s[/color] [color=%s]%s[/color]\n" % [Time.get_time_string_from_system(), col, text.replace("[", "[lb]")])
	_log_lines += 1
	if _log_lines > 400:
		_log.clear()
		_log_lines = 0

# ------------------------------------------------------------------ chat

func _send_chat() -> void:
	if chat == null or _chat_input == null:
		return
	var to := _chat_to.get_selected_id() if _chat_to.selected >= 0 else 0
	var err: String = chat.send(_chat_input.text, to)
	if err.is_empty():
		_chat_input.clear()
		_chat_hint.visible = false
	elif err != "mensagem vazia":
		_chat_hint.text = "Não enviada: " + err
		_chat_hint.visible = true

static func _clock(t: int) -> String:
	var bias := int(Time.get_time_zone_from_system().get("bias", 0))
	return Time.get_time_string_from_unix_time(t + bias * 60).left(5)

func _chat_line(m: Dictionary) -> String:
	var when := "[color=#7d8590]%s[/color] " % _clock(int(m.get("t", 0)))
	if bool(m.get("system", false)):
		return when + "[i][color=#8b949e]%s[/color][/i]" % String(m["text"]).replace("[", "[lb]")
	var col: Color = m.get("color", Color.WHITE) if m.get("color", Color.WHITE) is Color else Color.WHITE
	var nm := String(m.get("name", "?")).replace("[", "[lb]")
	var priv := ""
	if bool(m.get("private", false)):
		var me := session.local_id() if session != null else 0
		if int(m.get("from", 0)) == me:
			var to_info: Dictionary = session.peers.get(int(m.get("to", 0)), {}) if session != null else {}
			priv = " [color=#c297ff](privado para %s)[/color]" % String(to_info.get("name", "?")).replace("[", "[lb]")
		else:
			priv = " [color=#c297ff](privado)[/color]"
	return when + "[color=#%s][b]%s[/b][/color]%s: %s" % [col.to_html(false), nm, priv, GLCChat.to_bbcode(String(m.get("text", "")))]

func _on_chat_message(m: Dictionary) -> void:
	if _chat_log == null:
		return
	if bool(m.get("history", false)):
		_render_chat()   # older messages from the host go before what is already on screen
		return
	_chat_log.append_text(_chat_line(m) + "\n")
	_update_chat_title()

func _render_chat() -> void:
	if _chat_log == null or chat == null:
		return
	_chat_log.clear()
	for m in chat.messages:
		_chat_log.append_text(_chat_line(m) + "\n")
	_update_chat_title()

func _update_chat_title() -> void:
	if _tabs == null or _chat_page == null or chat == null:
		return
	var idx := _chat_page.get_index()
	_tabs.set_tab_title(idx, "Chat (%d)" % chat.unread if chat.unread > 0 else "Chat")

func _refresh_chat_peers() -> void:
	if _chat_to == null or session == null:
		return
	var me := session.local_id()
	var sig := ""
	for id in session.peers:
		if id != me:
			sig += "%d:%s;" % [id, session.peers[id].get("name", "?")]
	sig += str(session.is_active_session)
	if sig == _chat_peers_sig:
		return
	_chat_peers_sig = sig
	var keep := _chat_to.get_selected_id()
	_chat_to.clear()
	_chat_to.add_item("Todos", 0)
	for id in session.peers:
		if id != me:
			_chat_to.add_item("→ " + String(session.peers[id].get("name", "?")), int(id))
	var idx := _chat_to.get_item_index(keep)
	_chat_to.select(idx if idx >= 0 else 0)
	_chat_hint.visible = not session.is_active_session
	if not session.is_active_session:
		_chat_hint.text = "Entre numa sessão para conversar. Caminhos res://… viram links que abrem o arquivo."
	_chat_input.editable = session.is_active_session

# ------------------------------------------------------------------ refresh

func refresh() -> void:
	if session == null or _status == null:
		return
	var st := session.state
	var txt := ""
	var col := Color(0.55, 0.55, 0.55)
	match st:
		"hosting":
			txt = "Hospedando • %d pessoa(s)" % session.peers.size()
			col = Color(0.35, 0.85, 0.5)
		"connected":
			txt = "Conectado • %d pessoa(s) • %d ms" % [session.peers.size(), session.rtt_ms]
			col = Color(0.35, 0.85, 0.5)
		"connecting", "authenticating":
			txt = "Conectando…"
			col = Color(0.9, 0.75, 0.3)
		"reconnecting":
			txt = "Reconectando…"
			col = Color(0.9, 0.75, 0.3)
		"error":
			txt = "Erro: " + session.last_error
			col = Color(0.95, 0.4, 0.35)
		"disconnected":
			txt = "Desconectado: " + session.last_error
			col = Color(0.95, 0.4, 0.35)
		_:
			txt = "Desconectado"
	_status.text = txt
	_status.tooltip_text = txt
	_status_dot.color = col
	var active := session.is_active_session
	_btn_host.disabled = active or st in ["connecting", "authenticating", "reconnecting"]
	_btn_join.disabled = _btn_host.disabled
	_btn_leave.disabled = not active and st not in ["connecting", "authenticating", "reconnecting"]
	_btn_reconnect.visible = st in ["error", "disconnected"]
	_handover_btn.visible = session.is_hosting and session.peers.size() > 1 and not session.is_handing_over()
	_address.editable = not active
	_port.editable = not active
	_password.editable = not active
	# share info
	if session.is_hosting:
		var lines: PackedStringArray = []
		for a in GLCProtocol.local_lan_addresses():
			lines.append("  [b]%s[/b]  (%s%s)" % [a["ip"], a["label"], (" · " + String(a["iface"])) if not String(a["iface"]).is_empty() and String(a["iface"]) != String(a["label"]) else ""])
		if lines.is_empty():
			lines.append("  (nenhuma rede local encontrada — conecte-se à rede ou ao Radmin VPN)")
		var disc := ""
		if discovery != null and discovery.enabled:
			disc = "\nOs colegas na mesma rede veem esta sessão na lista automaticamente." if discovery.host_listening else ("\n[color=#e8c46a]Descoberta automática indisponível: %s[/color]" % discovery.host_listen_error)
		_share_label.text = "[b]Passe para seus colegas[/b] (porta [b]%d[/b], %s):\n%s%s" % [session.session_port, "com senha" if not session.session_password.is_empty() else "sem senha", "\n".join(lines), disc]
		_copy_btn.visible = true
	else:
		_share_label.text = ""
		_copy_btn.visible = false
	_refresh_found()
	_refresh_people()
	_refresh_info()
	_refresh_chat_peers()

func _refresh_people() -> void:
	if _people == null or not _people.is_visible_in_tree():
		return
	var sig := ""
	for id in session.peers:
		var i: Dictionary = session.peers[id]
		sig += "%d|%s|%s|%s|%s|%d;" % [id, i.get("name", ""), i.get("color", ""), i.get("scene", ""), i.get("ip", ""), int(i.get("rtt", 0)) / 10]
	if sig == _people_sig:
		return
	_people_sig = sig
	_people.clear()
	var root := _people.create_item()
	for id in session.peers:
		var info: Dictionary = session.peers[id]
		var it := _people.create_item(root)
		var nm := String(info.get("name", "?"))
		if id == session.local_id():
			nm += " (você)"
		if info.get("host", false):
			nm += " ★"
		it.set_text(0, nm)
		it.set_metadata(0, int(id))
		it.set_custom_color(0, info.get("color", Color.WHITE) if info.get("color", Color.WHITE) is Color else Color.WHITE)
		it.set_text(1, String(info.get("scene", "")).get_file())
		it.set_text(2, String(info.get("ip", "")))
		it.set_text(3, str(int(info.get("rtt", 0))) if id != 1 or not session.is_hosting else "-")

func _refresh_info() -> void:
	var lines: PackedStringArray = []
	if scenes != null and session.is_active_session:
		for path in scenes.bindings:
			var b: GLCSceneTreeSync.Binding = scenes.bindings[path]
			lines.append("%s  %s%s" % ["●" if b.state == "synced" else "◌", String(path).get_file(), ("  (+%d pendentes)" % b.replica.pending_count()) if b.replica != null and b.replica.pending_count() > 0 else ""])
	if scripts != null and session.is_active_session:
		for path in scripts.docs:
			var d: GLCScriptLiveSync.Doc = scripts.docs[path]
			lines.append("%s  %s" % ["●" if d.state == "synced" else "◌", String(path).get_file()])
	_scenes_label.text = ("Em sincronia:\n" + "\n".join(lines)) if not lines.is_empty() else ""
	if files != null and files.reconciler != null:
		var n := files.reconciler.count() + (project_settings.conflicts.size() if project_settings != null else 0)
		_conflicts_label.visible = n > 0
		_conflicts_btn.visible = n > 0
		if n > 0:
			_conflicts_label.text = "%d conflito%s aguardando sua decisão (mudou aqui e no host). Nada foi sobrescrito sem cópia." % [n, "s" if n > 1 else ""]
			_conflicts_btn.text = "Resolver conflitos (%d)…" % n
	if files != null:
		var s := files.stats
		var status := files.status_text()
		_files_label.text = "%s\nRecebidos: %d (%s)   Enviados: %d (%s)\nBackups feitos: %d\nTráfego da sessão: ↑ %s  ↓ %s" % [
			status if not status.is_empty() else "Tudo em dia.",
			s["files_in"], GLCProtocol.human_bytes(int(s["bytes_in"])), s["files_out"], GLCProtocol.human_bytes(int(s["bytes_out"])),
			s["backups"], GLCProtocol.human_bytes(session.bytes_sent), GLCProtocol.human_bytes(session.bytes_received)]
