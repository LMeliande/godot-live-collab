@tool
class_name GLCFileSync
extends RefCounted
## Mirrors the project folder (res://) between peers, like a shared directory.
##
## * Everything flows through the host: a change is announced with a tiny *notice*; whoever needs the
##   bytes *pulls* them (the host pulls from the author first). Large files are chunked and drained on a
##   separate ENet channel, so the live editing channel is never starved.
## * Folders are mirrored too (including empty ones): creating, removing and renaming folders replicates.
## * Joining: the client compares three versions of every file: its own, the host's, and the *sync base*
##   (what both had the last time they were in sync, see GLCSyncStore). Changed on one side only -> that
##   side wins (pull / push / delete, with backups); changed on both -> conflict: held aside, merged when
##   possible (GLCReconciler), never overwritten. First synchronization (no base): differing files become
##   conflicts the person decides ("use the host's versions" is one click).
## * Every change sent by a client names the version it was based on ("parent"). The host applies it
##   only if its own copy is still that version, otherwise it answers with its version and the client
##   merges (compare-and-swap): two people saving the same closed file never silently overwrite each other.
## * Afterwards, creates / edits / renames / deletes are detected by a time-sliced scanner (a few times per
##   second, plus immediately after the editor reports a filesystem change) and replicated.
##   Deletions and overwrites always keep a copy in res://.glc_backup/<session>/.
## * Files that are open in the editor (scenes, scripts) are owned by the live layer: their bytes are not
##   overwritten / deleted under your cursor; that happens when you close them.

signal activity(text: String)
signal file_arrived(path: String)
## A file changed on this disk without this editor saving it (external tool, git checkout...).
signal local_file_changed(path: String)
signal progress_changed()

const CHUNK := 192 * 1024
const MAX_FILE_BYTES := 128 * 1024 * 1024
const SCAN_BUDGET_US := 3500
const SCAN_PAUSE_MIN_S := 0.3
const SCAN_PAUSE_MAX_S := 2.5
const STABLE_SCANS := 2
## FileAccess.get_modified_time() has a 1 second resolution: files touched this recently are compared by
## size + content hash, so two saves within the same second are never missed.
const HOT_SECONDS := 3
const HOT_HASH_LIMIT := 2 * 1024 * 1024
## A pull that got no answer for this long may be requested again (sender left, transfer lost...).
const WANT_TIMEOUT_MS := 20000
## A brand-new asset waits (at most this long) for the .import / .uid file the editor writes next to it,
## so every machine ends up with the *same* uid instead of generating its own.
const SIDECAR_WAIT_MS := 4000
const FS_REFRESH_QUIET_MS := 300
const FS_REFRESH_MAX_WAIT_MS := 3000
const BACKUP_DIR := "res://.glc_backup"
const CACHE_FILE := "res://.godot/glc_manifest_cache.json"
const OUT_BACKLOG_LIMIT := 4 * 1024 * 1024
## Files up to this size travel inside their change notice (scripts, scenes, most resources).
const INLINE_LIMIT := 128 * 1024
const IMPORT_EXTS := ["png", "jpg", "jpeg", "webp", "svg", "tga", "bmp", "hdr", "exr", "dds", "ktx", "ktx2",
	"wav", "ogg", "mp3", "glb", "gltf", "fbx", "obj", "blend", "dae", "ttf", "otf", "woff", "woff2", "fnt", "font"]
const UID_EXTS := ["gd", "cs", "gdshader", "gdshaderinc"]
## Files larger than this are hashed on a worker thread (the editor never stalls on a big asset) and
## sent as a stream read chunk by chunk (never the whole file in memory).
const ASYNC_HASH_MIN := 4 * 1024 * 1024
const STREAM_MIN := 4 * 1024 * 1024
const MAX_ACTIVE_STREAMS := 2
const HASH_PENDING := "…"

## A SHA-256 computed on a worker thread (the result is read only after the task completed).
class HashJob extends RefCounted:
	var path: String
	var mtime: int
	var size: int
	var task: int = -1
	var result: String = ""

## A large file being sent chunk by chunk.
class OutStream extends RefCounted:
	var peer: int
	var path: String
	var hash: String = ""
	var size: int = 0
	var n: int = 0
	var idx: int = 0
	var f: FileAccess = null
	var job: HashJob = null

var session: GLCSessionManager
var plugin: EditorPlugin
## Turning it back on during a session re-indexes and reconciles with the host (changes made by others
## while it was off are fetched).
var enabled: bool = true:
	set(v):
		var was := enabled
		enabled = v
		if v and not was and session != null and session.is_active_session:
			_on_session_started(session.is_hosting)
var push_local_only: bool = true
var sidecars_first: bool = true
## func(path: String) -> bool : true if the file is open in the editor and owned by the live layer
var is_live_managed: Callable = Callable()

var manifest: Dictionary = {}          # path -> [sha256, size, mtime]   (what we last synced / know to be on disk)
var dirs: Dictionary = {}              # folder path -> true             (folders we know exist)
var baseline_done: bool = false
var reconcile_state: String = "idle"   # idle | waiting_manifest | pulling | done
var stats: Dictionary = {"bytes_out": 0, "bytes_in": 0, "files_in": 0, "files_out": 0, "backups": 0}

var _scan_stack: Array = []
var _scan_found: Dictionary = {}
var _scan_dirs: Dictionary = {}
var _scanning: bool = false
var _scan_wait: float = 0.0
var _scan_started_ms: int = 0
var _force_scan: bool = false
var _pending_change: Dictionary = {}   # path -> {sig, n, since}
var _missing_count: Dictionary = {}    # path -> consecutive scans without the file
var _dir_new: Dictionary = {}          # folder -> consecutive scans seen (not yet announced)
var _dir_missing: Dictionary = {}      # folder -> consecutive scans missing
var _incoming: Dictionary = {}         # path -> {hash, size, n, chunks, got, from}
var _deferred: Dictionary = {}         # path -> {hash, size, from}      (file is open here: pull later)
var _deferred_del: Dictionary = {}     # path -> sha256 at deletion time (file is open here: delete later)
var _want_sent: Dictionary = {}        # path -> hash
var _want_time: Dictionary = {}        # path -> ms when requested (or when data last arrived)
var _want_from: Dictionary = {}        # path -> peer asked
var _last_want_check_ms: int = 0
var _deferred_rmdir: Dictionary = {}   # folder -> true: removal waits for files still open here
var _last_rmdir_check_ms: int = 0
var _suspect: Dictionary = {}          # path -> true: large file touched twice in one mtime second
var _out_queue: Array = []             # [{peer, path}]
var _notice_queue: Array = []          # throttled notices for the initial push
var _fs_refresh_first_ms: int = 0
var _fs_refresh_last_ms: int = 0
var _backup_stamp: String = ""
var _cache: Dictionary = {}            # path -> [mtime, size, hash] persisted between sessions
var _cache_dirty: bool = false
var _last_cache_save_ms: int = 0
var _expected_pulls: int = 0
var _pulled: int = 0

## Sync base + conflicts (see the header).
var store: GLCSyncStore = GLCSyncStore.new()
var reconciler: GLCReconciler
## Client: path -> hash we sent and the host has not confirmed yet ("" = a deletion). While a path is
## here its live editing does not start (the host must have our version first).
var _await_ack: Dictionary = {}
## Host: path -> {peer, hash}: a client's change accepted, to confirm once it is written here.
var _ack_to: Dictionary = {}
var _base_queue: Array = []            # [[path, hash]] base entries still to record (time-sliced)
var _last_plan: Dictionary = {}        # summary of the last join reconcile (dock / tests)
## Hooks into the live layers (set by the plugin):
##   prepare_join()            save open scenes/scripts so the reconcile sees your latest work
##   live_dirty(path) -> bool  the host's open copy has unsaved edits
##   save_live(path)           save the host's open copy now
##   reload_live(path)         the file was replaced on disk: the open copy (and live session) follow it
var prepare_join: Callable = Callable()
var is_live_bound: Callable = Callable()
var live_dirty: Callable = Callable()
var save_live: Callable = Callable()
var reload_live: Callable = Callable()

func _init(p_session: GLCSessionManager, p_plugin: EditorPlugin) -> void:
	session = p_session
	plugin = p_plugin
	store.load_state()   # (history and pending decisions are visible before any session too)
	reconciler = GLCReconciler.new(self, store)
	session.register(GLCProtocol.F_DONE, _on_done, "direct")
	session.register(GLCProtocol.F_MANIFEST, _on_manifest, "direct")
	session.register(GLCProtocol.F_WANT, _on_want, "direct")
	session.register(GLCProtocol.F_DATA, _on_data, "direct")
	session.register(GLCProtocol.F_NOTICE, _on_notice, "direct")
	session.register(GLCProtocol.F_DEL, _on_delete, "direct")
	session.register(GLCProtocol.F_MOVE, _on_move, "direct")
	session.register(GLCProtocol.F_MKDIR, _on_mkdir, "direct")
	session.register(GLCProtocol.F_RMDIR, _on_rmdir, "direct")
	session.session_started.connect(_on_session_started)
	session.session_ended.connect(_on_session_ended)
	session.peer_left.connect(func(id, _info): drop_transfers_from(id))

func stop() -> void:
	_close_streams()
	_drop_all_incoming()
	_finish_hash_jobs()
	_save_cache(true)
	_flush_base_queue(1000000)
	store.save_state(true)

# ====================================================================== background hashing / streaming

var _hash_jobs: Dictionary = {}   # path -> HashJob
var _baseline_pending: Dictionary = {}   # first index: big files whose hash is still being computed
var _out_active: Array = []       # [OutStream]

func _run_hash_job(job: HashJob) -> void:
	job.result = FileAccess.get_sha256(job.path)   # (worker thread: touches nothing but the job)

## The hash of `path` at (mtime, size) from a worker thread: the hash when ready, HASH_PENDING while it
## is being computed (a job is started if needed).
func _hash_async(path: String, mtime: int, size: int) -> String:
	var job: HashJob = _hash_jobs.get(path, null)
	if job != null and (job.mtime != mtime or job.size != size):
		if WorkerThreadPool.is_task_completed(job.task):
			WorkerThreadPool.wait_for_task_completion(job.task)
			_hash_jobs.erase(path)
			job = null
		else:
			return HASH_PENDING   # an older version is still being hashed: ask again later
	if job == null:
		job = HashJob.new()
		job.path = path
		job.mtime = mtime
		job.size = size
		job.task = WorkerThreadPool.add_task(_run_hash_job.bind(job), false, "GLC sha256")
		_hash_jobs[path] = job
		return HASH_PENDING
	if not WorkerThreadPool.is_task_completed(job.task):
		return HASH_PENDING
	WorkerThreadPool.wait_for_task_completion(job.task)
	_hash_jobs.erase(path)
	# the file must still be the version that was hashed
	if FileAccess.get_modified_time(path) != mtime or FileAccess.get_size(path) != size:
		return HASH_PENDING
	return job.result

## Where a large incoming file is written while its chunks arrive (outside the project tree that is
## scanned and synchronized; moved into place when complete and verified).
const INCOMING_DIR := "res://.godot/glc/incoming"

func _incoming_tmp(path: String, hash: String) -> String:
	return "%s/%s_%s.part" % [INCOMING_DIR, hash.left(16), path.md5_text().left(8)]

## Forgets an incoming transfer, closing and deleting its temporary file if it had one.
func _drop_inc(inc: Dictionary) -> void:
	var f: Variant = inc.get("f", null)
	if f is FileAccess:
		(f as FileAccess).close()
	inc.erase("f")
	var tmp := String(inc.get("tmp", ""))
	if not tmp.is_empty() and FileAccess.file_exists(tmp):
		DirAccess.remove_absolute(tmp)
	inc.erase("tmp")

func _drop_incoming(path: String) -> void:
	var per: Dictionary = _incoming.get(path, {})
	for k in per:
		_drop_inc(per[k])
	_incoming.erase(path)

func _drop_all_incoming() -> void:
	for p in _incoming.keys():
		_drop_incoming(p)
	_incoming.clear()
	# (leftovers of an editor that closed in the middle of a transfer)
	if DirAccess.dir_exists_absolute(INCOMING_DIR):
		for f in DirAccess.get_files_at(INCOMING_DIR):
			if f.ends_with(".part"):
				DirAccess.remove_absolute(INCOMING_DIR + "/" + f)

func _finish_hash_jobs() -> void:
	for p in _hash_jobs:
		WorkerThreadPool.wait_for_task_completion((_hash_jobs[p] as HashJob).task)
	_hash_jobs.clear()

func _close_streams() -> void:
	for s in _out_active:
		if (s as OutStream).f != null:
			(s as OutStream).f.close()
	_out_active.clear()

# ====================================================================== session

func _on_session_started(is_host: bool) -> void:
	if not is_host and prepare_join.is_valid():
		prepare_join.call()   # your unsaved work goes to disk first, so it takes part in the reconcile
	store.load_state()
	reconciler.clear()
	_await_ack.clear()
	_ack_to.clear()
	_base_queue.clear()
	_last_plan = {}
	_backup_stamp = Time.get_datetime_string_from_system().replace(":", "-").replace("T", "_")
	baseline_done = false
	reconcile_state = "waiting_manifest" if not is_host else "done"
	manifest.clear()
	dirs.clear()
	_pending_change.clear()
	_missing_count.clear()
	_dir_new.clear()
	_dir_missing.clear()
	_drop_all_incoming()
	_deferred.clear()
	_deferred_del.clear()
	_want_sent.clear()
	_want_time.clear()
	_want_from.clear()
	_deferred_rmdir.clear()
	_suspect.clear()
	_editor_saved.clear()
	_out_queue.clear()
	_close_streams()
	_baseline_pending.clear()
	_notice_queue.clear()
	_expected_pulls = 0
	_pulled = 0
	_load_cache()
	_start_scan(true)

func _on_session_ended(_reason: String) -> void:
	_scanning = false
	_scan_stack.clear()
	_out_queue.clear()
	_close_streams()
	_drop_all_incoming()
	_notice_queue.clear()
	_flush_base_queue(1000000)
	# held files stay exactly as they are on disk; the next session finds the same conflict again
	if reconciler.count() > 0:
		GLCLog.warn("conflito", "%d arquivo(s) continuam em conflito (seus arquivos não foram alterados); a decisão fica para a próxima sessão" % reconciler.count())
	var removed := store.collect_garbage(reconciler.kept_hashes())
	if removed > 0:
		GLCLog.debug("merge", "%d cópias base antigas removidas" % removed)
	store.save_state(true)
	reconciler.clear()
	_await_ack.clear()
	_ack_to.clear()
	reconcile_state = "idle"
	progress_changed.emit()

## False while live editing of `path` must wait: the join reconcile has not finished, our version is on
## its way to the host, or the file is in conflict.
func live_gate(path: String) -> bool:
	if not enabled or not session.is_active_session or session.is_hosting:
		return true
	if reconcile_state == "waiting_manifest":
		return false
	return not _await_ack.has(path) and not reconciler.is_held(path)

func last_plan() -> Dictionary:
	return _last_plan

func _peer_name(id: int) -> String:
	return String(session.peers.get(id, {}).get("name", "host" if id == 1 else "?"))

## sha256 of the file on disk now ("" = no file).
func disk_hash(path: String) -> String:
	if not FileAccess.file_exists(path):
		return ""
	return FileAccess.get_sha256(path)

## True while `path` is being downloaded (or was asked for and has not arrived yet).
func is_receiving(path: String) -> bool:
	return _incoming.has(path) or _want_sent.has(path)

func status_text() -> String:
	if not session.is_active_session:
		return ""
	var parts: PackedStringArray = []
	if not baseline_done:
		parts.append("indexando arquivos…")
	if reconcile_state == "waiting_manifest":
		parts.append("aguardando lista do host")
	if not _incoming.is_empty():
		parts.append("recebendo %d" % _incoming.size())
	if _expected_pulls > 0 and _pulled < _expected_pulls:
		parts.append("%d/%d baixados" % [_pulled, _expected_pulls])
	if not _out_queue.is_empty() or not _out_active.is_empty() or session.bulk_backlog_bytes() > 0:
		parts.append("enviando %d (%s)" % [_out_queue.size() + _out_active.size(), GLCProtocol.human_bytes(session.bulk_backlog_bytes())])
	if not _deferred.is_empty() or not _deferred_del.is_empty():
		parts.append("%d aguardando você fechar o arquivo" % (_deferred.size() + _deferred_del.size()))
	if reconciler.count() > 0:
		parts.append("%d em conflito" % reconciler.count())
	return ", ".join(parts)

## Every file the synchronization is still working on, for the "Estado" page:
## [{path, state, detail}] with state: baixando | enviando | aguardando host | aceito, chegando |
## aguardando fechar | apagar ao fechar | em conflito.
func status_rows() -> Array:
	var rows: Array = []
	var seen := {}
	for path in reconciler.conflicts:
		var c: Dictionary = reconciler.conflicts[path]
		rows.append({"path": path, "state": "em conflito", "detail": GLCReconcilePlan.describe(String(c.get("kind", ""))) + {"fetching": " · buscando a outra versão", "pushing": " · decisão enviada, aguardando o host"}.get(String(c.get("state", "")), "")})
		seen[path] = true
	for path in _incoming:
		if seen.has(path):
			continue
		var best := 0.0
		var total := 0
		for h in _incoming[path]:
			var inc: Dictionary = _incoming[path][h]
			best = maxf(best, float(inc["got"]) / maxf(1.0, float(inc["n"])))
			total = int(inc["size"])
		rows.append({"path": path, "state": "baixando", "detail": "%d%% de %s" % [int(best * 100.0), GLCProtocol.human_bytes(total)]})
		seen[path] = true
	for path in _want_sent:
		if not seen.has(path):
			rows.append({"path": path, "state": "baixando", "detail": "pedido a %s" % _peer_name(int(_want_from.get(path, 1)))})
			seen[path] = true
	for s: OutStream in _out_active:
		if not seen.has(s.path):
			rows.append({"path": s.path, "state": "enviando", "detail": ("calculando o hash (%s)" % GLCProtocol.human_bytes(s.size)) if s.hash.is_empty() else "%d%% de %s para %s" % [int(100.0 * s.idx / maxf(1.0, s.n)), GLCProtocol.human_bytes(s.size), _peer_name(s.peer)]})
			seen[s.path] = true
	for e in _out_queue:
		var p := String(e["path"])
		if not seen.has(p):
			rows.append({"path": p, "state": "enviando", "detail": "na fila para %s" % _peer_name(int(e["peer"]))})
			seen[p] = true
	for path in _await_ack:
		if not seen.has(path):
			rows.append({"path": path, "state": "aguardando host", "detail": "sua versão foi enviada; o host confirma se ela partiu da versão atual" if not String(_await_ack[path]).is_empty() else "remoção enviada"})
			seen[path] = true
	for path in _ack_to:
		if not seen.has(path):
			rows.append({"path": path, "state": "aceito, chegando", "detail": "versão de %s" % _peer_name(int(_ack_to[path]["peer"]))})
			seen[path] = true
	for path in _deferred:
		if not seen.has(path):
			rows.append({"path": path, "state": "aguardando fechar", "detail": "versão nova de %s; entra quando você fechar o arquivo" % _peer_name(int(_deferred[path].get("from", 1)))})
			seen[path] = true
	for path in _deferred_del:
		if not seen.has(path):
			rows.append({"path": path, "state": "apagar ao fechar", "detail": "apagado por outra pessoa; sai quando você fechar o arquivo"})
			seen[path] = true
	rows.sort_custom(func(a, b): return String(a["path"]) < String(b["path"]))
	return rows

## One line about the session's file synchronization ("" outside a session).
func overview_text() -> String:
	if not session.is_active_session:
		return "Fora de uma sessão. O histórico de decisões continua disponível."
	var parts := PackedStringArray()
	parts.append("%d arquivos acompanhados" % manifest.size())
	match reconcile_state:
		"waiting_manifest":
			parts.append("aguardando a lista do host")
		"pulling":
			parts.append("primeira sincronização: %d/%d recebidos" % [_pulled, _expected_pulls])
	if not _last_plan.is_empty():
		var names := {"pull": "recebidos", "push": "enviados", "delete_local": "apagados aqui", "delete_remote": "apagados no host", "conflict": "em conflito", "same": "iguais", "forget": "apagados dos dois lados"}
		var bits := PackedStringArray()
		for k in _last_plan:
			bits.append("%d %s" % [int(_last_plan[k]), names.get(String(k).to_lower(), String(k))])
		parts.append("na entrada: " + ", ".join(bits))
	return " · ".join(parts)

# ====================================================================== scanner (time sliced)

func request_scan() -> void:
	_force_scan = true

func process(delta: float) -> void:
	if not enabled or not session.is_active_session:
		return
	_drain_out_queue()
	_drain_notice_queue()
	if _scanning:
		_scan_step()
	else:
		_scan_wait -= delta
		if _scan_wait <= 0.0 or _force_scan:
			_start_scan(false)
	_retry_deferred()
	_retry_deferred_rmdirs()
	_retry_stale_wants()
	_maybe_refresh_editor_fs()
	if not _base_queue.is_empty():
		_flush_base_queue(3000)
	store.process()
	if _cache_dirty and Time.get_ticks_msec() - _last_cache_save_ms > 15000:
		_save_cache(false)

## Records queued base entries (each one may store a compressed copy of a text file) for at most
## `budget_us` microseconds.
func _flush_base_queue(budget_us: int) -> void:
	var t0 := Time.get_ticks_usec()
	while not _base_queue.is_empty() and Time.get_ticks_usec() - t0 < budget_us:
		var e: Array = _base_queue.pop_back()
		var path := String(e[0])
		var m: Variant = manifest.get(path, null)
		if m is Array and String(m[0]) == String(e[1]):
			store.set_base(path, String(e[1]))

func _start_scan(baseline: bool) -> void:
	_scanning = true
	_force_scan = false
	_scan_found = {}
	_scan_dirs = {}
	_scan_stack = ["res://"]
	_scan_started_ms = Time.get_ticks_msec()
	if baseline:
		baseline_done = false

func _join(dir: String, name: String) -> String:
	return dir + name if dir.ends_with("/") else dir + "/" + name

func _scan_step() -> void:
	var t0 := Time.get_ticks_usec()
	while not _scan_stack.is_empty() and Time.get_ticks_usec() - t0 < SCAN_BUDGET_US:
		var dir: String = _scan_stack.pop_back()
		for sub in DirAccess.get_directories_at(dir):
			if sub.begins_with(".") or sub in GLCProtocol.EXCLUDED_DIRS:
				continue
			var sp := _join(dir, sub)
			if sp == GLCProtocol.SELF_ADDON_DIR:
				continue
			if GLCProtocol.is_syncable_dir(sp):
				_scan_dirs[sp] = true
			_scan_stack.append(sp)
		for f in DirAccess.get_files_at(dir):
			var fp := _join(dir, f)
			if GLCProtocol.is_syncable_path(fp):
				_scan_found[fp] = FileAccess.get_modified_time(fp)
	if _scan_stack.is_empty():
		_finish_scan()

## [hash, size]; uses the persistent cache unless `force` (recently modified files). With `allow_async`,
## a large file is hashed on a worker thread: [HASH_PENDING, size] until the result is ready.
func _hash_file(path: String, mtime: int, force: bool = false, allow_async: bool = false) -> Array:
	var size := FileAccess.get_size(path)
	if size < 0 or not FileAccess.file_exists(path):
		return ["", 0]
	var c: Variant = _cache.get(path, null)
	# mtime AND size must match: a file copied in from elsewhere keeps its original mtime
	if not force and c is Array and int(c[0]) == mtime and int(c[1]) == size and not String(c[2]).is_empty():
		return [String(c[2]), int(c[1])]
	if size > MAX_FILE_BYTES:
		_cache[path] = [mtime, size, ""]
		return ["", size]
	var h := ""
	if allow_async and size > ASYNC_HASH_MIN:
		h = _hash_async(path, mtime, size)
		if h == HASH_PENDING:
			return [HASH_PENDING, size]
	else:
		h = FileAccess.get_sha256(path)
	_cache[path] = [mtime, size, h]
	_cache_dirty = true
	return [h, size]

func _is_sidecar(path: String) -> bool:
	return path.ends_with(".import") or path.ends_with(".uid")

## True while a new file should still wait for the sidecar the editor generates next to it.
func _waits_for_sidecar(path: String) -> bool:
	var ext := GLCProtocol.ext_of(path)
	if ext in IMPORT_EXTS:
		return not _scan_found.has(path + ".import")
	if ext in UID_EXTS:
		return not _scan_found.has(path + ".uid")
	return false

func _finish_scan() -> void:
	_scanning = false
	var took := (Time.get_ticks_msec() - _scan_started_ms) / 1000.0
	_scan_wait = clampf(took * 4.0, SCAN_PAUSE_MIN_S, SCAN_PAUSE_MAX_S)
	var first := not baseline_done
	var now_s := int(Time.get_unix_time_from_system())
	var now_ms := Time.get_ticks_msec()
	var changed: Array = []
	var created_by_hash: Dictionary = {}
	var gone: Array = []
	# ---- folders
	var new_dirs: Array = []
	var gone_dirs: Array = []
	for d in _scan_dirs:
		if dirs.has(d):
			_dir_new.erase(d)
			continue
		if first:
			dirs[d] = true
			continue
		var n := int(_dir_new.get(d, 0)) + 1
		_dir_new[d] = n
		if n >= STABLE_SCANS:
			_dir_new.erase(d)
			dirs[d] = true
			new_dirs.append(d)
	for d in dirs.keys():
		if _scan_dirs.has(d):
			_dir_missing.erase(d)
			continue
		if first:
			dirs.erase(d)
			continue
		var n2 := int(_dir_missing.get(d, 0)) + 1
		_dir_missing[d] = n2
		if n2 >= STABLE_SCANS:
			_dir_missing.erase(d)
			dirs.erase(d)
			gone_dirs.append(d)
	# ---- new or modified files
	for path in _scan_found:
		var m: int = _scan_found[path]
		var known: Variant = manifest.get(path, null)
		var hot := m >= now_s - HOT_SECONDS
		var size_now := -1
		var quick := ""
		var settled := false   # content already verified as a finished change
		if known is Array and int(known[2]) == m:
			if first:
				_pending_change.erase(path)
				continue
			if not hot:
				if not _suspect.has(path):
					_pending_change.erase(path)
					continue
				# a large file written twice in the same mtime second: check its content once, now that
				# it is no longer being written (on a worker thread: checked again next scan until ready)
				size_now = FileAccess.get_size(path)
				quick = _hash_async(path, m, size_now) if size_now > ASYNC_HASH_MIN else FileAccess.get_sha256(path)
				if quick == HASH_PENDING:
					_scan_wait = minf(_scan_wait, SCAN_PAUSE_MIN_S)
					continue
				_suspect.erase(path)
				if quick == String(known[0]):
					continue
				settled = true
			else:
				# same mtime second as what we know: compare size, then content
				size_now = FileAccess.get_size(path)
				if size_now == int(known[1]):
					if size_now > HOT_HASH_LIMIT:
						_suspect[path] = true
						continue
					quick = FileAccess.get_sha256(path)
					if quick == String(known[0]):
						_pending_change.erase(path)
						continue
		if not first and not settled:
			if size_now < 0:
				size_now = FileAccess.get_size(path)
			var sig := "%d:%d" % [m, size_now]
			if hot and size_now <= HOT_HASH_LIMIT:
				if quick.is_empty():
					quick = FileAccess.get_sha256(path)
				sig += ":" + quick
			var pc: Dictionary = _pending_change.get(path, {})
			if String(pc.get("sig", "")) != sig:
				pc = {"sig": sig, "n": 0, "since": int(pc.get("since", now_ms))}
			pc["n"] = int(pc["n"]) + 1
			_pending_change[path] = pc
			# a stable signature for two scans: the write is complete, and a rename is matched with the
			# disappearance of the old path in the same pass
			if int(pc["n"]) < STABLE_SCANS:
				continue
			if known == null and _waits_for_sidecar(path) and now_ms - int(pc["since"]) < SIDECAR_WAIT_MS:
				continue
		var hs: Array
		if not quick.is_empty():
			hs = [quick, size_now]
			_cache[path] = [m, size_now, quick]
			_cache_dirty = true
		else:
			hs = _hash_file(path, m, hot, true)
		if String(hs[0]) == HASH_PENDING:
			# a big file is being hashed on a worker thread: the next scan (soon) picks the result up
			_scan_wait = minf(_scan_wait, SCAN_PAUSE_MIN_S)
			if first:
				_baseline_pending[path] = true
			continue
		if String(hs[0]).is_empty():
			continue   # unreadable or too large
		_pending_change.erase(path)
		if known is Array and String(known[0]) == String(hs[0]):
			known[2] = m
			continue
		manifest[path] = [hs[0], hs[1], m]
		if first:
			continue
		if known == null:
			created_by_hash[hs[0]] = path
		changed.append(path)
	# ---- deleted files
	for path in manifest.keys():
		if _scan_found.has(path):
			_missing_count.erase(path)
			continue
		if first:
			manifest.erase(path)
			continue
		var cnt: int = int(_missing_count.get(path, 0)) + 1
		_missing_count[path] = cnt
		if cnt >= STABLE_SCANS:
			gone.append(path)
	if first:
		if not _baseline_pending.is_empty():
			# big files still being hashed: the first index is only complete with them (a file missing from
			# it would look deleted / absent to the reconcile). Scan again shortly.
			_baseline_pending.clear()
			_scan_wait = SCAN_PAUSE_MIN_S
			return
		baseline_done = true
		_after_baseline()
		return
	# ---- announce: folders (parents first), sidecars, files, moves, deletions, then removed folders
	new_dirs.sort_custom(func(a, b): return String(a).count("/") < String(b).count("/"))
	for d in new_dirs:
		_broadcast(GLCProtocol.F_MKDIR, {"path": d})
		activity.emit("Pasta criada: " + String(d).trim_prefix("res://"))
	for path in gone:
		var h: String = String(manifest[path][0])
		if created_by_hash.has(h):
			var to: String = created_by_hash[h]
			created_by_hash.erase(h)
			changed.erase(to)
			manifest.erase(path)
			_missing_count.erase(path)
			_announce_move(path, to, h)
		else:
			manifest.erase(path)
			_missing_count.erase(path)
			_announce_delete(path)
	_order_sidecars(changed)
	for path in changed:
		_announce_change(path)
	gone_dirs.sort_custom(func(a, b): return String(a).count("/") > String(b).count("/"))
	for d in gone_dirs:
		_broadcast(GLCProtocol.F_RMDIR, {"path": d})
		activity.emit("Pasta removida: " + String(d).trim_prefix("res://"))
	if _cache_dirty:
		_prune_cache()

func _prune_cache() -> void:
	if _cache.size() > _scan_found.size() * 2 + 100:
		for p in _cache.keys():
			if not _scan_found.has(p):
				_cache.erase(p)

func _load_cache() -> void:
	_cache.clear()
	if FileAccess.file_exists(CACHE_FILE):
		var txt := FileAccess.get_file_as_string(CACHE_FILE)
		var v: Variant = JSON.parse_string(txt)
		if v is Dictionary:
			_cache = v

func _save_cache(force: bool) -> void:
	if not (_cache_dirty or force) or _cache.is_empty():
		return
	_cache_dirty = false
	_last_cache_save_ms = Time.get_ticks_msec()
	DirAccess.make_dir_recursive_absolute("res://.godot")
	var f := FileAccess.open(CACHE_FILE, FileAccess.WRITE)
	if f != null:
		f.store_string(JSON.stringify(_cache))
		f.close()

# ====================================================================== reconcile at join

func _after_baseline() -> void:
	if session.is_hosting:
		reconcile_state = "done"
		# the host's files ARE the session's state: they are the base of everybody's next merge
		for p in manifest:
			_base_queue.append([p, String(manifest[p][0])])
		for p in store.base.keys():
			if not manifest.has(p):
				store.erase_base(p)
		store.mark_synced()
		return
	reconcile_state = "waiting_manifest"
	session.send_to(1, GLCProtocol.F_MANIFEST, {"req": true})

func _compact_manifest() -> Dictionary:
	var d := {}
	for p in manifest:
		d[p] = [manifest[p][0], manifest[p][1]]
	return d

func _on_manifest(sender: int, p: Dictionary, _meta: Dictionary) -> void:
	if not enabled:
		return
	if session.is_hosting:
		if p.get("req", false):
			if not baseline_done:
				# our own index is not ready yet: answer a bit later
				var timer := plugin.get_tree().create_timer(0.5)
				timer.timeout.connect(func(): _on_manifest(sender, p, _meta))
				return
			session.send_to(sender, GLCProtocol.F_MANIFEST, {"files": _compact_manifest(), "dirs": dirs.keys()})
		return
	if not baseline_done:
		var timer2 := plugin.get_tree().create_timer(0.5)
		timer2.timeout.connect(func(): _on_manifest(sender, p, _meta))
		return
	# folders first (empty ones included)
	var remote_dirs := {}
	for d in p.get("dirs", []):
		var ds := String(d)
		if not GLCProtocol.is_syncable_dir(ds):
			continue
		remote_dirs[ds] = true
		if not DirAccess.dir_exists_absolute(ds):
			DirAccess.make_dir_recursive_absolute(ds)
			_request_fs_refresh()
		_register_dir_chain(ds)
	var push_dirs: Array = []
	for d in dirs:
		if not remote_dirs.has(d):
			push_dirs.append(d)
	var remote: Dictionary = p.get("files", {})
	# ---- three-way classification: base (last agreed) / mine / host's
	var local_h := {}
	for path in manifest:
		local_h[path] = String(manifest[path][0])
	var remote_h := {}
	for path in remote:
		if GLCProtocol.is_syncable_path(String(path)) and int(remote[path][1]) <= MAX_FILE_BYTES:
			remote_h[String(path)] = String(remote[path][0])
	var base_h := {}
	for path in store.base:
		if GLCProtocol.is_syncable_path(String(path)):
			base_h[path] = store.base[path]
	var items := GLCReconcilePlan.classify(base_h, local_h, remote_h, store.has_base)
	var need: Array = []
	var push: Array = []
	var del_local: Array = []
	var del_remote: Array = []
	var conflict_items: Array = []
	for it in items:
		var path := String(it["path"])
		match String(it["action"]):
			GLCReconcilePlan.SAME:
				_base_queue.append([path, String(it["local"])])
			GLCReconcilePlan.FORGET:
				store.erase_base(path)
			GLCReconcilePlan.PULL:
				need.append(path)
			GLCReconcilePlan.PUSH:
				push.append(path)
			GLCReconcilePlan.DELETE_LOCAL:
				del_local.append(path)
			GLCReconcilePlan.DELETE_REMOTE:
				del_remote.append(path)
			GLCReconcilePlan.CONFLICT:
				conflict_items.append(it)
	_order_sidecars(need)
	_order_sidecars(push)
	_last_plan = GLCReconcilePlan.summary(items)
	var live_skipped := 0
	var to_pull: Array = []
	for path in need:
		if _is_live(path):
			_deferred[path] = {"hash": String(remote[path][0]), "size": int(remote[path][1]), "from": 1}
			live_skipped += 1
		else:
			to_pull.append(path)
	# deletions made on one side only (a backup of every deleted file is kept)
	for path in del_local:
		if _is_live(path):
			_deferred_del[path] = String(local_h.get(path, ""))
		else:
			_apply_delete(path)
			store.erase_base(path)
			store.add_history(path, "apagado (o host apagou enquanto vocês estavam separados)", "", _last_backup)
	for path in del_remote:
		_await_ack[path] = ""
		session.send_to(1, GLCProtocol.F_DEL, {"path": path, "parent": String(remote_h.get(path, ""))})
		manifest.erase(path)
	var host_name := _peer_name(1)
	for it in conflict_items:
		reconciler.add(it, host_name)
	store.mark_synced()
	if not del_local.is_empty() or not del_remote.is_empty() or not conflict_items.is_empty():
		activity.emit("Reconciliação: %d apagados aqui, %d apagados no host, %d em conflito" % [del_local.size(), del_remote.size(), conflict_items.size()])
	_expected_pulls = to_pull.size()
	_pulled = 0
	reconcile_state = "pulling" if not to_pull.is_empty() else "done"
	for i in range(0, to_pull.size(), 120):
		var batch: Array = to_pull.slice(i, i + 120)
		var now_ms := Time.get_ticks_msec()
		for pp in batch:
			_want_sent[pp] = String(remote[pp][0])
			_want_time[pp] = now_ms
			_want_from[pp] = 1
		session.send_to(1, GLCProtocol.F_WANT, {"paths": batch})
	# folders emptied by the host's deletions go away here too (instead of being sent back)
	var emptied := {}
	for path in del_local:
		emptied[String(path).get_base_dir()] = true
	for d in emptied:
		var dd := String(d)
		var guard := 0
		while dd != "res://" and dd.length() > 6 and not remote_dirs.has(dd) and guard < 32:
			guard += 1
			if not _remove_dir_if_empty(dd):
				break
			push_dirs.erase(dd)
			dd = dd.get_base_dir()
	if not push_local_only:
		# (option off: files that only exist here are not offered to the others; your edits to shared files are)
		var shared_only: Array = []
		for path in push:
			if remote_h.has(path) or store.base.has(path):
				shared_only.append(path)
		push = shared_only
	else:
		push_dirs.sort_custom(func(a, b): return String(a).count("/") < String(b).count("/"))
		for d in push_dirs:
			session.send_to(1, GLCProtocol.F_MKDIR, {"path": d})
	for path in push:
		_await_ack[path] = String(local_h.get(path, ""))   # (live editing of these waits for the host's OK)
	_notice_queue = push.duplicate()
	if not need.is_empty() or not push.is_empty():
		activity.emit("Arquivos: %d para baixar, %d para enviar%s" % [to_pull.size(), push.size(), (", %d em uso aguardando" % live_skipped) if live_skipped > 0 else ""])
	else:
		activity.emit("Arquivos já idênticos ao host")
	if not conflict_items.is_empty():
		GLCLog.warn("conflito", "%d arquivo(s) em conflito com o host — abra Live Collab ▸ Conflitos para decidir (nada foi sobrescrito)" % conflict_items.size(), "join-conflicts")
	progress_changed.emit()

## Transfer order = dependency order, so nothing is loaded before what it needs: sidecars (.import/.uid),
## scripts and shaders, other assets, resources (.tres), and scenes last.
static func _transfer_rank(p: String) -> int:
	if p.ends_with(".import") or p.ends_with(".uid"):
		return 0
	var ext := GLCProtocol.ext_of(p)
	if ext in ["gd", "cs", "gdshader", "gdshaderinc", "gdextension"]:
		return 1
	if ext in ["tres", "res"]:
		return 3
	if ext in ["tscn", "scn"]:
		return 4
	return 2

func _order_sidecars(paths: Array) -> void:
	if not sidecars_first:
		return
	paths.sort_custom(func(a, b):
		var sa := _transfer_rank(String(a))
		var sb := _transfer_rank(String(b))
		if sa != sb:
			return sa < sb
		return String(a) < String(b))

func _drain_notice_queue() -> void:
	if _notice_queue.is_empty() or not baseline_done:
		return
	for i in mini(40, _notice_queue.size()):
		var path: String = _notice_queue.pop_front()
		var m: Variant = manifest.get(path, null)
		if m is Array:
			_send_notice(path, String(m[0]), int(m[1]))

# ====================================================================== announcing local changes

func _is_live(path: String) -> bool:
	return is_live_managed.is_valid() and bool(is_live_managed.call(path))

## Host: to every client. Client: to the host (which relays).
func _broadcast(t: String, payload: Dictionary) -> void:
	if session.is_hosting:
		for pid in session.peers:
			if pid != 1:
				session.send_to(pid, t, payload)
	else:
		session.send_to(1, t, payload)

## Announces our version of `path`. `parent` = the version it replaces (the base we last agreed on).
## Files bound to live editing here are marked `live`: their content already travels through the live
## layer (and two machines may serialize the same scene slightly differently), so no version check.
func _send_notice(path: String, hash: String, size: int, parent: Variant = null) -> void:
	var payload := _notice_payload(path, hash, size)
	payload["parent"] = store.base_of(path) if parent == null else String(parent)
	# (bound to the live session right now - merely open in a tab is not enough: work done before joining
	# must go through the version check)
	var live := is_live_bound.is_valid() and bool(is_live_bound.call(path))
	if live:
		payload["live"] = true
	_broadcast(GLCProtocol.F_NOTICE, payload)
	if session.is_hosting or live:
		store.set_base(path, hash, payload.get("data", null))
	else:
		_await_ack[path] = hash

func _announce_change(path: String) -> void:
	var m: Array = manifest[path]
	if reconciler.is_held(path):
		reconciler.note_local_change(path, String(m[0]))   # kept here until the conflict is decided
		return
	_send_notice(path, String(m[0]), int(m[1]))
	stats["files_out"] += 1
	# the exact version this editor just saved is not an "external" change; anything else is. The marker
	# is used once: the next revision of the file is judged on its own.
	var saved_hash := String(_editor_saved.get(path, ""))
	_editor_saved.erase(path)
	if saved_hash != String(m[0]):
		local_file_changed.emit(path)
	if not _is_sidecar(path):
		activity.emit("Arquivo alterado: " + path.trim_prefix("res://"))
	progress_changed.emit()

func _announce_delete(path: String) -> void:
	if reconciler.is_held(path):
		reconciler.note_local_delete(path)
		return
	_broadcast(GLCProtocol.F_DEL, {"path": path, "parent": store.base_of(path)})
	if session.is_hosting:
		store.erase_base(path)
	else:
		_await_ack[path] = ""
	if not _is_sidecar(path):
		activity.emit("Arquivo apagado: " + path.trim_prefix("res://"))

func _announce_move(from: String, to: String, hash: String) -> void:
	if reconciler.is_held(from):
		reconciler.note_local_delete(from)
		_announce_change(to)
		return
	_broadcast(GLCProtocol.F_MOVE, {"from": from, "to": to, "hash": hash})
	store.erase_base(from)
	store.set_base(to, hash)
	if not _is_sidecar(from):
		activity.emit("Arquivo movido: %s → %s" % [from.trim_prefix("res://"), to.trim_prefix("res://")])

## Called by the plugin after the editor itself saved a file (scene, script, resource). The editor has
## finished writing it, so it is announced RIGHT NOW (no waiting for the scanner): e.g. a script created
## by "Attach Script" reaches the others before the operation that attaches it does.
func note_saved(path: String) -> void:
	GLCProtocol.trace("note_saved %s" % path)
	# (never touch the results of a scan in progress: a file missing from them counts as deleted)
	if GLCProtocol.is_scene_ext(path) and FileAccess.file_exists(path):
		_editor_saved[path] = FileAccess.get_sha256(path)
	_force_scan = true
	_scan_wait = 0.0
	if enabled and session.is_active_session and baseline_done:
		_announce_now(path)

var _editor_saved: Dictionary = {}     # scene path -> sha256 of the last version saved by this editor

## The scene layer is about to send an operation that references these files (a script just attached,
## a texture, an instanced scene...). Any of them the others may not have yet is announced NOW, so it
## arrives before the operation (same ordered channel; small files travel inside the notice).
func ensure_announced(paths: Array) -> void:
	if not enabled or not session.is_active_session or not baseline_done:
		return
	for p in paths:
		var path := String(p)
		if not GLCProtocol.is_syncable_path(path) or not FileAccess.file_exists(path):
			continue
		var known: Variant = manifest.get(path, null)
		if known is Array and int(known[2]) == FileAccess.get_modified_time(path) and int(known[1]) == FileAccess.get_size(path):
			continue   # already known to everybody (the scanner covers same-second edits)
		_announce_now(path)

func _announce_now(path: String) -> void:
	if not GLCProtocol.is_syncable_path(path) or not FileAccess.file_exists(path):
		return
	# folders that do not exist on the others yet go first (parents first)
	var missing_dirs: Array = []
	var dir := path.get_base_dir()
	var guard := 0
	while dir != "res://" and dir.length() > 6 and guard < 64:
		guard += 1
		if GLCProtocol.is_syncable_dir(dir) and not dirs.has(dir):
			missing_dirs.push_front(dir)
		dir = dir.get_base_dir()
	for d in missing_dirs:
		dirs[d] = true
		_dir_new.erase(d)
		_broadcast(GLCProtocol.F_MKDIR, {"path": d})
	# the sidecars written by the same save (.uid of a script, .import of an asset) before the file
	for side in [path + ".uid", path + ".import"]:
		if FileAccess.file_exists(side) and GLCProtocol.is_syncable_path(side):
			_announce_if_changed(side)
	_announce_if_changed(path)

func _announce_if_changed(p: String) -> void:
	var m := FileAccess.get_modified_time(p)
	var hs := _hash_file(p, m, true)
	if String(hs[0]).is_empty():
		return
	var known: Variant = manifest.get(p, null)
	if known is Array and String(known[0]) == String(hs[0]):
		known[2] = m
		return
	manifest[p] = [hs[0], hs[1], m]
	_pending_change.erase(p)
	_missing_count.erase(p)
	_announce_change(p)

## The live layer wrote `path` itself (remote-triggered save): record it so it is not echoed.
func note_written_by_live_layer(path: String) -> void:
	if not FileAccess.file_exists(path):
		return
	var m := FileAccess.get_modified_time(path)
	var hs := _hash_file(path, m, true)
	if not String(hs[0]).is_empty():
		manifest[path] = [hs[0], hs[1], m]
		store.set_base(path, String(hs[0]))   # written by the live session: everybody has this content

# ====================================================================== receiving notices

func _on_notice(sender: int, p: Dictionary, meta: Dictionary) -> void:
	GLCProtocol.trace("notice %s inline=%s" % [p.get("path", ""), p.has("data")])
	if not enabled:
		return
	var path := String(p.get("path", ""))
	var hash := String(p.get("hash", ""))
	if not GLCProtocol.is_syncable_path(path) or hash.is_empty():
		return
	if not baseline_done:
		var t := plugin.get_tree().create_timer(0.5)
		t.timeout.connect(func(): _on_notice(sender, p, meta))
		return
	var data: Variant = p.get("data", null)
	var inline_ok: bool = data is PackedByteArray and (data as PackedByteArray).size() == int(p.get("size", -1)) and (data as PackedByteArray).size() <= INLINE_LIMIT and sha256_of(data) == hash
	if reconciler.is_held(path):
		# in conflict here: their new version is kept aside, the local file is not touched
		if inline_ok:
			_settle_want(path, hash)   # (a pull of this same version is no longer needed)
			reconciler.on_staged(path, hash, data, sender)
		else:
			reconciler.note_remote_change(path, hash, sender)
		return
	_deferred_del.erase(path)
	var l: Variant = manifest.get(path, null)
	if l is Array and String(l[0]) == hash:
		if session.is_hosting and not p.get("live", false):
			_ack(sender, path, hash)   # we already have exactly this version
		return
	if int(p.get("size", 0)) > MAX_FILE_BYTES:
		return
	var is_live_note := bool(p.get("live", false))
	if session.is_hosting and is_live_note and not (is_live_bound.is_valid() and bool(is_live_bound.call(path))):
		is_live_note = false   # (the host decides what is live: a "live" claim alone never skips the check)
	if session.is_hosting and not is_live_note:
		# compare-and-swap: the client's version must be based on what the host has now
		var cur := _current_hash_nb(path)
		if cur == HASH_PENDING:
			_later(func(): _on_notice(sender, p, meta), sender)   # (a big file of ours is being hashed)
			return
		var parent := String(p.get("parent", ""))
		if cur != parent and cur != hash:
			_reject(sender, path, hash, cur)
			return
		if _pending_accept(path, sender):
			# another person's change to this file is still arriving: it goes first, this one merges with it
			_reject(sender, path, hash, cur)
			return
		if _is_live(path) and live_dirty.is_valid() and bool(live_dirty.call(path)):
			# open here with unsaved edits: save them first, then the client merges with that version
			if save_live.is_valid():
				save_live.call(path)
			_reject(sender, path, hash, _current_hash(path))   # (the version just saved)
			return
		_ack_to[path] = {"peer": sender, "hash": hash, "t": Time.get_ticks_msec()}
	elif not session.is_hosting and _has_unshared_change(path, hash):
		# we changed this file too and the host has not confirmed it: both versions are kept, the merge decides
		var mine := disk_hash(path)
		if inline_ok:
			reconciler.on_staged(path, hash, data, sender)   # kept aside first: nothing to ask for
		reconciler.add({"path": path, "kind": "concurrent", "base": store.base_of(path), "local": mine, "remote": hash}, _peer_name(sender), sender)
		return
	if _is_live(path) and not (session.is_hosting and _ack_to.has(path)):
		_deferred[path] = {"hash": hash, "size": int(p.get("size", 0)), "from": sender}
		return
	# small files travel inside the notice: written right away, before any operation that uses them
	# (both go in order on the same channel), no request / answer round trip
	if inline_ok:
		_want_sent[path] = hash
		_want_time[path] = Time.get_ticks_msec()
		_want_from[path] = sender
		_write_incoming(path, {"hash": hash, "size": (data as PackedByteArray).size(), "n": 1, "chunks": {0: data}}, sender)
		return
	_request_pull(sender, path, hash)

## Host: the version of `path` it has right now ("" = none), from its real content: a file changed on
## disk but not scanned yet is never overwritten unseen. (Only called for an incoming change or delete
## of that file, so even a large file is hashed once per such event.)
func _current_hash(path: String) -> String:
	if not FileAccess.file_exists(path):
		return ""
	var size := FileAccess.get_size(path)
	if size > HOT_HASH_LIMIT:
		# a big file the scanner already verified (same size and mtime, not written in the last seconds,
		# no same-second rewrite pending a check) keeps its recorded hash: no need to read it all again
		var m: Variant = manifest.get(path, null)
		var mt := FileAccess.get_modified_time(path)
		if m is Array and int(m[1]) == size and int(m[2]) == mt and mt < int(Time.get_unix_time_from_system()) - HOT_SECONDS and not _suspect.has(path):
			return String(m[0])
	return FileAccess.get_sha256(path)

## Like _current_hash, without ever hashing a big file on the editor thread: HASH_PENDING while a worker
## computes it (the caller decides again a moment later).
func _current_hash_nb(path: String) -> String:
	if not FileAccess.file_exists(path):
		return ""
	var size := FileAccess.get_size(path)
	if size <= HOT_HASH_LIMIT:
		return FileAccess.get_sha256(path)
	var m: Variant = manifest.get(path, null)
	var mt := FileAccess.get_modified_time(path)
	if m is Array and int(m[1]) == size and int(m[2]) == mt and mt < int(Time.get_unix_time_from_system()) - HOT_SECONDS and not _suspect.has(path):
		return String(m[0])
	return _hash_async(path, mt, size)

## Runs `cb` again shortly (a decision waiting for a background hash) - only in the same session and
## while `sender` is still in it.
func _later(cb: Callable, sender: int) -> void:
	var sid := session.session_id
	plugin.get_tree().create_timer(0.25).timeout.connect(func():
		if session.is_active_session and session.session_id == sid and (sender == 1 or session.peers.has(sender)):
			cb.call())

## Host: a change of `path` from someone other than `peer` was accepted and its bytes are still arriving.
## (Forgotten when that person left or the transfer stalled: it never blocks the file for good.)
func _pending_accept(path: String, peer: int) -> bool:
	var a: Variant = _ack_to.get(path, null)
	if not (a is Dictionary) or int(a["peer"]) == peer:
		return false
	var last := maxi(int(a.get("t", 0)), int(_want_time.get(path, 0)))   # (every chunk received counts)
	if not session.peers.has(int(a["peer"])) or Time.get_ticks_msec() - last > WANT_TIMEOUT_MS:
		_ack_to.erase(path)
		return false
	return true

## Client: true when our copy of `path` holds work the host has not confirmed (so an incoming version
## must not simply replace it).
func _has_unshared_change(path: String, incoming: String) -> bool:
	if _await_ack.has(path):
		return String(_await_ack[path]) != incoming
	if not store.has_base:
		return false   # first synchronization still in progress: the join reconcile decides
	var mine := disk_hash(path) if FileAccess.file_exists(path) and FileAccess.get_size(path) <= HOT_HASH_LIMIT else String(manifest.get(path, ["", 0, 0])[0])
	if mine.is_empty() or mine == incoming:
		return false
	var b := store.base_of(path)
	return mine != b

func _reject(peer: int, path: String, hash: String, cur: String) -> void:
	var answer := {"path": path, "hash": hash, "ok": false, "cur": cur}
	if not cur.is_empty() and FileAccess.file_exists(path):
		# our version travels with the answer (small files), so the client merges without asking for it
		var payload := _notice_payload(path, cur, FileAccess.get_size(path))
		if payload.has("data"):
			answer["data"] = payload["data"]
			session.send_to(peer, GLCProtocol.F_DONE, answer)
		else:
			session.send_to(peer, GLCProtocol.F_DONE, answer)
			payload["parent"] = store.base_of(path)
			session.send_to(peer, GLCProtocol.F_NOTICE, payload)
	else:
		session.send_to(peer, GLCProtocol.F_DONE, answer)
	GLCLog.info("arquivos", "%s: versão de %s baseada em uma cópia antiga; devolvida para mesclar" % [path.trim_prefix("res://"), _peer_name(peer)])

func _ack(peer: int, path: String, hash: String, deleted: bool = false) -> void:
	if peer == 1 or not session.peers.has(peer):
		return
	session.send_to(peer, GLCProtocol.F_DONE, {"path": path, "hash": hash, "ok": true, "del": deleted})

## Client: the host's answer to a change we sent.
func _on_done(sender: int, p: Dictionary, _meta: Dictionary) -> void:
	if session.is_hosting or sender != 1:
		return
	var path := String(p.get("path", ""))
	if not GLCProtocol.is_syncable_path(path):
		return
	var hash := String(p.get("hash", ""))
	var deleted := bool(p.get("del", false))
	var expected: Variant = _await_ack.get(path, null)
	if p.get("ok", false):
		if expected != null and String(expected) == ("" if deleted else hash):
			_await_ack.erase(path)
		if deleted:
			store.erase_base(path)
		else:
			store.set_base(path, hash)
		reconciler.note_accepted(path, "" if deleted else hash)
		return
	# refused: the host's copy changed in the meantime -> conflict (both versions kept)
	if expected != null and String(expected) != ("" if deleted else hash):
		return   # an older version was refused; a newer one (e.g. a merge) is already on its way
	_await_ack.erase(path)
	var cur := String(p.get("cur", ""))
	var data: Variant = p.get("data", null)
	if not cur.is_empty() and data is PackedByteArray and sha256_of(data) == cur:
		reconciler.on_staged(path, cur, data, 1)   # the host's version came with the answer
	if reconciler.is_held(path):
		reconciler.note_rejected(path, cur)
	else:
		reconciler.add({"path": path, "kind": "delete_modify" if deleted else "concurrent", "base": store.base_of(path),
			"local": disk_hash(path), "remote": cur}, _peer_name(1), 1)

## Notice payload; files up to INLINE_LIMIT carry their bytes along.
func _notice_payload(path: String, hash: String, size: int, bytes: PackedByteArray = PackedByteArray()) -> Dictionary:
	var payload := {"path": path, "hash": hash, "size": size}
	if size <= INLINE_LIMIT:
		if bytes.size() != size:
			bytes = FileAccess.get_file_as_bytes(path) if FileAccess.file_exists(path) else PackedByteArray()
		if bytes.size() == size and sha256_of(bytes) == hash:
			payload["data"] = bytes
	return payload

func _request_pull(from: int, path: String, hash: String) -> void:
	var now := Time.get_ticks_msec()
	if _want_sent.get(path, "") == hash and now - int(_want_time.get(path, 0)) < WANT_TIMEOUT_MS:
		var prev := int(_want_from.get(path, from))
		if prev == from or prev == 1 or session.peers.has(prev):
			return   # already asked someone who is still here
	_want_sent[path] = hash
	_want_time[path] = now
	_want_from[path] = from
	session.send_to(from, GLCProtocol.F_WANT, {"paths": [path]})

## Pulls that got no answer (sender left, transfer lost, sharing paused) are asked for again.
func _retry_stale_wants() -> void:
	var now := Time.get_ticks_msec()
	if now - _last_want_check_ms < 5000 or (_want_sent.is_empty() and _incoming.is_empty()):
		return
	_last_want_check_ms = now
	_expire_transfers(now)
	for path in _want_sent.keys():
		if _incoming.has(path) or now - int(_want_time.get(path, 0)) < WANT_TIMEOUT_MS:
			continue
		var from := int(_want_from.get(path, 1))
		if from != 1 and not session.peers.has(from):
			from = 1   # the author left: the host may have it by now
		if session.is_hosting and from == 1:
			_want_sent.erase(path)   # nobody else to ask
			_want_time.erase(path)
			_want_from.erase(path)
			continue
		_want_time[path] = now
		_want_from[path] = from
		_want_sent[path] = ""   # the answer is the sender's current version, whatever it is now
		session.send_to(from, GLCProtocol.F_WANT, {"paths": [path]})

func _retry_deferred() -> void:
	if not _deferred.is_empty():
		for path in _deferred.keys():
			if reconciler.is_held(path):
				_deferred.erase(path)   # (the conflict holds the newest version)
				continue
			if not _is_live(path):
				var d: Dictionary = _deferred[path]
				_deferred.erase(path)
				var l: Variant = manifest.get(path, null)
				if l is Array and String(l[0]) == String(d["hash"]):
					continue
				_request_pull(int(d["from"]), path, String(d["hash"]))
	if not _deferred_del.is_empty():
		for path in _deferred_del.keys():
			if _is_live(path):
				continue
			var h0: String = _deferred_del[path]
			_deferred_del.erase(path)
			if not FileAccess.file_exists(path):
				continue
			# you changed the file after it was deleted elsewhere: both kept, you decide
			if not h0.is_empty() and FileAccess.get_sha256(path) != h0:
				if session.is_hosting:
					continue   # (the host's version is the session's: it is announced again)
				reconciler.add({"path": path, "kind": "modify_delete", "base": store.base_of(path), "local": disk_hash(path), "remote": ""}, "host", 1)
				continue
			_apply_delete(path)
			store.erase_base(path)
			activity.emit("Arquivo apagado (remoto, ao fechar): " + path.trim_prefix("res://"))

## Deletes `path` after keeping a backup. False when the file could not be backed up / removed (it is
## then kept, and announced again by the scanner so nobody loses it).
func _apply_delete(path: String) -> bool:
	_last_backup = ""
	if FileAccess.file_exists(path):
		if not _backup(path):
			GLCLog.error("arquivos", "backup de %s falhou; o arquivo não foi apagado" % path, "backup:" + path)
			manifest.erase(path)
			return false
		DirAccess.remove_absolute(path)
		_request_fs_refresh()
		if FileAccess.file_exists(path):
			GLCLog.error("arquivos", "não foi possível apagar %s (em uso?); o arquivo foi mantido" % path, "delete:" + path)
			manifest.erase(path)
			return false
	manifest.erase(path)
	_cache.erase(path)
	_missing_count.erase(path)
	_pending_change.erase(path)
	return true

func _on_delete(sender: int, p: Dictionary, _meta: Dictionary) -> void:
	if not enabled:
		return
	var path := String(p.get("path", ""))
	if not GLCProtocol.is_syncable_path(path):
		return
	if reconciler.is_held(path):
		reconciler.note_remote_change(path, "", sender)
		return
	var parent := String(p.get("parent", ""))
	var existed := FileAccess.file_exists(path)
	if session.is_hosting:
		# compare-and-swap: only the version the client knew may be deleted
		var cur := _current_hash_nb(path)
		if cur == HASH_PENDING:
			_later(func(): _on_delete(sender, p, _meta), sender)
			return
		if not cur.is_empty() and cur != parent:
			_reject_delete(sender, path, cur)
			return
		if not _is_live(path) and FileAccess.file_exists(path):
			# deleted here first: if that fails (no backup possible) nobody else deletes it either
			if not _apply_delete(path):
				_reject_delete(sender, path, cur)
				return
		var relay := p.duplicate()
		relay["parent"] = cur
		_relay(GLCProtocol.F_DEL, relay, sender)
	elif _has_unshared_change(path, ""):
		# deleted by someone else, changed here and not sent yet: both kept, you decide
		reconciler.add({"path": path, "kind": "modify_delete", "base": store.base_of(path), "local": disk_hash(path), "remote": ""}, _peer_name(sender), sender)
		return
	_want_sent.erase(path)
	_drop_incoming(path)
	_deferred.erase(path)
	if _is_live(path):
		_deferred_del[path] = FileAccess.get_sha256(path) if FileAccess.file_exists(path) else ""
		activity.emit("%s foi apagado por outra pessoa; será removido quando você fechar" % path.get_file())
		if session.is_hosting:
			_ack(sender, path, "", true)
		return
	if not _apply_delete(path):
		return   # kept (see _apply_delete); the scanner announces it again
	store.erase_base(path)
	if session.is_hosting:
		_ack(sender, path, "", true)
	if existed and not _is_sidecar(path):
		activity.emit("Arquivo apagado (remoto): " + path.trim_prefix("res://"))

func _reject_delete(peer: int, path: String, cur: String) -> void:
	session.send_to(peer, GLCProtocol.F_DONE, {"path": path, "hash": "", "del": true, "ok": false, "cur": cur})
	var payload := _notice_payload(path, cur, FileAccess.get_size(path))
	payload["parent"] = store.base_of(path)
	session.send_to(peer, GLCProtocol.F_NOTICE, payload)
	GLCLog.info("arquivos", "%s: %s apagou uma versão antiga; o arquivo foi mantido" % [path.trim_prefix("res://"), _peer_name(peer)])

func _on_move(sender: int, p: Dictionary, _meta: Dictionary) -> void:
	if not enabled:
		return
	var from := String(p.get("from", ""))
	var to := String(p.get("to", ""))
	var hash := String(p.get("hash", ""))
	if not GLCProtocol.is_syncable_path(from) or not GLCProtocol.is_syncable_path(to):
		return
	if session.is_hosting:
		_relay(GLCProtocol.F_MOVE, p, sender)
	_want_sent.erase(from)
	_drop_incoming(from)
	var l: Variant = manifest.get(from, null)
	if l is Array and String(l[0]) == hash and not _is_live(from) and FileAccess.file_exists(from) and not FileAccess.file_exists(to):
		DirAccess.make_dir_recursive_absolute(to.get_base_dir())
		_register_dir_chain(to.get_base_dir())
		if DirAccess.rename_absolute(from, to) == OK:
			var mt := FileAccess.get_modified_time(to)
			manifest[to] = [l[0], l[1], mt]
			_cache[to] = [mt, l[1], l[0]]
			manifest.erase(from)
			_cache.erase(from)
			_missing_count.erase(from)
			store.erase_base(from)
			store.set_base(to, hash)
			_request_fs_refresh()
			if not _is_sidecar(from):
				activity.emit("Arquivo movido (remoto): %s → %s" % [from.trim_prefix("res://"), to.trim_prefix("res://")])
			return
	# we cannot replay the move: fetch the new path and drop the old one
	if not (manifest.get(to, null) is Array and String(manifest[to][0]) == hash):
		_request_pull(sender, to, hash)
	if FileAccess.file_exists(from):
		if _is_live(from):
			_deferred_del[from] = FileAccess.get_sha256(from)
		else:
			_apply_delete(from)
	else:
		manifest.erase(from)

# ====================================================================== folders

## Marks `dir` and all its parents as known (so the scanner does not announce them back).
func _register_dir_chain(dir: String) -> void:
	if dir.ends_with("/") and dir != "res://":
		dir = dir.substr(0, dir.length() - 1)
	var guard := 0
	while dir != "res://" and dir.length() > 6 and guard < 64:
		guard += 1
		if GLCProtocol.is_syncable_dir(dir):
			dirs[dir] = true
			_dir_new.erase(dir)
			_deferred_rmdir.erase(dir)   # something new lives here: the folder stays
		dir = dir.get_base_dir()

func _on_mkdir(sender: int, p: Dictionary, _meta: Dictionary) -> void:
	if not enabled:
		return
	var path := String(p.get("path", ""))
	if not GLCProtocol.is_syncable_dir(path):
		return
	if session.is_hosting:
		_relay(GLCProtocol.F_MKDIR, p, sender)
	if not DirAccess.dir_exists_absolute(path):
		DirAccess.make_dir_recursive_absolute(path)
		_request_fs_refresh()
		activity.emit("Pasta criada (remoto): " + path.trim_prefix("res://"))
	_register_dir_chain(path)
	_dir_missing.erase(path)

func _on_rmdir(sender: int, p: Dictionary, _meta: Dictionary) -> void:
	if not enabled:
		return
	var path := String(p.get("path", ""))
	if not GLCProtocol.is_syncable_dir(path):
		return
	if session.is_hosting:
		_relay(GLCProtocol.F_RMDIR, p, sender)
	if DirAccess.dir_exists_absolute(path):
		# only empty folders: anything still inside (files open here, local-only files) keeps it alive;
		# it is removed later once what is left inside goes away (e.g. a deferred delete on closing)
		if not _remove_dir_if_empty(path):
			_deferred_rmdir[path] = true
	else:
		dirs.erase(path)

func _remove_dir_if_empty(path: String) -> bool:
	if not DirAccess.get_files_at(path).is_empty() or not DirAccess.get_directories_at(path).is_empty():
		return false
	if DirAccess.remove_absolute(path) != OK:
		return false
	dirs.erase(path)
	_dir_new.erase(path)
	_deferred_rmdir.erase(path)
	_request_fs_refresh()
	activity.emit("Pasta removida (remoto): " + path.trim_prefix("res://"))
	return true

func _retry_deferred_rmdirs() -> void:
	var now := Time.get_ticks_msec()
	if _deferred_rmdir.is_empty() or now - _last_rmdir_check_ms < 1000:
		return
	_last_rmdir_check_ms = now
	var lst: Array = _deferred_rmdir.keys()
	lst.sort_custom(func(a, b): return String(a).count("/") > String(b).count("/"))   # deepest first
	for d in lst:
		if not DirAccess.dir_exists_absolute(d):
			_deferred_rmdir.erase(d)
			dirs.erase(d)
		else:
			_remove_dir_if_empty(d)

func _relay(t: String, payload: Dictionary, except: int) -> void:
	for pid in session.peers:
		if pid != 1 and pid != except:
			session.send_to(pid, t, payload)

# ====================================================================== editor FileSystem dock

func _request_fs_refresh() -> void:
	var now := Time.get_ticks_msec()
	if _fs_refresh_first_ms == 0:
		_fs_refresh_first_ms = now
	_fs_refresh_last_ms = now

## Rescans the editor filesystem shortly after remote writes (debounced; waits for a batch to finish so
## an asset and its .import arrive together).
func _maybe_refresh_editor_fs() -> void:
	if _fs_refresh_first_ms == 0:
		return
	var now := Time.get_ticks_msec()
	# during the initial download the editor scans once the whole batch is there (a half-copied
	# project would only produce "file not found" noise); 20 s at most
	if reconcile_state == "pulling" and now - _fs_refresh_first_ms < 20000:
		return
	var quiet := now - _fs_refresh_last_ms >= FS_REFRESH_QUIET_MS and _incoming.is_empty()
	if not quiet and now - _fs_refresh_first_ms < FS_REFRESH_MAX_WAIT_MS:
		return
	var efs := EditorInterface.get_resource_filesystem()
	if efs == null or efs.is_scanning():
		return
	_fs_refresh_first_ms = 0
	efs.scan()

# ====================================================================== serving files

func _on_want(sender: int, p: Dictionary, _meta: Dictionary) -> void:
	if not enabled:
		return
	for path in p.get("paths", []):
		if GLCProtocol.is_syncable_path(String(path)):
			_out_queue.append({"peer": sender, "path": String(path)})
	progress_changed.emit()

func _drain_out_queue() -> void:
	var guard := 0
	while not _out_queue.is_empty() and session.bulk_backlog_bytes() < OUT_BACKLOG_LIMIT and guard < 16:
		guard += 1
		var e: Dictionary = _out_queue[0]
		var peer := int(e["peer"])
		if not session.peers.has(peer) and peer != 1:
			_out_queue.pop_front()
			continue
		var path := String(e["path"])
		if FileAccess.file_exists(path) and FileAccess.get_size(path) > STREAM_MIN:
			if _out_active.size() >= MAX_ACTIVE_STREAMS:
				break   # (in order: the next files wait for a stream to finish)
			_out_queue.pop_front()
			_start_stream(peer, path)
			continue
		_out_queue.pop_front()
		_send_file(peer, path)
	_pump_streams()

## Large file: sent chunk by chunk as the bulk channel drains (its hash comes from the index when it is
## known to be current, otherwise from a worker thread).
func _start_stream(peer: int, path: String) -> void:
	var size := FileAccess.get_size(path)
	if size > MAX_FILE_BYTES:
		return
	var s := OutStream.new()
	s.peer = peer
	s.path = path
	s.size = size
	s.n = maxi(1, ceili(float(size) / CHUNK))
	var mt := FileAccess.get_modified_time(path)
	var m: Variant = manifest.get(path, null)
	if m is Array and int(m[1]) == size and int(m[2]) == mt and not _suspect.has(path) and mt < int(Time.get_unix_time_from_system()) - HOT_SECONDS:
		s.hash = String(m[0])
	else:
		var h := _hash_async(path, mt, size)
		if h != HASH_PENDING:
			s.hash = h
		else:
			s.job = _hash_jobs.get(path, null)
	_out_active.append(s)

func _pump_streams() -> void:
	for s: OutStream in _out_active.duplicate():
		if not session.peers.has(s.peer) and s.peer != 1:
			_end_stream(s)
			continue
		if s.hash.is_empty():
			var h := _hash_async(s.path, FileAccess.get_modified_time(s.path), FileAccess.get_size(s.path))
			if h == HASH_PENDING:
				continue
			s.hash = h
			s.size = FileAccess.get_size(s.path)
			s.n = maxi(1, ceili(float(s.size) / CHUNK))
		if s.f == null:
			s.f = FileAccess.open(s.path, FileAccess.READ)
			if s.f == null:
				session.send_to(s.peer, GLCProtocol.F_DATA, {"path": s.path, "missing": true})
				_end_stream(s)
				continue
		var guard := 0
		while s.idx < s.n and session.bulk_backlog_bytes() < OUT_BACKLOG_LIMIT and guard < 64:
			guard += 1
			var part := s.f.get_buffer(mini(CHUNK, s.size - s.idx * CHUNK))
			session.queue_to(s.peer, GLCProtocol.F_DATA, {"path": s.path, "hash": s.hash, "size": s.size, "idx": s.idx, "n": s.n, "data": part})
			s.idx += 1
		if s.idx >= s.n:
			stats["bytes_out"] += s.size
			stats["files_out"] += 1
			_end_stream(s)
			progress_changed.emit()

func _end_stream(s: OutStream) -> void:
	if s.f != null:
		s.f.close()
		s.f = null
	_out_active.erase(s)

static func sha256_of(bytes: PackedByteArray) -> String:
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	ctx.update(bytes)
	return ctx.finish().hex_encode()

func _send_file(peer: int, path: String) -> void:
	if not FileAccess.file_exists(path):
		session.send_to(peer, GLCProtocol.F_DATA, {"path": path, "missing": true})
		return
	var bytes := FileAccess.get_file_as_bytes(path)
	if bytes.size() > MAX_FILE_BYTES:
		return
	var hash := sha256_of(bytes)
	var n := maxi(1, int(ceil(float(bytes.size()) / CHUNK)))
	for i in n:
		var part := bytes.slice(i * CHUNK, mini((i + 1) * CHUNK, bytes.size()))
		session.queue_to(peer, GLCProtocol.F_DATA, {"path": path, "hash": hash, "size": bytes.size(), "idx": i, "n": n, "data": part})
	stats["bytes_out"] += bytes.size()
	stats["files_out"] += 1
	progress_changed.emit()

# ====================================================================== receiving files

func _on_data(sender: int, p: Dictionary, meta: Dictionary) -> void:
	if not enabled:
		return
	var path := String(p.get("path", ""))
	if not GLCProtocol.is_syncable_path(path):
		return
	# only from whoever we asked (a late answer from someone asked before is ignored)
	if _want_from.has(path) and int(_want_from[path]) != sender:
		return
	if p.get("missing", false):
		_want_sent.erase(path)
		_want_time.erase(path)
		_want_from.erase(path)
		return
	# only data we asked for: a delete/move that arrived meanwhile cancels the transfer
	if not _want_sent.has(path) and not _incoming.has(path):
		return
	var size := int(p.get("size", -1))
	var n := int(p.get("n", 0))
	var idx := int(p.get("idx", -1))
	var data: Variant = p.get("data", null)
	var hash := String(p.get("hash", ""))
	if hash.is_empty() or size < 0 or size > MAX_FILE_BYTES or n != maxi(1, ceili(float(size) / CHUNK)) or idx < 0 or idx >= n or not (data is PackedByteArray) or (data as PackedByteArray).size() > CHUNK:
		return   # malformed transfer
	# several versions of the same file may be in flight: each one is assembled on its own
	var per: Dictionary = _incoming.get(path, {})
	_incoming[path] = per
	var inc: Dictionary = per.get(hash, {})
	if inc.is_empty():
		inc = {"hash": hash, "size": size, "n": n, "chunks": {}, "got": 0, "from": sender, "next": 0}
		if n > 1:
			# the hash is computed as the chunks arrive (in order on the reliable channel), so a big file
			# is never hashed in one go when it completes
			var ctx := HashingContext.new()
			ctx.start(HashingContext.HASH_SHA256)
			inc["ctx"] = ctx
		if size > STREAM_MIN:
			# ...and written straight to a temporary file: never the whole file in memory, no big write at the end
			DirAccess.make_dir_recursive_absolute(INCOMING_DIR)
			var tmp := _incoming_tmp(path, hash)
			var f := FileAccess.open(tmp, FileAccess.WRITE)
			if f == null:
				# never fall back to holding a huge file in memory: the pull is retried later
				GLCLog.error("arquivos", "não foi possível criar o arquivo temporário para receber %s (%s); será tentado de novo" % [path, error_string(FileAccess.get_open_error())], "part:" + path)
				if per.is_empty():
					_incoming.erase(path)
				if _want_sent.has(path):
					_want_time[path] = 0
				return
			inc["tmp"] = tmp
			inc["f"] = f
		per[hash] = inc
	if int(inc["n"]) != n:
		return
	var file_backed := inc.has("f")
	if idx >= int(inc["next"]) and not (inc["chunks"] as Dictionary).has(idx):
		# (only real progress keeps a transfer alive: repeated chunks do not)
		inc["t"] = Time.get_ticks_msec()
		_want_time[path] = inc["t"]
		inc["chunks"][idx] = data
		inc["got"] = int(inc["got"]) + 1
		if inc.has("ctx"):
			while (inc["chunks"] as Dictionary).has(int(inc["next"])):
				var c: PackedByteArray = inc["chunks"][int(inc["next"])]
				(inc["ctx"] as HashingContext).update(c)
				if file_backed:
					(inc["f"] as FileAccess).store_buffer(c)
					(inc["chunks"] as Dictionary).erase(int(inc["next"]))   # on disk now
				inc["next"] = int(inc["next"]) + 1
	if int(inc["got"]) >= int(inc["n"]):
		per.erase(hash)
		if per.is_empty():
			_incoming.erase(path)
		_write_incoming(path, inc, sender)
	progress_changed.emit()

## A version `h` of `path` was installed (or found identical, `force`). The request is satisfied when that
## was the requested version; versions still in flight that are neither requested nor newer are dropped,
## so an older transfer finishing later can never overwrite what was just installed.
func _settle_want(path: String, h: String, force: bool = false) -> void:
	var wanted := String(_want_sent.get(path, ""))
	if force or wanted == h or (wanted.is_empty() and _want_sent.has(path)):
		_want_sent.erase(path)
		_want_time.erase(path)
		_want_from.erase(path)
		_drop_incoming(path)
		return
	var per: Dictionary = _incoming.get(path, {})
	for k in per.keys():
		if k != wanted:
			_drop_inc(per[k])
			per.erase(k)
	if per.is_empty():
		_incoming.erase(path)

## Partial transfers from someone who left, or that stopped arriving, are discarded (the pull is retried).
func drop_transfers_from(peer_id: int) -> void:
	for path in _incoming.keys():
		var per: Dictionary = _incoming[path]
		for k in per.keys():
			if int(per[k].get("from", 0)) == peer_id:
				_drop_inc(per[k])
				per.erase(k)
		if per.is_empty():
			_incoming.erase(path)

func _expire_transfers(now: int) -> void:
	for path in _incoming.keys():
		var per: Dictionary = _incoming[path]
		for k in per.keys():
			if now - int(per[k].get("t", now)) > WANT_TIMEOUT_MS:
				_drop_inc(per[k])
				per.erase(k)
		if per.is_empty():
			_incoming.erase(path)

func _write_incoming(path: String, inc: Dictionary, sender: int) -> void:
	# big transfers arrived straight into a temporary file (see _on_data); small ones are in memory
	var tmp := String(inc.get("tmp", ""))
	var size := int(inc["size"])
	var bytes := PackedByteArray()
	var h := ""
	var complete := true
	if not tmp.is_empty():
		var f: FileAccess = inc["f"]
		f.close()
		inc.erase("f")
		complete = int(inc["next"]) == int(inc["n"]) and FileAccess.get_size(tmp) == size
		if complete:
			h = (inc["ctx"] as HashingContext).finish().hex_encode()
	else:
		for i in int(inc["n"]):
			bytes.append_array(inc["chunks"][i])
		if inc.has("ctx") and int(inc.get("next", 0)) == int(inc["n"]):
			h = (inc["ctx"] as HashingContext).finish().hex_encode()
		else:
			h = sha256_of(bytes)
		complete = bytes.size() == size
	inc.erase("ctx")
	if not complete or h != String(inc["hash"]):
		# (a big file changed on the sender while it was being sent, or the transfer broke): asked again
		GLCLog.warn("arquivos", "transferência de %s chegou diferente do anunciado; será pedida de novo" % path, "corrupt:" + path)
		_drop_inc(inc)
		if _want_sent.has(path):
			_want_time[path] = 0   # the retry loop asks again on its next pass
		return
	if reconciler.is_held(path):
		# in conflict here: kept aside, never written over your file
		if not tmp.is_empty():
			bytes = FileAccess.get_file_as_bytes(tmp)
			_drop_inc(inc)
		_settle_want(path, h, true)
		reconciler.on_staged(path, h, bytes, sender)
		return
	var accepted: Variant = _ack_to.get(path, null)   # host: a client's change we agreed to take
	if session.is_hosting and accepted is Dictionary and String(accepted["hash"]) != h:
		if session.peers.has(int(accepted["peer"])) and int(accepted["peer"]) == sender:
			# not the version that passed the version check (an older transfer): never installed
			_drop_inc(inc)
			_settle_want(path, h)
			return
		_ack_to.erase(path)   # (whoever it was accepted from left: that acceptance is void)
		accepted = null
	var replace_open := session.is_hosting and accepted != null and _is_live(path)
	if _is_live(path) and not replace_open:
		_drop_inc(inc)
		_settle_want(path, h, true)   # pulled again (fresh) when the file is closed
		_deferred[path] = {"hash": h, "size": size, "from": sender}
		return
	var prev := String(manifest.get(path, [""])[0]) if manifest.has(path) else ""
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	_register_dir_chain(path.get_base_dir())
	if FileAccess.file_exists(path) and _local_hash_now(path) == h:
		# identical to what we have: satisfies the request only if this is the version asked for (or a
		# retry asked for "whatever you have now"); an older answer must not cancel a newer request
		_drop_inc(inc)
		if String(_want_sent.get(path, "")) in [h, ""]:
			_settle_want(path, h, true)
		var mt0 := FileAccess.get_modified_time(path)
		manifest[path] = [h, size, mt0]
		_cache[path] = [mt0, size, h]
		_pending_change.erase(path)
		_count_pulled()
		store.set_base(path, h, bytes if tmp.is_empty() else null)
		_ack_accepted(path, h)
		_fan_out(path, h, size, sender, PackedByteArray(), prev)   # we may never announce it ourselves now
		return
	var installed := _install_file(path, tmp, h, size) if not tmp.is_empty() else _replace_file(path, bytes, h)
	if not installed:
		_drop_inc(inc)
		return   # (the pull stays pending and is retried)
	inc.erase("tmp")   # (it is the project file now)
	_settle_want(path, h)
	_deferred_del.erase(path)
	stats["bytes_in"] += size
	stats["files_in"] += 1
	_request_fs_refresh()
	store.set_base(path, h, bytes if tmp.is_empty() else null)
	file_arrived.emit(path)
	_count_pulled()
	GLCProtocol.trace("written %s" % path)
	_ack_accepted(path, h)
	_fan_out(path, h, size, sender, bytes, prev)
	# the host's open copy and everybody editing it live follow the new file (also when only clients have
	# it open: their live state would otherwise put the old content back). After the fan-out: re-saving the
	# open copy may announce a newer version, which must come second.
	if session.is_hosting and accepted != null and reload_live.is_valid():
		reload_live.call(path)
	progress_changed.emit()

## The hash of the local copy of `path` (big files: the index's, when it is known to be current).
func _local_hash_now(path: String) -> String:
	var size := FileAccess.get_size(path)
	if size > HOT_HASH_LIMIT:
		var m: Variant = manifest.get(path, null)
		var mt := FileAccess.get_modified_time(path)
		if m is Array and int(m[1]) == size and int(m[2]) == mt and mt < int(Time.get_unix_time_from_system()) - HOT_SECONDS and not _suspect.has(path):
			return String(m[0])
	return FileAccess.get_sha256(path)

func _ack_accepted(path: String, h: String) -> void:
	var accepted: Variant = _ack_to.get(path, null)
	if accepted is Dictionary and String(accepted["hash"]) == h:
		_ack_to.erase(path)
		_ack(int(accepted["peer"]), path, h)

## Atomically replaces `path` with `bytes` (sha256 `h`), keeping a backup of the previous file.
## False (and the file untouched) when anything fails.
func _replace_file(path: String, bytes: PackedByteArray, h: String) -> bool:
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var tmp := path + ".glc_tmp"
	var n := 2
	while FileAccess.file_exists(tmp):   # never write over an existing file (leftover or not)
		if n >= 100:
			GLCLog.error("arquivos", "não há nome livre para o arquivo temporário de %s; arquivo mantido como estava" % path, "write:" + path)
			return false
		tmp = "%s.%d.glc_tmp" % [path, n]
		n += 1
	var f := FileAccess.open(tmp, FileAccess.WRITE)
	if f == null:
		GLCLog.error("arquivos", "não foi possível gravar %s (%s)" % [path, error_string(FileAccess.get_open_error())], "write:" + path)
		return false
	var stored := f.store_buffer(bytes)
	var werr := f.get_error()
	f.close()
	# never replace anything with an incomplete write (disk full...). Small files are read back and
	# hashed; a big one is checked by the write result and its size (reading it all again would stall).
	var complete := stored and werr == OK and FileAccess.get_size(tmp) == bytes.size()
	if complete and bytes.size() <= ASYNC_HASH_MIN:
		complete = FileAccess.get_sha256(tmp) == h
	if not complete:
		GLCLog.error("arquivos", "gravação incompleta de %s (disco cheio?): arquivo mantido como estava" % path, "write:" + path)
		DirAccess.remove_absolute(tmp)
		return false
	return _install_file(path, tmp, h, bytes.size())

## Puts the verified file `tmp` (content `h`, `size` bytes) in place of `path`: the previous file is
## backed up first and restored if the swap fails. False (and `path` as it was) on any failure; the
## temporary file is removed then.
func _install_file(path: String, tmp: String, h: String, size: int) -> bool:
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	_last_backup = ""
	if FileAccess.file_exists(path):
		if not _backup(path, true):
			GLCLog.error("arquivos", "não foi possível guardar backup de %s: arquivo mantido como estava" % path, "backup:" + path)
			DirAccess.remove_absolute(tmp)
			return false
		if FileAccess.file_exists(path):
			DirAccess.remove_absolute(path)   # (backed up by copy)
	var err := DirAccess.rename_absolute(tmp, path)
	if err != OK:
		# the previous file goes back where it was (from its backup)
		var restored := not _last_backup.is_empty() and not FileAccess.file_exists(path) and DirAccess.copy_absolute(_last_backup, path) == OK
		GLCLog.error("arquivos", "falha ao mover arquivo temporário para %s; %s" % [path, "o arquivo anterior foi restaurado" if restored else "a cópia anterior está em " + _last_backup], "write:" + path)
		DirAccess.remove_absolute(tmp)
		return false
	var m := FileAccess.get_modified_time(path)
	manifest[path] = [h, size, m]
	_cache[path] = [m, size, h]
	_cache_dirty = true
	_pending_change.erase(path)
	_missing_count.erase(path)
	return true

## Host: the author sent us the bytes, now tell everyone else. `prev` = the version it replaced here.
func _fan_out(path: String, h: String, size: int, sender: int, bytes: PackedByteArray = PackedByteArray(), prev: String = "") -> void:
	if not session.is_hosting:
		return
	var payload := _notice_payload(path, h, size, bytes)
	payload["parent"] = prev
	for pid in session.peers:
		if pid != 1 and pid != sender:
			session.send_to(pid, GLCProtocol.F_NOTICE, payload)

# ====================================================================== used by the reconciler

## Asks the session for version `hash` of a held file (it is staged, not written).
func fetch_for_conflict(path: String, hash: String, from: int) -> void:
	if hash.is_empty() or not session.is_active_session:
		return
	if from != 1 and not session.peers.has(from):
		from = 1
	_request_pull(from, path, hash)

## Writes a decision into the project. Returns the backup path of the replaced file ("" if there was
## none) or "!" on failure. The editor's copy is reloaded by the caller.
func write_local(path: String, bytes: PackedByteArray) -> String:
	var h := sha256_of(bytes)
	if FileAccess.file_exists(path) and FileAccess.get_sha256(path) == h:
		return ""
	if not _replace_file(path, bytes, h):
		return "!"
	_register_dir_chain(path.get_base_dir())
	_request_fs_refresh()
	return _last_backup

## Deletes a file as a decision (backup kept). Returns the backup path, "" if absent, "!" on failure.
func delete_local(path: String) -> String:
	if not FileAccess.file_exists(path):
		manifest.erase(path)
		return ""
	_last_backup = ""
	_apply_delete(path)
	if FileAccess.file_exists(path):
		return "!"
	return _last_backup

## Sends our version of `path` as the decision of a conflict, based on the host's version `parent`.
func push_file(path: String, parent: String) -> void:
	if not FileAccess.file_exists(path):
		return
	var h := FileAccess.get_sha256(path)
	var size := FileAccess.get_size(path)
	manifest[path] = [h, size, FileAccess.get_modified_time(path)]
	_pending_change.erase(path)
	_await_ack[path] = h
	var payload := _notice_payload(path, h, size)
	payload["parent"] = parent
	_broadcast(GLCProtocol.F_NOTICE, payload)

func push_delete(path: String, parent: String) -> void:
	_await_ack[path] = ""
	manifest.erase(path)
	_broadcast(GLCProtocol.F_DEL, {"path": path, "parent": parent})

## Sends our current copy of `path` to the session as an ordinary change (after a restore from backup).
## Outside a session nothing is needed: the next join sees it as your change.
func announce_file(path: String) -> void:
	if not enabled or not session.is_active_session or not baseline_done or not FileAccess.file_exists(path):
		return
	manifest[path] = [FileAccess.get_sha256(path), FileAccess.get_size(path), FileAccess.get_modified_time(path)]
	_pending_change.erase(path)
	_announce_change(path)

## A conflict was settled: live editing of the file may start (the scanner handles the rest).
func on_conflict_closed(path: String) -> void:
	_deferred.erase(path)
	# versions asked for while the conflict was open are obsolete: the decision is the current version.
	# A transfer still in flight must never land on top of it (anything newer comes with a new notice).
	_want_sent.erase(path)
	_want_time.erase(path)
	_want_from.erase(path)
	_drop_incoming(path)
	_force_scan = true
	progress_changed.emit()

func _count_pulled() -> void:
	_pulled += 1
	if reconcile_state == "pulling" and _pulled >= _expected_pulls:
		reconcile_state = "done"
		activity.emit("Arquivos sincronizados (%d recebidos)" % _pulled)

var _last_backup: String = ""   # where the last _backup() put its copy

## Keeps a copy of `path` in res://.glc_backup/<session>/ (used for project.godot before the host's
## settings are applied). Returns the copy's path, or "" when it could not be made.
func backup_copy(path: String) -> String:
	if not FileAccess.file_exists(path):
		return ""
	if _backup_stamp.is_empty():
		_backup_stamp = Time.get_datetime_string_from_system().replace(":", "-").replace("T", "_")
	_last_backup = ""
	return _last_backup if _backup(path) else ""

## Keeps a copy of `path` in the backup folder. With `move`, the file itself goes there (instant, no copy
## of a big file); the caller is about to replace it anyway.
func _backup(path: String, move: bool = false) -> bool:
	var rel := path.trim_prefix("res://")
	var dst := "%s/%s/%s" % [BACKUP_DIR, _backup_stamp if not _backup_stamp.is_empty() else "session", rel]
	if FileAccess.file_exists(dst):
		# several versions of the same file in one session: none of them is overwritten
		var ext := dst.get_extension()
		var stem := dst.get_basename() if not ext.is_empty() else dst
		var n := 2
		while FileAccess.file_exists(stem + ".%d" % n + ("." + ext if not ext.is_empty() else "")) and n < 1000:
			n += 1
		dst = stem + ".%d" % n + ("." + ext if not ext.is_empty() else "")
	DirAccess.make_dir_recursive_absolute(dst.get_base_dir())
	if move and DirAccess.rename_absolute(path, dst) == OK:
		stats["backups"] += 1
		_last_backup = dst
		return true
	if move and FileAccess.get_size(path) > ASYNC_HASH_MIN:
		return false   # (a big file that cannot be moved - in use? - is not copied on the editor thread: retried later)
	if DirAccess.copy_absolute(path, dst) == OK:
		stats["backups"] += 1
		_last_backup = dst
		return true
	return false
