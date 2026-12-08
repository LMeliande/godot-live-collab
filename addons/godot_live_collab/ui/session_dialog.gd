@tool
class_name GLCSessionDialog
extends ConfirmationDialog
## "Live Collab ▸ Hospedar sessão…" / "Entrar em sessão…": everything needed to start, in one small dialog.

signal host_requested(port: int, password: String, user_name: String, color: Color)
signal join_requested(address: String, port: int, password: String, user_name: String, color: Color)

const LanDiscovery := preload("res://addons/godot_live_collab/core/lan_discovery.gd")

var discovery: LanDiscovery
var dialog_mode: String = "join"   # join | host

var _intro: Label
var _name: LineEdit
var _color: ColorPickerButton
var _found_title: Label
var _found: ItemList
var _found_sig: String = ""
var _addr_label: Label
var _addr: LineEdit
var _port: SpinBox
var _pw: LineEdit
var _hint: Label
var _accum: float = 0.0

func _init() -> void:
	min_size = Vector2i(460, 0)
	var box := VBoxContainer.new()
	add_child(box)
	_intro = Label.new()
	_intro.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_intro.custom_minimum_size = Vector2(420, 0)
	box.add_child(_intro)
	var grid := GridContainer.new()
	grid.columns = 2
	box.add_child(grid)
	_name = _row(grid, "Seu nome", LineEdit.new())
	_color = ColorPickerButton.new()
	_color.custom_minimum_size = Vector2(0, 26)
	_row(grid, "Sua cor", _color)
	_found_title = Label.new()
	_found_title.text = "Sessões na rede local / VPN (clique duplo para entrar):"
	box.add_child(_found_title)
	_found = ItemList.new()
	_found.custom_minimum_size = Vector2(0, 90)
	_found.item_selected.connect(_on_found_selected)
	_found.item_activated.connect(func(i):
		_on_found_selected(i)
		_on_confirmed())
	box.add_child(_found)
	var grid2 := GridContainer.new()
	grid2.columns = 2
	box.add_child(grid2)
	_addr = LineEdit.new()
	_addr.placeholder_text = "ex.: 192.168.0.10 ou 26.x.x.x (Radmin VPN)"
	_addr_label = Label.new()
	_addr_label.text = "IP do host"
	grid2.add_child(_addr_label)
	_addr.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	grid2.add_child(_addr)
	_port = _row(grid2, "Porta", SpinBox.new())
	_port.min_value = 1024
	_port.max_value = 65535
	_pw = _row(grid2, "Senha", LineEdit.new())
	_pw.secret = true
	_pw.placeholder_text = "(opcional; não é salva)"
	_hint = Label.new()
	_hint.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_hint.custom_minimum_size = Vector2(420, 0)
	_hint.modulate = Color(1, 1, 1, 0.65)
	box.add_child(_hint)
	confirmed.connect(_on_confirmed)
	_name.text_submitted.connect(func(_t): _submit())
	_addr.text_submitted.connect(func(_t): _submit())
	_pw.text_submitted.connect(func(_t): _submit())

func _row(grid: GridContainer, label: String, ctl: Control) -> Variant:
	var l := Label.new()
	l.text = label
	grid.add_child(l)
	ctl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	grid.add_child(ctl)
	return ctl

func open(p_mode: String) -> void:
	dialog_mode = p_mode
	var hosting := dialog_mode == "host"
	title = "Hospedar sessão" if hosting else "Entrar em sessão"
	ok_button_text = "Hospedar" if hosting else "Entrar"
	_intro.text = ("Você vira o host: os outros entram no seu endereço e a sessão passa pelo seu editor. Seus arquivos são a referência para quem entra; quem trabalhou separado tem o trabalho mesclado (Live Collab ▸ Conflitos)." if hosting
		else "Escolha uma sessão encontrada ou digite o IP do host. Antes de sincronizar, suas cenas e scripts abertos são salvos e comparados com os do host: mudanças dos dois lados são mescladas, nada é sobrescrito sem cópia.")
	_name.text = GLCSettings.default_name()
	_color.color = GLCSettings.get_value("color")
	_addr.text = String(GLCSettings.get_value("address"))
	_port.value = int(GLCSettings.get_value("port"))
	_pw.text = ""
	for c in [_found_title, _found, _addr_label, _addr]:
		c.visible = not hosting
	_hint.text = "Rede: somente LAN/VPN (Radmin VPN, Hamachi, ZeroTier…). Libere a porta UDP %d no firewall do host." % int(_port.value) if hosting else ""
	_found_sig = ""
	_refresh_found()
	popup_centered()
	(_name if _name.text.is_empty() else (_pw if hosting else _addr)).grab_focus()

func _process(delta: float) -> void:
	if not visible or dialog_mode != "join":
		return
	_accum += delta
	if _accum >= 0.5:
		_accum = 0.0
		_refresh_found()

func _refresh_found() -> void:
	if discovery == null or dialog_mode != "join":
		return
	if discovery.enabled:
		discovery.keep_browsing(3.0)
	var lst: Array = discovery.list()
	var sig := str(lst.map(func(e): return "%s%s%d%d" % [e["sid"], e["ip"], int(e["port"]), int(e["peers"])]))
	if sig == _found_sig:
		return
	_found_sig = sig
	_found.clear()
	for e in lst:
		var proj := String(e["project"])
		var txt := "%s%s — %s:%d (%s) · %d pessoa(s)%s" % [e["name"], (" · " + proj) if not proj.is_empty() else "", e["ip"], int(e["port"]), e["label"], int(e["peers"]), "  🔒" if bool(e["pw"]) else ""]
		if int(e.get("version", 0)) != GLCProtocol.VERSION:
			txt += "  (versão diferente do plugin)"
		var idx := _found.add_item(txt)
		_found.set_item_metadata(idx, e)
	_hint.text = ("Procurando sessões… (descoberta automática desligada nas Opções)" if not discovery.enabled
		else ("Nenhuma sessão encontrada ainda. Com Radmin VPN, quem está na mesma rede aparece aqui; ou digite o IP." if lst.is_empty() else ""))

func _on_found_selected(i: int) -> void:
	var e: Variant = _found.get_item_metadata(i)
	if e is Dictionary:
		_addr.text = String(e["ip"])
		_port.value = int(e["port"])
		if bool(e.get("pw", false)) and _pw.text.is_empty():
			_pw.grab_focus()

func _submit() -> void:
	_on_confirmed()

func _on_confirmed() -> void:
	var nm := _name.text.strip_edges()
	GLCSettings.set_value("name", nm)
	GLCSettings.set_value("color", _color.color)
	GLCSettings.set_value("port", int(_port.value))
	if dialog_mode == "host":
		host_requested.emit(int(_port.value), _pw.text, nm, _color.color)
	else:
		var a := _addr.text.strip_edges()
		GLCSettings.set_value("address", a)
		join_requested.emit(a, int(_port.value), _pw.text, nm, _color.color)
	hide()
