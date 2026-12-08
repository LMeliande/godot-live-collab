@tool
class_name GLCChat
extends RefCounted
## Session chat: public and private messages, join / leave and other system lines, unread counter.
##
## * Messages go through the host, which stamps who sent them (name / color from the session's peer
##   table: nobody can write in someone else's name), the time, and keeps the last MAX_HISTORY public
##   messages so people who join later see the conversation.
## * Private messages (`to` = a peer id) are delivered only to that person (and echoed to the sender).
## * Tiny reliable messages on the normal control channel: they never wait behind file transfers and
##   never delay live editing.

signal message_added(msg: Dictionary)
signal unread_changed(count: int)

const MSG := "ch.msg"
const HIST := "ch.hist"
const MAX_LEN := 2000
const MAX_HISTORY := 200
const MAX_LOCAL := 500

var session: GLCSessionManager
## [{id, t (unix s), from (peer id, 0 = system), name, color, text, to (0 = everyone), private, system}]
var messages: Array = []
var unread: int = 0
## Set by the UI: true while the chat is on screen (no unread count, no notification).
var visible: bool = false

var _host_history: Array = []
var _next_id: int = 1
var _joined_ms: int = -100000

func _init(p_session: GLCSessionManager) -> void:
	session = p_session
	session.register(MSG, _on_msg, "bcast")
	session.register(HIST, _on_hist, "direct")
	session.session_started.connect(func(is_host: bool):
		_host_history.clear()
		_joined_ms = Time.get_ticks_msec()
		system("Você criou a sessão" if is_host else "Você entrou na sessão"))
	session.session_ended.connect(func(reason: String): system("Sessão encerrada: " + reason))
	session.peer_joined.connect(_on_peer_joined)
	session.peer_left.connect(func(_id, info): system("%s saiu" % String(info.get("name", "?"))))

## Sends `text` to everyone (to = 0) or privately to one peer id. Returns "" or why it was not sent.
func send(text: String, to: int = 0) -> String:
	text = _clean(text)
	if text.is_empty():
		return "mensagem vazia"
	if not session.is_active_session:
		return "fora de uma sessão"
	if to != 0 and not session.peers.has(to):
		return "essa pessoa não está mais na sessão"
	var me := session.local_id()
	var msg := _stamp({"text": text, "to": to}, me)
	_add(msg, true)
	if session.is_hosting:
		if to == 0:
			_remember(msg)
			session.bcast(MSG, msg)
		elif to != 1:
			session.send_to(to, MSG, msg)
	else:
		session.bcast(MSG, {"text": text, "to": to})
	return ""

## A line from the plugin itself (joins, conflicts...). Local only.
func system(text: String) -> void:
	_add({"id": _next_id, "t": int(Time.get_unix_time_from_system()), "from": 0, "name": "", "color": Color(0.6, 0.6, 0.6),
		"text": text, "to": 0, "private": false, "system": true}, true)

func mark_read() -> void:
	if unread != 0:
		unread = 0
		unread_changed.emit(0)

# ------------------------------------------------------------------ network

func _on_msg(sender: int, p: Dictionary, meta: Dictionary) -> Variant:
	if String(meta.get("stage", "")) == "host":
		var text := _clean(String(p.get("text", "")))
		if text.is_empty():
			meta["drop"] = true
			return null
		var to := int(p.get("to", 0))
		var msg := _stamp({"text": text, "to": to}, sender)
		if to == 0:
			_remember(msg)
			_add(msg, false)
			return msg   # relayed to everybody except the sender
		meta["drop"] = true
		if to == 1:
			_add(msg, false)
		elif session.peers.has(to):
			session.send_to(to, MSG, msg)
		return null
	# client: a stamped message from the host
	_add(_sanitize_incoming(p), false)
	return null

func _on_peer_joined(id: int, info: Dictionary) -> void:
	# (right after joining, the people already in the session are listed as "joined": say it right)
	var already := not session.is_hosting and Time.get_ticks_msec() - _joined_ms < 4000
	system("%s %s" % [String(info.get("name", "?")), "está na sessão" if already else "entrou"])
	if session.is_hosting and not _host_history.is_empty():
		session.send_to(id, HIST, {"messages": _host_history})

func _on_hist(sender: int, p: Dictionary, _meta: Dictionary) -> void:
	if session.is_hosting or sender != 1:
		return
	# messages already on screen (seen live before a reconnect, or our own echo, whose time may differ
	# by a second from the host's stamp) are not repeated
	var known := {}
	for m in messages:
		if not bool(m.get("system", false)):
			var k := "%s|%s" % [m.get("from"), m.get("text")]
			if not known.has(k):
				known[k] = []
			(known[k] as Array).append(int(m.get("t", 0)))
	var older: Array = []
	for m in p.get("messages", []):
		if m is Dictionary:
			var s := _sanitize_incoming(m)
			var times: Array = known.get("%s|%s" % [s["from"], s["text"]], [])
			if not times.any(func(t): return absi(int(t) - int(s["t"])) <= 5):
				s["history"] = true
				older.append(s)
	if older.is_empty():
		return
	messages = older + messages
	if messages.size() > MAX_LOCAL:
		messages = messages.slice(messages.size() - MAX_LOCAL)
	for m in older:
		message_added.emit(m)

# ------------------------------------------------------------------ helpers

func _stamp(p: Dictionary, from: int) -> Dictionary:
	var info: Dictionary = session.peers.get(from, {})
	var to := int(p.get("to", 0))
	return {"id": 0, "t": int(Time.get_unix_time_from_system()), "from": from, "name": String(info.get("name", "peer %d" % from)),
		"color": info.get("color", Color.WHITE) if info.get("color", Color.WHITE) is Color else Color.WHITE,
		"text": String(p["text"]), "to": to, "private": to != 0, "system": false}

func _sanitize_incoming(p: Dictionary) -> Dictionary:
	var c: Variant = p.get("color", Color.WHITE)
	return {"id": 0, "t": int(p.get("t", Time.get_unix_time_from_system())), "from": int(p.get("from", 1)),
		"name": _clean(String(p.get("name", "?"))).left(40), "color": c if c is Color else Color.WHITE,
		"text": _clean(String(p.get("text", ""))), "to": int(p.get("to", 0)), "private": bool(p.get("private", false)), "system": false}

func _remember(msg: Dictionary) -> void:
	_host_history.append(msg)
	if _host_history.size() > MAX_HISTORY:
		_host_history = _host_history.slice(_host_history.size() - MAX_HISTORY)

func _add(msg: Dictionary, own: bool) -> void:
	msg["id"] = _next_id
	_next_id += 1
	messages.append(msg)
	if messages.size() > MAX_LOCAL:
		messages = messages.slice(messages.size() - MAX_LOCAL)
	if not own and not bool(msg.get("system", false)) and not visible:
		unread += 1
		unread_changed.emit(unread)
	message_added.emit(msg)

## Printable text only (no control characters except newlines and tabs), at most MAX_LEN characters.
static func _clean(text: String) -> String:
	var out := ""
	for i in mini(text.length(), MAX_LEN):
		var c := text.unicode_at(i)
		if c >= 32 or c == 10 or c == 9:
			out += String.chr(c)
	return out.strip_edges()

## Text of a message as BBCode, with res:// paths turned into clickable links (meta = the path).
static func to_bbcode(text: String) -> String:
	var safe := text.replace("[", "[lb]")
	var re := RegEx.create_from_string("res://[^\\s\"'<>()\\[\\]]+")
	var out := ""
	var last := 0
	for m in re.search_all(safe):
		var path := m.get_string().rstrip(".,;:!?")
		out += safe.substr(last, m.get_start() - last)
		out += "[url=%s]%s[/url]" % [path, path]
		last = m.get_start() + path.length()
	out += safe.substr(last)
	return out
