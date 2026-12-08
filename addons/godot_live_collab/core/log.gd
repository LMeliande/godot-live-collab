@tool
class_name GLCLog
extends RefCounted
## Structured, rate-limited logging shared by every module.
##
## * Levels: DEBUG < INFO < WARNING < ERROR < CRITICAL.
## * The same message (same `key`, or same level + category + text) repeated inside REPEAT_WINDOW_MS is
##   counted instead of printed; when the window closes ONE summary line says how many times it happened.
##   Nothing is dropped silently: the count always reaches the log.
## * Console: DEBUG/INFO only with `verbose`; WARNING as a yellow line (no editor warning counter spam);
##   ERROR/CRITICAL through push_error so they stay visible.
## * Every entry also goes to the in-editor activity feed (listeners) and to a small rotating file in
##   res://.godot/glc/logs/ that the Help window can copy into a bug report.

enum { DEBUG, INFO, WARNING, ERROR, CRITICAL }
const LEVEL_NAMES := ["DEBUG", "INFO", "AVISO", "ERRO", "CRÍTICO"]
const REPEAT_WINDOW_MS := 10000
const HISTORY_MAX := 800
const LOG_DIR := "res://.godot/glc/logs"
const LOG_FILE := "res://.godot/glc/logs/glc.log"
const LOG_MAX_BYTES := 1024 * 1024

## DEBUG and INFO are printed to the console too (the "Log detalhado" option).
static var verbose: bool = false
## Write entries to LOG_FILE (also used by "Copiar diagnóstico").
static var to_file: bool = true
## Last entries: [{t (unix s), level, cat, msg}]
static var history: Array = []
## Tests replace the clock (ms). -1 = real time.
static var fake_now_ms: int = -1

static var _listeners: Array = []        # Callable(entry: Dictionary)
static var _repeat: Dictionary = {}      # key -> {since, count, level, cat, msg}
static var _file: FileAccess = null
static var _last_flush_ms: int = 0

# ------------------------------------------------------------------ public API

static func debug(cat: String, msg: String, key: String = "") -> void:
	_log(DEBUG, cat, msg, key)

static func info(cat: String, msg: String, key: String = "") -> void:
	_log(INFO, cat, msg, key)

static func warn(cat: String, msg: String, key: String = "") -> void:
	_log(WARNING, cat, msg, key)

static func error(cat: String, msg: String, key: String = "") -> void:
	_log(ERROR, cat, msg, key)

## Data loss or a broken session: always shown (console, activity feed and a pop-up).
static func critical(cat: String, msg: String, key: String = "") -> void:
	_log(CRITICAL, cat, msg, key)

static func add_listener(cb: Callable) -> void:
	if not _listeners.has(cb):
		_listeners.append(cb)

static func remove_listener(cb: Callable) -> void:
	_listeners.erase(cb)

## Emits the summaries of repeat windows that have closed. Called a few times per second by the plugin
## (and by tests); cheap when nothing is pending.
static func flush_repeats(force: bool = false) -> void:
	if _repeat.is_empty():
		return
	var now := _now()
	if not force and now - _last_flush_ms < 500:
		return
	_last_flush_ms = now
	for k in _repeat.keys():
		var r: Dictionary = _repeat[k]
		if force or now - int(r["since"]) >= REPEAT_WINDOW_MS:
			_repeat.erase(k)
			if int(r["count"]) > 0:
				_emit(int(r["level"]), String(r["cat"]), "%s  (repetido %d× em %d s)" % [r["msg"], r["count"], maxi(1, (now - int(r["since"])) / 1000)])

## Plain-text dump of the recent history (for bug reports).
static func history_text(max_lines: int = 400) -> String:
	var lines := PackedStringArray()
	var start := maxi(0, history.size() - max_lines)
	for i in range(start, history.size()):
		lines.append(_format(history[i]))
	return "\n".join(lines)

static func clear_history() -> void:
	history.clear()

static func shutdown() -> void:
	flush_repeats(true)
	if _file != null:
		_file.close()
		_file = null
	_listeners.clear()

## Resets every static state (tests).
static func reset_for_tests() -> void:
	history.clear()
	_repeat.clear()
	_listeners.clear()
	_last_flush_ms = 0
	to_file = false

# ------------------------------------------------------------------ internals

static func _now() -> int:
	return fake_now_ms if fake_now_ms >= 0 else Time.get_ticks_msec()

static func _log(level: int, cat: String, msg: String, key: String) -> void:
	var k := key if not key.is_empty() else "%d|%s|%s" % [level, cat, msg]
	var now := _now()
	var r: Variant = _repeat.get(k, null)
	if r != null:
		if now - int(r["since"]) < REPEAT_WINDOW_MS:
			r["count"] = int(r["count"]) + 1
			r["msg"] = msg   # the summary shows the latest wording
			return
		_repeat.erase(k)
		if int(r["count"]) > 0:
			_emit(int(r["level"]), String(r["cat"]), "%s  (repetido %d× em %d s)" % [r["msg"], r["count"], maxi(1, (now - int(r["since"])) / 1000)])
	_repeat[k] = {"since": now, "count": 0, "level": level, "cat": cat, "msg": msg}
	if _repeat.size() > 512:
		flush_repeats(true)
	_emit(level, cat, msg)

static func _emit(level: int, cat: String, msg: String) -> void:
	var e := {"t": Time.get_unix_time_from_system(), "level": level, "cat": cat, "msg": msg}
	history.append(e)
	if history.size() > HISTORY_MAX:
		history = history.slice(history.size() - HISTORY_MAX)
	_console(e)
	if to_file:
		_write_file(e)
	for cb in _listeners.duplicate():
		if (cb as Callable).is_valid():
			(cb as Callable).call(e)

static func _console(e: Dictionary) -> void:
	var level: int = e["level"]
	var line := "[Live Collab] %s" % e["msg"]
	match level:
		DEBUG, INFO:
			if verbose:
				print_rich("[color=gray]%s[/color]" % line.replace("[", "[lb]"))
		WARNING:
			print_rich("[color=yellow]%s[/color]" % line.replace("[", "[lb]"))
		_:
			push_error(line)

static func _format(e: Dictionary) -> String:
	# local time, like the backups folder names (the unix time is UTC)
	var bias := int(Time.get_time_zone_from_system().get("bias", 0))
	var dt := Time.get_datetime_string_from_unix_time(int(e["t"]) + bias * 60, true)
	return "%s %-7s %-8s %s" % [dt, LEVEL_NAMES[int(e["level"])], e["cat"], e["msg"]]

static func _write_file(e: Dictionary) -> void:
	if _file == null:
		if not DirAccess.dir_exists_absolute(LOG_DIR):
			DirAccess.make_dir_recursive_absolute(LOG_DIR)
		if FileAccess.file_exists(LOG_FILE) and FileAccess.get_size(LOG_FILE) > LOG_MAX_BYTES:
			DirAccess.rename_absolute(LOG_FILE, LOG_FILE + ".1")
		_file = FileAccess.open(LOG_FILE, FileAccess.READ_WRITE if FileAccess.file_exists(LOG_FILE) else FileAccess.WRITE)
		if _file == null:
			to_file = false   # read-only project folder: keep logging to the editor only
			return
		_file.seek_end()
	_file.store_line(_format(e))
	if int(e["level"]) >= ERROR:
		_file.flush()
	if _file.get_position() > LOG_MAX_BYTES:
		_file.close()
		_file = null
