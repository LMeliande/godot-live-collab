@tool
class_name GLCMainMenu
extends RefCounted
## The "Live Collab" menu in the editor's main menu bar (next to Project / Debug / Editor / Help) and the
## status chip in the editor toolbar.
##
## Godot has no public API for adding a top-level menu: the PopupMenu is added to the editor's MenuBar
## (MenuBar turns every PopupMenu child into a menu, using the editor theme, so it looks native). If that
## MenuBar cannot be found in a future editor layout, the same menu goes to Project ▸ Tools instead.
## The items are rebuilt each time the menu opens, so they always show the current state.

signal action(id: String)

const TITLE := "Live Collab"

var plugin: EditorPlugin
## func() -> Dictionary: {state, active, hosting, status, people, conflicts, unread, can_reconnect}
var state_provider: Callable = Callable()

var popup: PopupMenu
var chip: Button
var _chip_popup: PopupMenu
var _menu_bar: MenuBar = null
var _in_tools: bool = false
var _actions: Array = []        # id -> action name (rebuilt on every fill)
var _dots: Dictionary = {}      # Color -> ImageTexture

const TOGGLES := [
	["sync_scene", "Cenas e propriedades ao vivo"],
	["sync_scripts", "Scripts ao vivo"],
	["sync_files", "Arquivos do projeto"],
	["auto_merge", "Mesclar automaticamente quando não há conflito"],
	["save_before_join", "Salvar cenas/scripts abertos antes de sincronizar"],
	["toasts", "Avisos no canto do editor"],
]

func install(p_plugin: EditorPlugin) -> void:
	plugin = p_plugin
	popup = _new_popup(TITLE)
	_menu_bar = _find_menu_bar(EditorInterface.get_base_control())
	if _menu_bar != null:
		# right before "Help", the last menu of the editor
		var menus: Array = _menu_bar.get_children().filter(func(c): return c is PopupMenu)
		_menu_bar.add_child(popup)
		if not menus.is_empty():
			_menu_bar.move_child(popup, (menus[menus.size() - 1] as Node).get_index())
		var idx := _menu_index(popup)
		if idx >= 0:
			_menu_bar.set_menu_title(idx, TITLE)
	else:
		_in_tools = true
		plugin.add_tool_submenu_item(TITLE, popup)
	# status chip (toolbar)
	chip = Button.new()
	chip.flat = true
	chip.focus_mode = Control.FOCUS_NONE
	chip.tooltip_text = "Live Collab"
	chip.pressed.connect(_open_chip_menu)
	plugin.add_control_to_container(EditorPlugin.CONTAINER_TOOLBAR, chip)
	_chip_popup = _new_popup("LiveCollabChipMenu")
	chip.add_child(_chip_popup)
	refresh_chip()

func uninstall() -> void:
	if chip != null and is_instance_valid(chip):
		plugin.remove_control_from_container(EditorPlugin.CONTAINER_TOOLBAR, chip)
		chip.queue_free()
	chip = null
	if popup != null and is_instance_valid(popup):
		if _in_tools:
			plugin.remove_tool_menu_item(TITLE)
		elif popup.get_parent() != null:
			popup.get_parent().remove_child(popup)
		popup.queue_free()
	popup = null

func _new_popup(n: String) -> PopupMenu:
	var p := PopupMenu.new()
	p.name = n
	p.about_to_popup.connect(func(): _fill(p))
	p.id_pressed.connect(_on_id)
	return p

## The editor's main menu bar (Scene / Project / Debug / Editor / Help): the first MenuBar of the editor
## window that is not inside a sub-editor (the script editor has menus of its own).
static func _find_menu_bar(n: Node) -> MenuBar:
	if n.get_class() in ["ScriptEditor", "EditorBottomPanel", "ShaderEditor"]:
		return null
	if n is MenuBar and (n as MenuBar).get_menu_count() >= 3:
		return n
	for c in n.get_children():
		var r := _find_menu_bar(c)
		if r != null:
			return r
	return null

func _menu_index(p: PopupMenu) -> int:
	var i := 0
	for c in _menu_bar.get_children():
		if c == p:
			return i
		if c is PopupMenu:
			i += 1
	return -1

func is_in_menu_bar() -> bool:
	return _menu_bar != null and popup != null and popup.get_parent() == _menu_bar

# ------------------------------------------------------------------ content

func _st() -> Dictionary:
	return state_provider.call() if state_provider.is_valid() else {}

func _add(p: PopupMenu, text: String, act: String, icon: String = "", disabled: bool = false) -> void:
	var id := _actions.size()
	_actions.append(act)
	var tex := _icon(icon)
	if tex != null:
		p.add_icon_item(tex, text, id)
	else:
		p.add_item(text, id)
	if disabled:
		p.set_item_disabled(p.get_item_index(id), true)

func _fill(p: PopupMenu) -> void:
	_actions.clear()
	p.clear(true)
	var st := _st()
	var active := bool(st.get("active", false))
	var state := String(st.get("state", "idle"))
	# status line
	var id0 := _actions.size()
	_actions.append("")
	p.add_icon_item(_dot(state_color(st)), String(st.get("status", "Desconectado")), id0)
	p.set_item_disabled(p.get_item_index(id0), true)
	p.add_separator()
	if not active and state not in ["connecting", "authenticating", "reconnecting"]:
		_add(p, "Hospedar sessão…", "host", "Play")
		_add(p, "Entrar em sessão…", "join", "AssetLib")
	else:
		_add(p, "Sair da sessão", "leave", "Stop")
	var others: Array = st.get("others", [])
	if bool(st.get("hosting", false)) and not others.is_empty() and not bool(st.get("handing_over", false)):
		var hsub := PopupMenu.new()
		hsub.name = "HandOver"
		hsub.id_pressed.connect(_on_id)
		for o in others:
			var hid := _actions.size()
			_actions.append("handoff:%d" % int(o[0]))
			hsub.add_item(String(o[1]), hid)
		p.add_submenu_node_item("Passar o host para", hsub)
		var tex := _icon("TransitionSync")
		if tex != null:
			p.set_item_icon(p.item_count - 1, tex)
	if bool(st.get("can_reconnect", false)):
		_add(p, "Reconectar", "reconnect", "Reload")
	p.add_separator()
	var unread := int(st.get("unread", 0))
	_add(p, "Chat" + (" (%d nova%s)" % [unread, "s" if unread > 1 else ""] if unread > 0 else ""), "chat", "Script")
	_add(p, "Pessoas e atividade", "dock", "Groups")
	var nc := int(st.get("conflicts", 0))
	_add(p, "Conflitos" + (" (%d)" % nc if nc > 0 else "") + "…", "conflicts", "StatusWarning" if nc > 0 else "")
	_add(p, "Estado da sincronização…", "state", "FileList")
	_add(p, "Histórico de sincronização…", "history", "History")
	p.add_separator()
	var sub := PopupMenu.new()
	sub.name = "Sync"
	sub.id_pressed.connect(_on_id)
	for t in TOGGLES:
		var tid := _actions.size()
		_actions.append("toggle:" + String(t[0]))
		sub.add_check_item(String(t[1]), tid)
		sub.set_item_checked(sub.get_item_index(tid), bool(GLCSettings.get_value(String(t[0]))))
	p.add_submenu_node_item("Sincronização", sub)
	if active and not bool(st.get("hosting", false)):
		_add(p, "Forçar ressincronização das cenas", "resync", "Reload")
	_add(p, "Abrir pasta de backups", "backups", "Folder")
	_add(p, "Mais opções…", "options", "Tools")
	p.add_separator()
	_add(p, "Ajuda e solução de problemas…", "help", "Help")

func _on_id(id: int) -> void:
	if id < 0 or id >= _actions.size():
		return
	var a := String(_actions[id])
	if a.is_empty():
		return
	action.emit(a)

func _open_chip_menu() -> void:
	_chip_popup.reset_size()
	var pos := chip.get_screen_position() + Vector2(0, chip.size.y)
	_chip_popup.popup(Rect2i(Vector2i(pos), Vector2i.ZERO))

# ------------------------------------------------------------------ status chip

static func state_color(st: Dictionary) -> Color:
	if int(st.get("conflicts", 0)) > 0:
		return Color(0.95, 0.6, 0.25)
	match String(st.get("state", "")):
		"hosting", "connected":
			return Color(0.35, 0.85, 0.5)
		"connecting", "authenticating", "reconnecting":
			return Color(0.9, 0.75, 0.3)
		"error", "disconnected":
			return Color(0.95, 0.4, 0.35)
	return Color(0.55, 0.55, 0.55)

## Updates the toolbar chip (cheap: only touches the button when something changed).
func refresh_chip() -> void:
	if chip == null:
		return
	var st := _st()
	var txt := TITLE
	if bool(st.get("active", false)):
		txt += " · %d" % int(st.get("people", 1))
	var nc := int(st.get("conflicts", 0))
	if nc > 0:
		txt += " · %d conflito%s" % [nc, "s" if nc > 1 else ""]
	var unread := int(st.get("unread", 0))
	if unread > 0:
		txt += " · %d msg" % unread
	if chip.text != txt:
		chip.text = txt
	var col := state_color(st)
	var tex := _dot(col)
	if chip.icon != tex:
		chip.icon = tex
	var tip := "Live Collab: %s\nClique para o menu." % String(st.get("status", "Desconectado"))
	if chip.tooltip_text != tip:
		chip.tooltip_text = tip

func _dot(c: Color) -> Texture2D:
	if _dots.has(c):
		return _dots[c]
	var s := int(round(10 * EditorInterface.get_editor_scale()))
	var img := Image.create(s, s, false, Image.FORMAT_RGBA8)
	var r := s / 2.0
	for y in s:
		for x in s:
			var dd := Vector2(x + 0.5 - r, y + 0.5 - r).length()
			var a := clampf(r - dd, 0.0, 1.0)
			img.set_pixel(x, y, Color(c.r, c.g, c.b, a))
	var tex := ImageTexture.create_from_image(img)
	_dots[c] = tex
	return tex

func _icon(n: String) -> Texture2D:
	if n.is_empty():
		return null
	var th := EditorInterface.get_editor_theme()
	if th != null and th.has_icon(n, "EditorIcons"):
		return th.get_icon(n, "EditorIcons")
	return null
