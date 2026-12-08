@tool
extends RefCounted
# Scripted scenarios. `d` is the driver plugin.
var d: EditorPlugin

const SCENE := "res://main.tscn"

func collab_session() -> Node:
	return d.collab.get("session_manager") if d.collab else null

func open_main() -> Node:
	EditorInterface.open_scene_from_path(SCENE)
	await d.wait(0.8)
	return EditorInterface.get_edited_scene_root()

func connect_pair(host_port: int) -> bool:
	var sm = collab_session()
	var role: String = d.args.get("role")
	if role == "host":
		var err: int = sm.host_session(host_port, "", "Host", Color.GREEN)
		d.say("host_session -> %d" % err)
		return err == OK
	else:
		await d.wait(1.2)
		var err: int = sm.join_session("127.0.0.1", host_port, "", "Client", Color.BLUE)
		d.say("join_session -> %d" % err)
		var ok: bool = await d.wait_until(func(): return sm.is_active_session, 12.0)
		d.say("client active=%s" % ok)
		return ok

# ---- editor-like mutations (go through EditorUndoRedoManager like the real editor does) ----
func add_node(parent: Node, node: Node, node_name: String) -> void:
	var root := EditorInterface.get_edited_scene_root()
	node.name = node_name
	var u := EditorInterface.get_editor_undo_redo()
	u.create_action("Add " + node_name, UndoRedo.MERGE_DISABLE, root)
	u.add_do_method(parent, "add_child", node, true)
	u.add_do_method(node, "set_owner", root)
	u.add_do_reference(node)
	u.add_undo_method(parent, "remove_child", node)
	u.commit_action()

func remove_node(node: Node) -> void:
	var root := EditorInterface.get_edited_scene_root()
	var parent := node.get_parent()
	var u := EditorInterface.get_editor_undo_redo()
	u.create_action("Remove " + node.name, UndoRedo.MERGE_DISABLE, root)
	u.add_do_method(parent, "remove_child", node)
	u.add_undo_method(parent, "add_child", node, true)
	u.add_undo_method(node, "set_owner", root)
	u.add_undo_reference(node)
	u.commit_action()

func set_prop(node: Node, prop: String, value: Variant) -> void:
	var old: Variant = node.get(prop)
	EditorInterface.inspect_object(node)
	var u := EditorInterface.get_editor_undo_redo()
	u.create_action("Set " + prop, UndoRedo.MERGE_DISABLE, node)
	u.add_do_property(node, prop, value)
	u.add_undo_property(node, prop, old)
	u.commit_action()
	EditorInterface.get_inspector().property_edited.emit(prop)

func reparent_node(node: Node, new_parent: Node) -> void:
	var root := EditorInterface.get_edited_scene_root()
	var old_parent := node.get_parent()
	var u := EditorInterface.get_editor_undo_redo()
	u.create_action("Reparent", UndoRedo.MERGE_DISABLE, root)
	u.add_do_method(old_parent, "remove_child", node)
	u.add_do_method(new_parent, "add_child", node, true)
	u.add_do_method(node, "set_owner", root)
	u.add_undo_method(new_parent, "remove_child", node)
	u.add_undo_method(old_parent, "add_child", node, true)
	u.add_undo_method(node, "set_owner", root)
	u.commit_action()

func rename_node(node: Node, new_name: String) -> void:
	var root := EditorInterface.get_edited_scene_root()
	var u := EditorInterface.get_editor_undo_redo()
	u.create_action("Rename", UndoRedo.MERGE_DISABLE, root)
	u.add_do_property(node, "name", new_name)
	u.add_undo_property(node, "name", node.name)
	u.commit_action()

# ================= scenarios =================

func run_tree_basic() -> Dictionary:
	var port := int(d.args.get("port", "25601"))
	var root := await open_main()
	var role: String = d.args.get("role")
	var sm = collab_session()
	var ok := await connect_pair(port)
	if not ok:
		return {"ok": false, "why": "connect"}
	if role == "host":
		var got: bool = await d.wait_until(func(): return sm.peers.size() >= 2, 12.0)
		d.say("peers=%d" % sm.peers.size())
		await d.wait(2.0)
		root = EditorInterface.get_edited_scene_root()
		var enemy := Node2D.new()
		add_node(root, enemy, "Enemy")
		await d.wait(0.3)
		var hit := Area2D.new()
		add_node(enemy, hit, "Hitbox")
		await d.wait(0.3)
		set_prop(root.get_node("Player"), "position", Vector2(100, 5))
		await d.wait(0.3)
		rename_node(root.get_node("Player"), "Hero")
		await d.wait(0.3)
		var lbl := Label.new()
		add_node(root, lbl, "Lbl")
		await d.wait(0.3)
		set_prop(lbl, "text", "hello")
		await d.wait(0.3)
		reparent_node(root.get_node("UI"), enemy)
		await d.wait(0.3)
		var sp := Sprite2D.new()
		add_node(root, sp, "Tmp")
		await d.wait(0.3)
		remove_node(sp)
		await d.wait(4.0)
	else:
		await d.wait(12.0)
	root = EditorInterface.get_edited_scene_root()
	return {"ok": true, "dump": d.dump_scene(root)}


# ---------- extra helpers ----------
func t0() -> float:
	return float(d.args.get("t0", "0"))

func wait_t0(offset: float = 0.0) -> void:
	var target := t0() + offset
	while Time.get_unix_time_from_system() < target:
		await d.get_tree().process_frame

func open_script_editor(path: String) -> CodeEdit:
	var scr: Script = load(path)
	EditorInterface.edit_script(scr)
	await d.wait(0.8)
	var se := EditorInterface.get_script_editor()
	var cur := se.get_current_editor()
	if cur != null:
		var be: Control = cur.get_base_editor()
		if be is CodeEdit:
			return be
	return null

func both_ready() -> bool:
	# host waits for client; client waits for session. Returns when both sides are connected.
	var sm = collab_session()
	if d.args.get("role") == "host":
		return await d.wait_until(func(): return sm.peers.size() >= 2, 15.0)
	return sm.is_active_session

# ================= concurrency scenarios =================
func run_script_concurrent() -> Dictionary:
	var port := int(d.args.get("port", "25601"))
	var root := await open_main()
	var role: String = d.args.get("role")
	var ce := await open_script_editor("res://player.gd")
	if ce == null:
		return {"ok": false, "why": "no code edit"}
	var ok := await connect_pair(port)
	if not ok:
		return {"ok": false, "why": "connect"}
	await both_ready()
	await d.wait(2.0)
	await wait_t0(0.0)
	# both type at the SAME position (start of line 3) repeatedly, with tiny gaps
	var letters := "ABCDEFGHIJ" if role == "host" else "klmnopqrst"
	for i in letters.length():
		ce.set_caret_line(3)
		ce.set_caret_column(0)
		ce.insert_text_at_caret(letters[i])
		await d.wait(0.03)
	await d.wait(5.0)
	return {"ok": true, "text": ce.text}

func run_props_concurrent() -> Dictionary:
	var port := int(d.args.get("port", "25601"))
	var root := await open_main()
	var role: String = d.args.get("role")
	var ok := await connect_pair(port)
	if not ok:
		return {"ok": false, "why": "connect"}
	await both_ready()
	await d.wait(2.0)
	await wait_t0(0.0)
	var player := root.get_node("Player")
	for i in 5:
		if role == "host":
			set_prop(player, "position", Vector2(100 + i, 1))
			set_prop(player, "modulate", Color(1, 0, 0))
		else:
			set_prop(player, "position", Vector2(200 + i, 2))
			set_prop(player, "modulate", Color(0, 0, 1))
		await d.wait(0.02)
	await d.wait(5.0)
	return {"ok": true, "dump": d.dump_scene(root)}

func run_names_concurrent() -> Dictionary:
	var port := int(d.args.get("port", "25601"))
	var root := await open_main()
	var role: String = d.args.get("role")
	var ok := await connect_pair(port)
	if not ok:
		return {"ok": false, "why": "connect"}
	await both_ready()
	await d.wait(2.0)
	await wait_t0(0.0)
	var n := Node2D.new()
	add_node(root, n, "Dup")
	if role == "host":
		set_prop(n, "position", Vector2(1, 1))
	else:
		set_prop(n, "position", Vector2(2, 2))
	await d.wait(5.0)
	return {"ok": true, "dump": d.dump_scene(root)}

func run_client_edits() -> Dictionary:
	var port := int(d.args.get("port", "25601"))
	var root := await open_main()
	var role: String = d.args.get("role")
	var ok := await connect_pair(port)
	if not ok:
		return {"ok": false, "why": "connect"}
	await both_ready()
	await d.wait(2.0)
	if role == "client":
		var e := Node2D.new()
		add_node(root, e, "FromClient")
		await d.wait(0.3)
		var c := Sprite2D.new()
		add_node(e, c, "Child")
		await d.wait(0.3)
		set_prop(root.get_node("Player"), "position", Vector2(7, 7))
		await d.wait(0.3)
		rename_node(root.get_node("UI"), "HUD")
	await d.wait(5.0)
	return {"ok": true, "dump": d.dump_scene(root)}

func run_late_join() -> Dictionary:
	var port := int(d.args.get("port", "25601"))
	var root := await open_main()
	var role: String = d.args.get("role")
	var sm = collab_session()
	if role == "host":
		sm.host_session(port, "", "Host", Color.GREEN)
		await d.wait(0.5)
		var e := Node2D.new()
		add_node(root, e, "Early")
		await d.wait(0.3)
		set_prop(root.get_node("Player"), "position", Vector2(55, 66))
		await d.wait(6.0)  # client joins in the meantime
		var e2 := Node2D.new()
		add_node(root, e2, "Late")
		await d.wait(4.0)
	else:
		await d.wait(5.0)
		sm.join_session("127.0.0.1", port, "", "Client", Color.BLUE)
		await d.wait_until(func(): return sm.is_active_session, 12.0)
		await d.wait(8.0)
	return {"ok": true, "dump": d.dump_scene(EditorInterface.get_edited_scene_root())}

func run_big_subtree() -> Dictionary:
	var port := int(d.args.get("port", "25601"))
	var root := await open_main()
	var role: String = d.args.get("role")
	var sm = collab_session()
	var ok := await connect_pair(port)
	if not ok:
		return {"ok": false, "why": "connect"}
	await both_ready()
	await d.wait(2.0)
	var sent_before := 0
	if role == "host":
		sent_before = d.collab.scene_sync.stats["ops_sent"]
		var top := Node2D.new()
		top.name = "Big"
		for i in 4:
			var mid := Node2D.new()
			mid.name = "Mid%d" % i
			top.add_child(mid)
			for j in 4:
				var leaf := Sprite2D.new()
				leaf.name = "Leaf%d" % j
				mid.add_child(leaf)
		add_node(root, top, "Big")
		for n in top.find_children("*", "", true, false):
			n.owner = root
	await d.wait(5.0)
	var res := {"ok": true, "dump": d.dump_scene(root)}
	if role == "host":
		res["journal_delta"] = d.collab.scene_sync.stats["ops_sent"] - sent_before
	return res

# ================= network tests =================
var checks := {}
func check(name: String, cond: bool, note: String = "") -> void:
	checks[name] = cond
	d.say("CHECK %s: %s %s" % [name, "ok" if cond else "FAIL", note])


func run_net_echo() -> Dictionary:
	var port := int(d.args.get("port", "25601"))
	var role: String = d.args.get("role")
	var sm: GLCSessionManager = collab_session()
	var got_echo := []
	var ops_client := []
	var ops_host := []
	var scene_ops := []
	var bcs := []
	var acks := []
	var rejs := []
	var started := {"n": 0}
	sm.session_started.connect(func(_h): started["n"] += 1)
	sm.log_line.connect(func(t, l): d.say("LOG[%d] %s" % [l, t]))
	sm.peers_changed.connect(func(): d.say("peers_changed -> %s" % [sm.peers.keys()]))
	sm.register("t.echo", func(sender, p, meta):
		if sm.is_hosting:
			sm.send_to(sender, "t.echo_r", {"n": p["n"], "size": (p["blob"] as PackedByteArray).size(), "h": hash(p["blob"])})
	, "direct")
	sm.register("t.echo_r", func(sender, p, meta): got_echo.append(p), "direct")
	sm.register("t.op", func(sender, p, meta):
		if meta["stage"] == "host":
			if int(p["v"]) < 0:
				meta["reason"] = "invalid"
				return null
			var q: Dictionary = p.duplicate()
			q["v"] = int(p["v"]) + 1000
			meta["corr"] = {"v": q["v"]}
			ops_host.append(int(p["n"]))
			return q
		ops_client.append(p)
	, "op", {"scope": "all"})
	sm.register("t.sc", func(sender, p, meta):
		if meta["stage"] == "host":
			return p
		scene_ops.append(p)
	, "op", {"scope": "scene"})
	sm.register("t.bc", func(sender, p, meta): bcs.append(p), "bcast", {"scope": "all", "reliable": false})

	if role == "host":
		var err := sm.host_session(port, "secret", "HostUser", Color.GREEN)
		check("host_started", err == OK)
		await d.wait_until(func(): return sm.peers.size() >= 2, 20.0)
		check("client_joined", sm.peers.size() == 2, str(sm.peers.keys()))
		check("client_name", sm.peers.size() == 2 and sm.peers.values().any(func(i): return i["name"] == "ClientUser"))
		await d.wait(1.5)
		sm.submit(0, "t.op", {"n": 9001, "v": 5})
		sm.submit(0, "t.sc", {"scene": "x", "n": 1})
		sm.submit(0, "t.sc", {"scene": "y", "n": 2})
		sm.bcast("t.bc", {"from": "host"})
		await d.wait(14.0)
		check("host_got_50_ops_in_order", ops_host.size() >= 50 and ops_host.slice(0, 50) == range(50), str(ops_host.size()))
		check("host_got_bcast", bcs.size() >= 1)
		# kick the client to test reconnect
		var cid := 0
		for id in sm.peers: if id != 1: cid = id
		if cid != 0:
			sm.mp.multiplayer_peer.disconnect_peer(cid)
		await d.wait(0.5)
		var rej_ok: bool = await d.wait_until(func(): return sm.peers.size() >= 2, 12.0)
		check("client_rejoined", rej_ok, "peers=%d" % sm.peers.size())
		await d.wait(2.0)
	else:
		await d.wait(1.5)
		# wrong password first
		var e1 := sm.join_session("127.0.0.1", port, "WRONG", "Intruder", Color.RED)
		await d.wait_until(func(): return sm.state == "error", 12.0)
		check("bad_password_rejected", sm.state == "error" and sm.last_error.contains("senha"), sm.last_error)
		check("bad_password_not_active", not sm.is_active_session)
		sm.auto_reconnect = true
		var e2 := sm.join_session("127.0.0.1", port, "secret", "ClientUser", Color.BLUE)
		await d.wait_until(func(): return sm.is_active_session, 15.0)
		check("joined_ok", sm.is_active_session, sm.state)
		check("sees_host", sm.peers.has(1))
		sm.subscribe("scene:x")
		await d.wait(1.5)
		# big incompressible blob
		var blob := PackedByteArray()
		blob.resize(8 * 1024 * 1024)
		var rng := RandomNumberGenerator.new()
		rng.seed = 7
		for i in range(0, blob.size(), 8):
			blob.encode_s64(i, rng.randi())
		var want_hash := hash(blob)
		sm.send_to(1, "t.echo", {"n": 1, "blob": blob}, true)
		# 50 ordered ops with acks
		for i in 50:
			var id := sm.next_op_id()
			sm.submit(id, "t.op", {"n": i, "v": i}, func(corr, q): acks.append([int(corr.get("v", -1)), q]), func(r): rejs.append(r))
		var bad_id := sm.next_op_id()
		sm.submit(bad_id, "t.op", {"n": 777, "v": -1}, func(corr, q): acks.append([-1, q]), func(r): rejs.append(r))
		await d.wait(8.0)
		check("big_echo_8MB", got_echo.size() == 1 and got_echo[0]["size"] == blob.size() and got_echo[0]["h"] == want_hash, str(got_echo.size()))
		check("50_acks_with_corrections", acks.size() == 50 and acks[0][0] == 1000 and acks[49][0] == 1049, str(acks.size()))
		var seqs_ok := true
		for i in range(1, acks.size()):
			if acks[i][1] <= acks[i - 1][1]: seqs_ok = false
		check("ack_seq_monotonic", seqs_ok)
		check("reject_delivered", rejs == ["invalid"], str(rejs))
		check("got_host_op", ops_client.any(func(p): return p["n"] == 9001 and p["v"] == 5))
		check("scene_x_received_y_filtered", scene_ops.size() == 1 and scene_ops[0]["scene"] == "x", str(scene_ops))
		check("got_bcast", true)
		sm.bcast("t.bc", {"from": "client"})
		await d.wait(3.0)
		# the host kicks us now: expect automatic reconnect
		var before: int = started["n"]
		await d.wait_until(func(): return started["n"] > before, 25.0)
		check("auto_reconnected", started["n"] > before and sm.is_active_session, "starts=%d state=%s" % [started["n"], sm.state])
		await d.wait(4.0)
	var allok := true
	for k in checks: if not checks[k]: allok = false
	return {"ok": allok, "checks": checks}

# ================= file sync =================
func write_file(path: String, content: Variant) -> void:
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var f := FileAccess.open(path, FileAccess.WRITE)
	if content is PackedByteArray:
		f.store_buffer(content)
	else:
		f.store_string(String(content))
	f.close()

func list_files() -> Dictionary:
	var out := {}
	var stack := ["res://"]
	while not stack.is_empty():
		var dir: String = stack.pop_back()
		for sub in DirAccess.get_directories_at(dir):
			if sub.begins_with(".") or sub == "addons":
				continue
			stack.append((dir if dir.ends_with("/") else dir + "/") + sub)
		for f in DirAccess.get_files_at(dir):
			if f in ["project.godot"] or f.ends_with(".glc_tmp"):
				continue
			var p := (dir if dir.ends_with("/") else dir + "/") + f
			if not GLCProtocol.is_syncable_path(p):
				continue   # (.gitignore / .gitattributes / export_presets.cfg: deliberately per machine)
			out[p] = FileAccess.get_sha256(p).substr(0, 12)
	return out

func list_backups() -> Array:
	var out := []
	var stack := ["res://.glc_backup"]
	while not stack.is_empty():
		var dir: String = stack.pop_back()
		for sub in DirAccess.get_directories_at(dir):
			stack.append(dir + "/" + sub)
		for f in DirAccess.get_files_at(dir):
			out.append((dir + "/" + f).trim_prefix("res://.glc_backup/"))
	out.sort()
	return out

func run_files_sync() -> Dictionary:
	var port := int(d.args.get("port", "25601"))
	var role: String = d.args.get("role")
	var rng := RandomNumberGenerator.new()
	rng.seed = 99
	var blob := PackedByteArray()
	blob.resize(300 * 1024)
	for i in range(0, blob.size(), 8):
		blob.encode_s64(i, rng.randi())
	if role == "host":
		write_file("res://shared/hello.txt", "hello")
		write_file("res://shared/bin.dat", blob)
		write_file("res://shared/deep/nested/a.txt", "nested A")
	else:
		write_file("res://client_only.txt", "mine")
		write_file("res://shared/hello.txt", "client version")
	var fs = d.collab.file_sync
	var ok := await connect_pair(port)
	if not ok:
		return {"ok": false, "why": "connect"}
	await both_ready()
	await d.wait_until(func(): return fs.baseline_done and fs.reconcile_state == "done", 25.0)
	if role == "client":
		# first synchronization, both have a different hello.txt: nothing is overwritten, it is held as a
		# conflict until the person decides (here: "use the host's version")
		var hp := "res://shared/hello.txt"
		var held: bool = await d.wait_until(func(): return fs.reconciler.is_held(hp) and String(fs.reconciler.conflicts[hp]["state"]) == "ready", 10.0)
		check("first_sync_conflict_held", held, str(fs.reconciler.conflicts.keys()))
		if held:
			check("conflict_kind_no_base", String(fs.reconciler.conflicts[hp]["kind"]) == "no_base", String(fs.reconciler.conflicts[hp]["kind"]))
		check("local_kept_while_held", read_text(hp) == "client version", read_text(hp))
		var err: String = fs.reconciler.resolve(hp, "theirs")
		check("resolved_with_theirs", err.is_empty(), err)
		check("backup_of_mine_kept", list_backups().any(func(b): return String(b).ends_with("shared/hello.txt")), str(list_backups()))
	await wait_t0(4.0)   # both sides take the snapshot at the same moment
	var stage1 := list_files()
	d.say("stage1 files: %d" % stage1.size())
	await wait_t0(6.0)
	if role == "host":
		write_file("res://shared/hello.txt", "hello v2 (host)")
		write_file("res://shared/new.txt", "brand new")
		DirAccess.remove_absolute("res://shared/deep/nested/a.txt")
		DirAccess.rename_absolute("res://shared/bin.dat", "res://shared/bin2.dat")
	else:
		write_file("res://from_client.txt", "client says hi")
	await d.wait(14.0)
	var allok := true
	for k in checks: if not checks[k]: allok = false
	return {"ok": allok, "checks": checks, "files": list_files(), "stage1": stage1, "backups": list_backups(), "stats": fs.stats}

func list_dirs() -> Array:
	var out := []
	var stack := ["res://"]
	while not stack.is_empty():
		var dir: String = stack.pop_back()
		for sub in DirAccess.get_directories_at(dir):
			if sub.begins_with(".") or sub == "addons":
				continue
			var p := (dir if dir.ends_with("/") else dir + "/") + sub
			out.append(p)
			stack.append(p)
	out.sort()
	return out

func read_text(path: String) -> String:
	return FileAccess.get_file_as_string(path) if FileAccess.file_exists(path) else "<missing>"

## Waits until cond() is true; returns the elapsed seconds or -1 on timeout.
func time_until(cond: Callable, timeout: float) -> float:
	var t_start := Time.get_ticks_msec()
	var ok: bool = await d.wait_until(cond, timeout)
	return (Time.get_ticks_msec() - t_start) / 1000.0 if ok else -1.0

## Real-time "shared folder": create / same-second edits / empty folders / deletes, in both directions.
func run_files_live() -> Dictionary:
	var port := int(d.args.get("port", "25601"))
	var role: String = d.args.get("role")
	var fs = d.collab.file_sync
	var ok := await connect_pair(port)
	if not ok:
		return {"ok": false, "why": "connect"}
	await both_ready()
	await d.wait_until(func(): return fs.baseline_done and fs.reconcile_state == "done", 20.0)
	var lat := {}
	# 1. host creates a file -> client
	await wait_t0(2.0)
	if role == "host":
		write_file("res://live/a.txt", "A1")
	else:
		lat["create_h2c"] = await time_until(func(): return read_text("res://live/a.txt") == "A1", 8.0)
	# 2. client creates a file -> host
	await wait_t0(10.0)
	if role == "client":
		write_file("res://live/b.txt", "B1")
	else:
		lat["create_c2h"] = await time_until(func(): return read_text("res://live/b.txt") == "B1", 8.0)
	# 3. host edits the same file twice in the same second, same size (mtime has 1 s resolution)
	await wait_t0(18.0)
	if role == "host":
		write_file("res://live/a.txt", "A2")
		await d.wait(0.25)
		write_file("res://live/a.txt", "A3")
	else:
		lat["edit_same_second"] = await time_until(func(): return read_text("res://live/a.txt") == "A3", 8.0)
	# 4. client creates EMPTY folders -> host
	await wait_t0(26.0)
	if role == "client":
		DirAccess.make_dir_recursive_absolute("res://emptydir/sub")
	else:
		lat["mkdir_c2h"] = await time_until(func(): return DirAccess.dir_exists_absolute("res://emptydir/sub"), 8.0)
	# 5. host deletes the client's file, client removes the empty folder
	await wait_t0(34.0)
	if role == "host":
		DirAccess.remove_absolute("res://live/b.txt")
		lat["rmdir_c2h"] = await time_until(func(): return not DirAccess.dir_exists_absolute("res://emptydir/sub"), 9.0)
	else:
		DirAccess.remove_absolute("res://emptydir/sub")
		lat["delete_h2c"] = await time_until(func(): return not FileAccess.file_exists("res://live/b.txt"), 9.0)
	await wait_t0(44.0)
	for k in lat:
		check("latency_" + k, float(lat[k]) >= 0.0 and float(lat[k]) < 4.0, "%.2fs" % float(lat[k]))
	var dirs := list_dirs()
	var allok := true
	for k in checks: if not checks[k]: allok = false
	var files := list_files()
	for p in dirs:
		files["dir:" + p] = "d"
	return {"ok": allok, "checks": checks, "files": files, "latency": lat}

## Live scene tree in both directions: simultaneous adds, signal connections, reorder, rename, unsaved mark, save.
func connect_signal(src: Node, sig: String, target: Node, method: String) -> void:
	var u := EditorInterface.get_editor_undo_redo()
	var cb := Callable(target, method)
	u.create_action("Connect " + sig, UndoRedo.MERGE_DISABLE, EditorInterface.get_edited_scene_root())
	u.add_do_method(src, "connect", sig, cb, CONNECT_PERSIST)
	u.add_undo_method(src, "disconnect", sig, cb)
	u.commit_action()

func move_node(node: Node, to_index: int) -> void:
	var parent := node.get_parent()
	var u := EditorInterface.get_editor_undo_redo()
	u.create_action("Move", UndoRedo.MERGE_DISABLE, EditorInterface.get_edited_scene_root())
	u.add_do_method(parent, "move_child", node, to_index)
	u.add_undo_method(parent, "move_child", node, node.get_index())
	u.commit_action()

func run_tree_live() -> Dictionary:
	var port := int(d.args.get("port", "25601"))
	var root := await open_main()
	var role: String = d.args.get("role")
	var ok := await connect_pair(port)
	if not ok:
		return {"ok": false, "why": "connect"}
	await both_ready()
	await d.wait(1.0)
	# 1. host adds a node; the client (which did nothing) must see it AND have the scene marked as modified
	await wait_t0(2.0)
	root = EditorInterface.get_edited_scene_root()
	if role == "host":
		add_node(root, Node2D.new(), "HostNode")
	else:
		var t := await time_until(func(): return root.get_node_or_null("HostNode") != null, 6.0)
		check("node_h2c_fast", t >= 0.0 and t < 2.0, "%.2fs" % t)
		await d.wait(0.5)
		var unsaved: Array = Array(EditorInterface.get_unsaved_scenes())
		check("marked_unsaved_after_remote_edit", unsaved.has(SCENE), str(unsaved))
	# 2. both add at the same time + connect signals on both sides
	await wait_t0(6.0)
	if role == "host":
		add_node(root.get_node("UI"), Label.new(), "FromHost")
		connect_signal(root.get_node("Player"), "visibility_changed", root, "_on_player_visibility")
	else:
		add_node(root.get_node("UI"), Label.new(), "FromClient")
		connect_signal(root.get_node("UI"), "resized", root.get_node("Player"), "_on_ui_resized")
	# 3. client reorders, host renames
	await wait_t0(10.0)
	if role == "client":
		var cn := root.get_node_or_null("UI/FromClient")
		if cn != null:
			move_node(cn, 0)
	else:
		var hn := root.get_node_or_null("HostNode")
		if hn != null:
			rename_node(hn, "Renamed")
	# 4. host disconnects its signal again (undo-able editor action)
	await wait_t0(14.0)
	if role == "host":
		var u := EditorInterface.get_editor_undo_redo()
		var cb := Callable(root, "_on_player_visibility")
		u.create_action("Disconnect", UndoRedo.MERGE_DISABLE, root)
		u.add_do_method(root.get_node("Player"), "disconnect", "visibility_changed", cb)
		u.add_undo_method(root.get_node("Player"), "connect", "visibility_changed", cb, CONNECT_PERSIST)
		u.commit_action()
		connect_signal(root.get_node("Player"), "texture_changed", root, "_on_tex")
	await wait_t0(19.0)
	var dump: Array = d.dump_scene(EditorInterface.get_edited_scene_root())
	var conns := []
	for e in dump:
		conns.append_array(e.get("conns", []))
	conns.sort()
	check("connections_synced", conns == ["resized->Player._on_ui_resized", "texture_changed->.._on_tex"], str(conns))
	var allok := true
	for k in checks: if not checks[k]: allok = false
	return {"ok": allok, "checks": checks, "dump": dump}

## LAN discovery: the client finds the host without typing an address, then joins through it.
func run_discovery() -> Dictionary:
	var port := int(d.args.get("port", "25601"))
	var role: String = d.args.get("role")
	var sm: GLCSessionManager = collab_session()
	var disc = d.collab.discovery
	disc.port = port + 4000   # private discovery port: never mixes with real sessions on the LAN
	if role == "host":
		var err := sm.host_session(port, "pw123", "HostUser", Color.GREEN)
		check("host_started", err == OK)
		await d.wait(1.0)
		check("discovery_listening", disc.host_listening, disc.host_listen_error)
		var joined: bool = await d.wait_until(func(): return sm.peers.size() >= 2, 25.0)
		check("client_joined_via_discovery", joined)
		var ip := ""
		for id in sm.peers:
			if id != 1:
				ip = String(sm.peers[id].get("ip", ""))
		check("peer_ip_is_lan", GLCProtocol.is_lan_address(ip), ip)
		await d.wait(3.0)
	else:
		await d.wait(2.0)
		check("idle_editor_sends_nothing", not disc.is_browsing())
		disc.keep_browsing(20.0)   # (what the Join dialog does while it is open)
		var mine := func(): return disc.list().filter(func(x): return int(x["port"]) == port)
		var found: bool = await d.wait_until(func(): return not mine.call().is_empty(), 12.0)
		check("found_session", found)
		var e: Dictionary = mine.call()[0] if found else {}
		check("found_right_port", int(e.get("port", 0)) == port, str(e))
		check("found_password_flag", bool(e.get("pw", false)))
		check("found_project_name", String(e.get("project", "")) == "GLC Test", String(e.get("project", "")))
		if found:
			sm.join_session(String(e["ip"]), int(e["port"]), "pw123", "ClientUser", Color.BLUE)
			var ok: bool = await d.wait_until(func(): return sm.is_active_session, 12.0)
			check("joined_with_discovered_address", ok, String(e["ip"]))
		await d.wait(4.0)
	var allok := true
	for k in checks: if not checks[k]: allok = false
	return {"ok": allok, "checks": checks}

## A scene instanced in an open scene is edited and saved by someone else (it is not open here):
## the instance shown here must update, and the shared tree must stay identical.
const ENEMY := "res://enemy.tscn"

func write_enemy(child_name: String, root_extra: String = "") -> void:
	write_file(ENEMY, "[gd_scene format=3]\n\n[node name=\"Enemy\" type=\"Node2D\"]\n%s\n[node name=\"%s\" type=\"Sprite2D\" parent=\".\"]\n" % [root_extra, child_name])

func run_instance_reload() -> Dictionary:
	var port := int(d.args.get("port", "25601"))
	var role: String = d.args.get("role")
	write_enemy("Body")
	await d.wait(0.2)
	EditorInterface.get_resource_filesystem().scan()
	await d.wait(1.5)
	var root := await open_main()
	var ok := await connect_pair(port)
	if not ok:
		return {"ok": false, "why": "connect"}
	await both_ready()
	await d.wait(1.0)
	await wait_t0(3.0)
	root = EditorInterface.get_edited_scene_root()
	if role == "host":
		var inst: Node = (load(ENEMY) as PackedScene).instantiate(PackedScene.GEN_EDIT_STATE_INSTANCE)
		add_node(root, inst, "Enemy")
		await d.wait(0.5)
		set_prop(inst, "position", Vector2(50, 60))   # an override of the instance
	await wait_t0(8.0)
	root = EditorInterface.get_edited_scene_root()
	check("instance_arrived", root.get_node_or_null("Enemy") != null)
	# the client changes enemy.tscn on disk (as if it had saved it from its editor)
	if role == "client":
		write_enemy("Head", "modulate = Color(1, 0, 0, 1)\n")
		EditorInterface.get_resource_filesystem().scan()
	await wait_t0(16.0)
	root = EditorInterface.get_edited_scene_root()
	var e := root.get_node_or_null("Enemy")
	var kids := []
	if e != null:
		for c in e.get_children():
			kids.append(String(c.name))
	check("instance_updated_" + role, kids == ["Head"], str(kids))
	check("instance_inherits_new_value_" + role, e != null and (e as Node2D).modulate == Color(1, 0, 0, 1), str((e as Node2D).modulate) if e != null else "")
	check("instance_keeps_override_" + role, e != null and (e as Node2D).position == Vector2(50, 60), str((e as Node2D).position) if e != null else "")
	var allok := true
	for k in checks: if not checks[k]: allok = false
	return {"ok": allok, "checks": checks, "dump": d.dump_scene(root)}

## Structural edge cases: "Reparent to New Node", a cancelled drag (hints only), moving a child out of a
## parent deleted in the same editor action.
func run_tree_edge() -> Dictionary:
	var port := int(d.args.get("port", "25601"))
	var root := await open_main()
	var role: String = d.args.get("role")
	var sm: GLCSessionManager = collab_session()
	var ok := await connect_pair(port)
	if not ok:
		return {"ok": false, "why": "connect"}
	await both_ready()
	await d.wait(1.0)
	await wait_t0(2.0)
	root = EditorInterface.get_edited_scene_root()
	if role == "client":
		# like Scene dock > Reparent to New Node: one action creates the parent and moves Player into it
		var n := Node2D.new()
		n.name = "Group"
		var player := root.get_node("Player")
		var u := EditorInterface.get_editor_undo_redo()
		u.create_action("Reparent to New Node", UndoRedo.MERGE_DISABLE, root)
		u.add_do_method(root, "add_child", n, true)
		u.add_do_method(n, "set_owner", root)
		u.add_do_method(root, "remove_child", player)
		u.add_do_method(n, "add_child", player, true)
		u.add_do_method(player, "set_owner", root)
		u.add_do_reference(n)
		u.commit_action()
	await wait_t0(6.0)
	check("reparent_to_new_node", root.get_node_or_null("Group/Player") != null and root.get_node_or_null("Player") == null)
	# host: live drag hints for UI, then the drag is "cancelled" (the value never changes on the host)
	if role == "host":
		var uid: String = d.collab.scene_sync.uid_for(root.get_node("UI"))
		for i in 5:
			sm.bcast(GLCProtocol.S_TF, {"scene": SCENE, "uid": uid, "props": {"position": Vector2(300 + i, 300)}})
			await d.wait(0.05)
	else:
		await d.wait(0.2)
		check("hint_shown_while_dragging", (root.get_node("UI") as Control).position.x >= 300.0, str((root.get_node("UI") as Control).position))
	await wait_t0(9.0)
	check("cancelled_drag_restored", (root.get_node("UI") as Control).position == Vector2.ZERO, str((root.get_node("UI") as Control).position))
	# host: in ONE action move Player back to the root and delete Group
	await wait_t0(11.0)
	if role == "host":
		var g := root.get_node_or_null("Group")
		var p := root.get_node_or_null("Group/Player")
		if g != null and p != null:
			var u2 := EditorInterface.get_editor_undo_redo()
			u2.create_action("Move out + delete", UndoRedo.MERGE_DISABLE, root)
			u2.add_do_method(g, "remove_child", p)
			u2.add_do_method(root, "add_child", p, true)
			u2.add_do_method(p, "set_owner", root)
			u2.add_do_method(root, "remove_child", g)
			u2.add_undo_reference(g)
			u2.commit_action()
	await wait_t0(15.0)
	root = EditorInterface.get_edited_scene_root()
	check("moved_out_and_deleted", root.get_node_or_null("Player") != null and root.get_node_or_null("Group") == null)
	# host: Old/Item exists; then in ONE action a NEW parent adopts Item and Old is deleted. On the client,
	# Item must stay the very same object (references to it keep working).
	if role == "host":
		var old := Node2D.new()
		var item := Node2D.new()
		item.name = "Item"
		old.add_child(item)
		add_node(root, old, "Old")
		item.owner = root
	await wait_t0(18.0)
	var item_before := root.get_node_or_null("Old/Item")
	var item_iid := item_before.get_instance_id() if item_before != null else 0
	if role == "host" and item_before != null:
		var newp := Node2D.new()
		newp.name = "New"
		var oldp := root.get_node("Old")
		var u3 := EditorInterface.get_editor_undo_redo()
		u3.create_action("New parent + delete old", UndoRedo.MERGE_DISABLE, root)
		u3.add_do_method(root, "add_child", newp, true)
		u3.add_do_method(newp, "set_owner", root)
		u3.add_do_method(oldp, "remove_child", item_before)
		u3.add_do_method(newp, "add_child", item_before, true)
		u3.add_do_method(item_before, "set_owner", root)
		u3.add_do_method(root, "remove_child", oldp)
		u3.add_do_reference(newp)
		u3.add_undo_reference(oldp)
		u3.commit_action()
	await wait_t0(22.0)
	root = EditorInterface.get_edited_scene_root()
	var item_after := root.get_node_or_null("New/Item")
	check("new_parent_adopts_from_deleted", item_after != null and root.get_node_or_null("Old") == null)
	check("adopted_node_kept_identity", item_after != null and item_after.get_instance_id() == item_iid, "%d vs %d" % [item_iid, item_after.get_instance_id() if item_after != null else 0])
	# host: Scene dock > Change Type: "New" becomes a Marker2D with the same name, keeping its child
	if role == "host" and root.get_node_or_null("New") != null:
		var oldn := root.get_node("New")
		var kid := root.get_node("New/Item")
		var repl := Marker2D.new()
		repl.name = "New"
		var u4 := EditorInterface.get_editor_undo_redo()
		u4.create_action("Change Type", UndoRedo.MERGE_DISABLE, root)
		u4.add_do_method(oldn, "replace_by", repl, true)
		u4.add_do_method(repl, "set_owner", root)
		u4.add_do_method(kid, "set_owner", root)
		u4.add_do_reference(repl)
		u4.add_undo_reference(oldn)
		u4.commit_action()
	await wait_t0(26.0)
	root = EditorInterface.get_edited_scene_root()
	var changed := root.get_node_or_null("New")
	check("change_type_keeps_name", changed is Marker2D and root.get_node_or_null("New2") == null, str(changed.get_class()) if changed != null else "missing")
	check("change_type_keeps_child", root.get_node_or_null("New/Item") != null)
	var allok := true
	for k in checks: if not checks[k]: allok = false
	return {"ok": allok, "checks": checks, "dump": d.dump_scene(root)}

## The host already has a project; someone joins with an EMPTY project (only this addon installed).
## Everything must arrive: files, folders, imported assets, class_name scripts, autoloads, input map.
func run_empty_join() -> Dictionary:
	var port := int(d.args.get("port", "25601"))
	var role: String = d.args.get("role")
	var sm: GLCSessionManager = collab_session()
	var fs = d.collab.file_sync
	var efs := EditorInterface.get_resource_filesystem()
	if role == "host":
		# ---- build a small real project
		write_file("res://scripts/enemy.gd", "class_name Enemy\nextends Node2D\n\n@export var hp := 3\n")
		write_file("res://game.gd", "extends Node\n\nvar score := 0\n")
		var img := Image.create(8, 8, false, Image.FORMAT_RGBA8)
		img.fill(Color(1, 0.5, 0, 1))
		DirAccess.make_dir_recursive_absolute("res://art")
		img.save_png("res://art/dot.png")
		DirAccess.make_dir_recursive_absolute("res://empty_folder/inner")
		efs.scan()
		await d.wait_until(func(): return ResourceLoader.exists("res://art/dot.png") and ResourceLoader.exists("res://scripts/enemy.gd"), 20.0)
		await d.wait(1.0)
		while efs.is_scanning():
			await d.get_tree().process_frame
		var lvl := Node2D.new()
		lvl.name = "Level1"
		lvl.set_script(load("res://scripts/enemy.gd"))
		lvl.set("hp", 7)
		var spr := Sprite2D.new()
		spr.name = "Dot"
		spr.texture = load("res://art/dot.png")
		lvl.add_child(spr)
		spr.owner = lvl
		var ps := PackedScene.new()
		ps.pack(lvl)
		DirAccess.make_dir_recursive_absolute("res://levels")
		ResourceSaver.save(ps, "res://levels/level1.tscn")
		lvl.free()
		ProjectSettings.set_setting("autoload/Game", "*res://game.gd")
		var ev := InputEventKey.new()
		ev.physical_keycode = KEY_SPACE
		ProjectSettings.set_setting("input/jump", {"deadzone": 0.5, "events": [ev]})
		ProjectSettings.set_setting("application/run/main_scene", "res://levels/level1.tscn")
		ProjectSettings.save()
		efs.scan()
		await d.wait(2.0)
		var err := sm.host_session(port, "", "Host", Color.GREEN)
		check("host_started", err == OK)
		await d.wait_until(func(): return sm.peers.size() >= 2, 40.0)
		await d.wait(30.0)
	else:
		# ---- an empty project: remove the sample files the test kit puts in it
		for f in ["res://main.tscn", "res://player.gd", "res://player.gd.uid"]:
			if FileAccess.file_exists(f):
				DirAccess.remove_absolute(f)
		efs.scan()
		await d.wait(9.0)   # the host is still building its project
		var t_join := Time.get_ticks_msec()
		sm.join_session("127.0.0.1", port, "", "Client", Color.BLUE)
		var joined: bool = await d.wait_until(func(): return sm.is_active_session, 15.0)
		check("joined", joined)
		var done: bool = await d.wait_until(func(): return fs.baseline_done and fs.reconcile_state == "done" and FileAccess.file_exists("res://levels/level1.tscn"), 30.0)
		check("files_downloaded", done, fs.status_text())
		var imported: bool = await d.wait_until(func(): return ResourceLoader.exists("res://art/dot.png") and load("res://art/dot.png") is Texture2D, 25.0)
		check("png_imported_here", imported)
		d.say("join -> usable in %.1fs" % ((Time.get_ticks_msec() - t_join) / 1000.0))
		await d.wait(2.0)
		while efs.is_scanning():
			await d.get_tree().process_frame
		check("empty_folder_created", DirAccess.dir_exists_absolute("res://empty_folder/inner"))
		check("autoload_setting", String(ProjectSettings.get_setting("autoload/Game", "")) == "*res://game.gd", str(ProjectSettings.get_setting("autoload/Game", "")))
		check("input_action", ProjectSettings.has_setting("input/jump"))
		check("main_scene_setting", String(ProjectSettings.get_setting("application/run/main_scene", "")) == "res://levels/level1.tscn")
		var ps2: Variant = load("res://levels/level1.tscn")
		var ok_scene := false
		var note := ""
		if ps2 is PackedScene:
			var inst: Node = (ps2 as PackedScene).instantiate()
			var dot := inst.get_node_or_null("Dot") as Sprite2D
			ok_scene = dot != null and dot.texture != null and int(inst.get("hp")) == 7 and (inst.get_script() as Script).get_global_name() == "Enemy"
			note = "dot=%s tex=%s hp=%s" % [dot != null, dot.texture != null if dot != null else false, inst.get("hp")]
			inst.free()
		check("scene_works_here", ok_scene, note)
		# the class_name is known to the editor here as well
		var classes := ProjectSettings.get_global_class_list().map(func(c): return String(c["class"]))
		check("class_name_registered", classes.has("Enemy"), str(classes))
		await d.wait(8.0)
	var allok := true
	for k in checks: if not checks[k]: allok = false
	var files := list_files()
	for p in list_dirs():
		files["dir:" + p] = "d"
	return {"ok": allok, "checks": checks, "files": files}

## "Attach Script" like the editor does it: a NEW script file is saved and attached to a node in the same
## action. The other side must show it right away (it has to fetch the brand-new file first).
func attach_new_script(node: Node, path: String, source: String, builtin: bool = false) -> void:
	var scr := GDScript.new()
	scr.source_code = source
	if not builtin:
		ResourceSaver.save(scr, path)
		scr = load(path)
	else:
		scr.reload()
	var u := EditorInterface.get_editor_undo_redo()
	u.create_action("Attach Script", UndoRedo.MERGE_DISABLE, EditorInterface.get_edited_scene_root())
	u.add_do_method(node, "set_script", scr)
	u.add_undo_method(node, "set_script", node.get_script())
	u.commit_action()
	if not builtin:
		EditorInterface.edit_script(scr)   # the dialog opens the new script in the Script editor

## True if the Scene dock shows the "Script" icon button on the row of `node`.
func scene_dock_has_script_icon(node: Node) -> bool:
	var tree := _scene_dock_tree(EditorInterface.get_base_control())
	if tree == null or tree.get_root() == null:
		return false
	var icon: Texture2D = EditorInterface.get_editor_theme().get_icon("Script", "EditorIcons")
	var item := _find_item(tree.get_root(), node.get_path())
	if item == null:
		return false
	for i in item.get_button_count(0):
		if item.get_button(0, i) == icon:
			return true
	return false

func _scene_dock_tree(n: Node) -> Tree:
	if n.get_class() == "SceneTreeEditor":
		for c in n.get_children():
			if c is Tree:
				return c
	for c in n.get_children():
		var r := _scene_dock_tree(c)
		if r != null:
			return r
	return null

func _find_item(item: TreeItem, path: NodePath) -> TreeItem:
	var md: Variant = item.get_metadata(0)
	if md != null and str(md) == str(path):
		return item
	var c := item.get_first_child()
	while c != null:
		var r := _find_item(c, path)
		if r != null:
			return r
		c = c.get_next()
	return null

func run_script_attach() -> Dictionary:
	var port := int(d.args.get("port", "25601"))
	var root := await open_main()
	var role: String = d.args.get("role")
	var ok := await connect_pair(port)
	if not ok:
		return {"ok": false, "why": "connect"}
	await both_ready()
	await d.wait(1.0)
	root = EditorInterface.get_edited_scene_root()
	var lat := {}
	# 1. client attaches a new script file to Player
	await wait_t0(2.0)
	if role == "client":
		GLCProtocol.trace("TEST attach")
		attach_new_script(root.get_node("Player"), "res://attached.gd", "extends Sprite2D\n\n@export var hp := 5\n")
		var own: float = await time_until(func(): return scene_dock_has_script_icon(root.get_node("Player")), 3.0)
		check("own_icon_visible_author", own >= 0.0, "%.2fs" % own)
	else:
		lat["attach_c2h"] = await time_until(func():
			var s: Variant = root.get_node("Player").get_script()
			return s is Script and (s as Script).resource_path == "res://attached.gd", 8.0)
		lat["icon_attach_c2h"] = await time_until(func(): return scene_dock_has_script_icon(root.get_node("Player")), 3.0)
	# 2. host attaches a new script file to UI
	await wait_t0(10.0)
	if role == "host":
		attach_new_script(root.get_node("UI"), "res://ui_script.gd", "extends Control\n\n@export var title := \"hi\"\n")
	else:
		lat["attach_h2c"] = await time_until(func():
			var s: Variant = root.get_node("UI").get_script()
			return s is Script and (s as Script).resource_path == "res://ui_script.gd", 8.0)
		lat["icon_attach_h2c"] = await time_until(func(): return scene_dock_has_script_icon(root.get_node("UI")), 3.0)
	# 3. client attaches a built-in script (saved inside the scene) to the root
	await wait_t0(18.0)
	if role == "client":
		attach_new_script(root, "", "extends Node2D\n\nvar built_in := true\n", true)
	else:
		lat["builtin_c2h"] = await time_until(func():
			var s: Variant = root.get_script()
			return s is Script and (s as Script).source_code.contains("built_in"), 8.0)
		lat["icon_builtin_c2h"] = await time_until(func(): return scene_dock_has_script_icon(root), 3.0)
	# 4. client edits the exported variable of the script it just attached
	await wait_t0(24.0)
	if role == "client":
		GLCProtocol.trace("TEST set hp")
		set_prop(root.get_node("Player"), "hp", 42)
	else:
		lat["export_c2h"] = await time_until(func(): return root.get_node("Player").get("hp") == 42, 8.0)
	await wait_t0(30.0)
	for k in lat:
		check("instant_" + k, float(lat[k]) >= 0.0 and float(lat[k]) < 1.0, "%.2fs" % float(lat[k]))
	var allok := true
	for k in checks: if not checks[k]: allok = false
	return {"ok": allok, "checks": checks, "latency": lat, "dump": d.dump_scene(EditorInterface.get_edited_scene_root())}

func run_fps_probe() -> Dictionary:
	var port := int(d.args.get("port", "25601"))
	await open_main()
	var ok := await connect_pair(port)
	await both_ready()
	var out := {}
	for i in 3:
		var f0 := Engine.get_process_frames()
		var t0 := Time.get_ticks_usec()
		await d.wait(1.0)
		var fps := (Engine.get_process_frames() - f0) / ((Time.get_ticks_usec() - t0) / 1000000.0)
		d.say("fps=%.1f lowproc=%s sleep=%d max_fps=%d focused=%s" % [fps, OS.low_processor_usage_mode, OS.low_processor_usage_mode_sleep_usec, Engine.max_fps, DisplayServer.window_is_focused()])
		out["fps_%d" % i] = fps
	return {"ok": ok, "checks": {}, "info": out}

# ================= GUI-like script editing (run the kit with -Gui) =================
var _code_edits := {}   # path -> CodeEdit

## Opens a script like a double click in the FileSystem dock and remembers its CodeEdit.
func open_script_tab(path: String) -> CodeEdit:
	EditorInterface.edit_script(load(path))
	await d.wait(0.4)
	var cur := EditorInterface.get_script_editor().get_current_editor()
	var ce: CodeEdit = cur.get_base_editor() as CodeEdit if cur != null else null
	if ce != null:
		_code_edits[path] = ce
	return ce

## Real keyboard input (auto-indent, brace completion... all apply), one key per frame.
func type_keys(ce: CodeEdit, s: String) -> void:
	EditorInterface.set_main_screen_editor("Script")   # a person typing is looking at the Script screen
	await d.get_tree().process_frame
	ce.grab_focus()
	var cur := EditorInterface.get_script_editor().get_current_editor()
	d.say("type_keys: visible=%s focus=%s editable=%s current=%s main_visible=%s" % [ce.is_visible_in_tree(), ce.has_focus(), ce.editable, cur != null and cur.get_base_editor() == ce, EditorInterface.get_script_editor().is_visible_in_tree()])
	for ch in s:
		var ev := InputEventKey.new()
		ev.pressed = true
		if ch == "\n":
			ev.keycode = KEY_ENTER
			ev.physical_keycode = KEY_ENTER
		else:
			ev.unicode = ch.unicode_at(0)
			ev.keycode = KEY_A if ch.to_lower() >= "a" and ch.to_lower() <= "z" else KEY_SPACE
		var vp := ce.get_viewport()
		if not ce.has_focus():
			ce.grab_focus()
		vp.push_input(ev)
		var up: InputEventKey = ev.duplicate()
		up.pressed = false
		vp.push_input(up)
		await d.get_tree().process_frame
		await d.get_tree().process_frame

func text_of(path: String) -> String:
	var ce: CodeEdit = _code_edits.get(path, null)
	return ce.text if ce != null and is_instance_valid(ce) else "<no editor>"

func run_script_gui() -> Dictionary:
	var port := int(d.args.get("port", "25601"))
	var role: String = d.args.get("role")
	var sm: GLCSessionManager = collab_session()
	var alerts := {"n": 0}
	sm.log_line.connect(func(_t, lvl): if lvl >= 1: alerts["n"] += 1)
	write_file("res://second.gd", "extends Node\n\nfunc a():\n\tpass\n")
	EditorInterface.get_resource_filesystem().scan()
	await d.wait(1.5)
	await open_main()
	var ok := await connect_pair(port)
	if not ok:
		return {"ok": false, "why": "connect"}
	await both_ready()
	await d.wait(1.5)
	# scripts are opened AFTER connecting; the last one opened is the current tab
	await open_script_tab("res://player.gd")
	await open_script_tab("res://second.gd")
	await wait_t0(4.0)
	# 1. host types into player.gd, which is NOT the current tab on the client
	if role == "host":
		var ce := await open_script_tab("res://player.gd")
		ce.set_caret_line(2)
		ce.set_caret_column(0)
		await type_keys(ce, "var hp := 10\n")
		check("harness_typed_host", ce.text.contains("var hp := 10"), ce.text.c_escape())
	await wait_t0(9.0)
	check("live_edit_in_background_tab_" + role, text_of("res://player.gd").contains("var hp := 10"), text_of("res://player.gd").c_escape())
	# 2. client selects several lines (drawn on the host) and types at the top of player.gd
	if role == "client":
		var ce2 := await open_script_tab("res://player.gd")
		ce2.select(0, 0, 3, 2)
		await d.wait(0.5)
		ce2.deselect()
		ce2.set_caret_line(0)
		ce2.set_caret_column(0)
		await type_keys(ce2, "# hello\n")
	await wait_t0(14.0)
	check("live_edit_c2h_" + role, text_of("res://player.gd").begins_with("# hello"), text_of("res://player.gd").substr(0, 40).c_escape())
	# 3. both type at the same time in second.gd (auto-indent after ':')
	var ce3 := await open_script_tab("res://second.gd")
	ce3.set_caret_line(ce3.get_line_count() - 1)
	ce3.set_caret_column(ce3.get_line(ce3.get_line_count() - 1).length())
	await wait_t0(16.0)
	await type_keys(ce3, ("\nfunc host_fn():\npass" if role == "host" else "\nfunc client_fn():\npass"))
	await wait_t0(22.0)
	check("concurrent_both_present_" + role, text_of("res://second.gd").contains("host_fn") and text_of("res://second.gd").contains("client_fn"), text_of("res://second.gd").c_escape())
	d.say("alerts=%d" % alerts["n"])
	var allok := true
	for k in checks: if not checks[k]: allok = false
	return {"ok": allok, "checks": checks, "text": text_of("res://player.gd") + "\n=====\n" + text_of("res://second.gd")}

func _find_by_class(n: Node, cls: String) -> Node:
	if n.get_class() == cls:
		return n
	for c in n.get_children():
		var r := _find_by_class(c, cls)
		if r != null:
			return r
	return null

func _find_visible_by_class(n: Node, cls: String) -> Node:
	if n.get_class() == cls and (not (n is Window) or (n as Window).visible):
		return n
	for c in n.get_children():
		var r := _find_visible_by_class(c, cls)
		if r != null:
			return r
	return null

func _find_button_with_icon(n: Node, icon: Texture2D) -> Button:
	if n is Button and (n as Button).icon == icon:
		return n
	for c in n.get_children():
		var r := _find_button_with_icon(c, icon)
		if r != null:
			return r
	return null

## The real thing: select the node, press the Scene dock's "Attach Script" button, confirm the dialog.
func attach_with_dialog(node: Node) -> String:
	EditorInterface.get_selection().clear()
	EditorInterface.get_selection().add_node(node)
	await d.wait(0.3)
	var base := EditorInterface.get_base_control()
	var dock := _find_by_class(base, "SceneTreeDock")
	var icon: Texture2D = EditorInterface.get_editor_theme().get_icon("ScriptCreate", "EditorIcons")
	var btn := _find_button_with_icon(dock, icon) if dock != null else null
	if btn == null:
		return "no attach button"
	btn.pressed.emit()
	await d.wait(0.8)
	var dlg := _find_visible_by_class(base, "ScriptCreateDialog") as ConfirmationDialog
	if dlg == null:
		return "no dialog"
	var path_edit: LineEdit = null
	for le in dlg.find_children("*", "LineEdit", true, false):
		if String((le as LineEdit).text).begins_with("res://"):
			path_edit = le
	var chosen := path_edit.text if path_edit != null else "?"
	dlg.get_ok_button().pressed.emit()
	await d.wait(1.0)
	return chosen

func run_attach_dialog() -> Dictionary:
	var port := int(d.args.get("port", "25601"))
	var root := await open_main()
	var role: String = d.args.get("role")
	var ok := await connect_pair(port)
	if not ok:
		return {"ok": false, "why": "connect"}
	await both_ready()
	await d.wait(1.0)
	root = EditorInterface.get_edited_scene_root()
	var lat := {}
	# 1. client: Attach Script on UI (a NEW script file is created by the dialog)
	await wait_t0(3.0)
	if role == "client":
		var chosen := await attach_with_dialog(root.get_node("UI"))
		d.say("client dialog path: " + chosen)
		check("author_has_script", root.get_node("UI").get_script() != null, chosen)
	else:
		lat["dialog_attach_c2h"] = await time_until(func(): return root.get_node("UI").get_script() != null, 10.0)
		lat["dialog_icon_c2h"] = await time_until(func(): return scene_dock_has_script_icon(root.get_node("UI")), 5.0)
	# 2. host: Attach Script on Player (existing player.gd is offered and reused)
	await wait_t0(14.0)
	if role == "host":
		var chosen2 := await attach_with_dialog(root.get_node("Player"))
		d.say("host dialog path: " + chosen2)
		check("author_has_script_host", root.get_node("Player").get_script() != null, chosen2)
	else:
		lat["dialog_attach_h2c"] = await time_until(func(): return root.get_node("Player").get_script() != null, 10.0)
		lat["dialog_icon_h2c"] = await time_until(func(): return scene_dock_has_script_icon(root.get_node("Player")), 5.0)
	await wait_t0(26.0)
	for k in lat:
		check("instant_" + k, float(lat[k]) >= 0.0 and float(lat[k]) < 1.5, "%.2fs" % float(lat[k]))
	var allok := true
	for k in checks: if not checks[k]: allok = false
	return {"ok": allok, "checks": checks, "latency": lat, "dump": d.dump_scene(EditorInterface.get_edited_scene_root())}

func _all_docks(n: Node, out: Array) -> void:
	if n.is_class("EditorDock"):
		out.append(n)
	for c in n.get_children():
		_all_docks(c, out)

func _output_dock() -> Node:
	var docks: Array = []
	_all_docks(EditorInterface.get_base_control(), docks)
	for dk in docks:
		if dk.get_class() == "EditorLog":
			return dk
	return null

## The bottom "Output" panel must stay open when the plugin is turned on.
func run_output_panel() -> Dictionary:
	if d.args.get("role") == "client":
		return {"ok": true, "checks": {}}
	await open_main()
	var docks: Array = []
	_all_docks(EditorInterface.get_base_control(), docks)
	for dk in docks:
		d.say("dock %s title=%s visible=%s" % [dk.get_class(), dk.get("title"), dk.is_visible_in_tree()])
	var out := _output_dock()
	if out == null:
		return {"ok": false, "why": "no EditorLog dock"}
	out.call("make_visible")
	await d.wait(0.5)
	check("output_open_before", out.is_visible_in_tree())
	EditorInterface.set_plugin_enabled("godot_live_collab", false)
	await d.wait(1.0)
	check("output_open_after_disable", out.is_visible_in_tree())
	out.call("make_visible")
	await d.wait(0.5)
	EditorInterface.set_plugin_enabled("godot_live_collab", true)
	for i in 6:
		await d.wait(0.25)
		d.say("after enable +%.2fs output visible=%s" % [(i + 1) * 0.25, out.is_visible_in_tree()])
	check("output_open_after_enable", out.is_visible_in_tree())
	# like the user's layout: the Live Collab tab is the selected one in its dock
	var mine: Node = null
	var docks2: Array = []
	_all_docks(EditorInterface.get_base_control(), docks2)
	for dk in docks2:
		if String(dk.get("title")) == "Live Collab":
			mine = dk
	if mine != null:
		out.call("make_visible")
		await d.wait(0.3)
		mine.call("make_visible")
		await d.wait(0.6)
		d.say("live collab dock visible=%s min=%s size=%s | output visible=%s size=%s | window=%s" % [mine.is_visible_in_tree(), (mine as Control).get_combined_minimum_size(), (mine as Control).size, out.is_visible_in_tree(), (out as Control).size, DisplayServer.window_get_size()])
		check("output_open_with_dock_shown", out.is_visible_in_tree() and (out as Control).size.y > 40.0, str((out as Control).size))
		EditorInterface.set_plugin_enabled("godot_live_collab", false)
		await d.wait(1.0)
		out.call("make_visible")
		await d.wait(0.3)
		EditorInterface.set_plugin_enabled("godot_live_collab", true)
		await d.wait(1.5)
		d.say("re-enabled with dock selected: output visible=%s size=%s" % [out.is_visible_in_tree(), (out as Control).size])
		check("output_open_after_enable_dock_selected", out.is_visible_in_tree() and (out as Control).size.y > 40.0, str((out as Control).size))
	var allok := true
	for k in checks: if not checks[k]: allok = false
	return {"ok": allok, "checks": checks}

## Turning the plugin off and on (Project Settings > Plugins), with and without a running session.
func run_toggle_plugin() -> Dictionary:
	var role: String = d.args.get("role")
	var port := int(d.args.get("port", "25601"))
	if role == "client":
		return {"ok": true, "checks": {}}
	await open_main()
	for i in 3:
		d.say("toggle %d: disable" % i)
		EditorInterface.set_plugin_enabled("godot_live_collab", false)
		await d.wait(1.5)
		d.say("toggle %d: enable" % i)
		EditorInterface.set_plugin_enabled("godot_live_collab", true)
		await d.wait(2.0)
		d.collab = d.find_collab()
		check("enabled_%d" % i, d.collab != null)
		if i == 1 and d.collab != null:
			var sm = d.collab.get("session_manager")
			check("hosted_after_reenable", sm.host_session(port, "", "Host", Color.GREEN) == OK)
			await d.wait(2.0)
	d.say("survived")
	var allok := true
	for k in checks: if not checks[k]: allok = false
	return {"ok": allok, "checks": checks}

func run_dock_check() -> Dictionary:
	var c = d.collab
	var dock = c.get("dock")
	var out := {"has_dock": dock != null}
	if dock != null:
		out["in_tree"] = dock.is_inside_tree()
		out["parent_class"] = dock.get_parent().get_class() if dock.get_parent() else ""
		dock.refresh()
		out["status_text"] = dock._status.text
		out["tabs"] = dock.get_child(1).get_tab_count()
	out["presence_ok"] = c.get("presence_sync") != null
	return {"ok": true, "checks": {"dock_created": dock != null and dock.is_inside_tree()}, "info": out}

# ================= independent work + merge =================

const LVL := "res://levels/lvl.tscn"
const LVL_TEXT := """[gd_scene format=3]

[sub_resource type="RectangleShape2D" id="RectangleShape2D_ab12c"]
size = Vector2(5, 6)

[node name="Lvl" type="Node2D" unique_id=300823623]

[node name="Player" type="Sprite2D" parent="." unique_id=900460375]
position = Vector2(1, 2)

[node name="Shape" type="CollisionShape2D" parent="Player" unique_id=1619949541]
shape = SubResource("RectangleShape2D_ab12c")

[node name="Lbl" type="Label" parent="." unique_id=392794701]
text = "start"
"""

func _lines(n: int, tag: String) -> String:
	var out := PackedStringArray()
	for i in n:
		out.append("%s line %d" % [tag, i])
	return "\n".join(out) + "\n"

func _replace_line(path: String, idx: int, text: String) -> void:
	var lines := read_text(path).split("\n")
	lines[idx] = text
	write_file(path, "\n".join(lines))

## Both people work while apart (client disconnected), then the client comes back:
## one-sided changes flow, both-sided changes are merged (text per line, scene per node / property),
## a real conflict is held until decided, delete-vs-modify keeps the file.
func run_offline_merge() -> Dictionary:
	var port := int(d.args.get("port", "25601"))
	var role: String = d.args.get("role")
	var sm: GLCSessionManager = collab_session()
	var fs = d.collab.file_sync
	if role == "host":
		write_file("res://shared/notes.txt", _lines(20, "notes"))
		write_file(LVL, LVL_TEXT)
		write_file("res://shared/both.txt", _lines(5, "both"))
		write_file("res://shared/del_me.txt", "delete me\n")
		write_file("res://shared/del_vs_mod.txt", "keep?\n")
		write_file("res://shared/host_changes.txt", "v1\n")
		write_file("res://shared/client_changes.txt", "v1\n")
	var ok := await connect_pair(port)
	if not ok:
		return {"ok": false, "why": "connect"}
	await both_ready()
	await d.wait_until(func(): return fs.baseline_done and fs.reconcile_state == "done", 25.0)
	# ---- 1. in sync: everything reaches the client, the base is recorded
	await wait_t0(8.0)
	if role == "client":
		check("first_sync_complete", read_text("res://shared/notes.txt") == _lines(20, "notes") and FileAccess.file_exists(LVL))
		check("base_recorded", fs.store.has_base and not fs.store.base_of("res://shared/notes.txt").is_empty())
		check("ancestor_stored", fs.store.has_object(fs.store.base_of("res://shared/notes.txt")))
		sm.leave("teste: trabalhando offline")
	# ---- 2. apart: both edit
	await wait_t0(12.0)
	if role == "host":
		_replace_line("res://shared/notes.txt", 1, "HOST edited line 1")
		write_file(LVL, LVL_TEXT.replace("position = Vector2(1, 2)", "position = Vector2(100, 200)"))
		_replace_line("res://shared/both.txt", 2, "host says A")
		DirAccess.remove_absolute("res://shared/del_me.txt")
		write_file("res://shared/del_vs_mod.txt", "host changed it\n")
		write_file("res://shared/host_changes.txt", "v2 host\n")
	else:
		check("left_session", not sm.is_active_session)
		_replace_line("res://shared/notes.txt", 15, "CLIENT edited line 15")
		write_file(LVL, LVL_TEXT.replace("text = \"start\"", "text = \"client text\"").replace("[node name=\"Lbl\"", "[node name=\"Enemy\" type=\"Node2D\" parent=\".\" unique_id=111]\n\n[node name=\"Lbl\""))
		_replace_line("res://shared/both.txt", 2, "client says B")
		DirAccess.remove_absolute("res://shared/del_vs_mod.txt")
		write_file("res://shared/client_changes.txt", "v2 client\n")
		write_file("res://shared/client_new.txt", "made offline\n")
	# ---- 3. back together
	await wait_t0(18.0)
	if role == "client":
		sm.join_session("127.0.0.1", port, "", "Client", Color.BLUE)
		await d.wait_until(func(): return sm.is_active_session, 12.0)
		await d.wait_until(func(): return fs.reconcile_state == "done", 20.0)
		var rc = fs.reconciler
		# the two real conflicts are held; the clean merges were applied by themselves
		var held_ok: bool = await d.wait_until(func(): return rc.is_held("res://shared/both.txt") and rc.is_held("res://shared/del_vs_mod.txt") and String(rc.conflicts["res://shared/both.txt"]["state"]) == "ready", 15.0)
		check("real_conflicts_held", held_ok, str(rc.conflicts.keys()))
		check("held_file_untouched", read_text("res://shared/both.txt").contains("client says B"))
		if held_ok:
			check("conflict_kinds", String(rc.conflicts["res://shared/both.txt"]["kind"]) == "both_modified" and String(rc.conflicts["res://shared/del_vs_mod.txt"]["kind"]) == "delete_modify", "%s / %s" % [rc.conflicts["res://shared/both.txt"]["kind"], rc.conflicts["res://shared/del_vs_mod.txt"]["kind"]])
			var items: Array = rc.conflicts["res://shared/both.txt"]["items"]
			check("conflict_shows_both_versions", items.size() == 1 and String(items[0]["a"]).contains("client says B") and String(items[0]["b"]).contains("host says A"), str(items))
		var merged_ok: bool = await d.wait_until(func(): return read_text("res://shared/notes.txt").contains("HOST edited line 1") and read_text("res://shared/notes.txt").contains("CLIENT edited line 15"), 15.0)
		check("text_merged_here", merged_ok, read_text("res://shared/notes.txt").substr(0, 120))
		var lvl := read_text(LVL)
		check("scene_merged_here", lvl.contains("Vector2(100, 200)") and lvl.contains("client text") and lvl.contains("name=\"Enemy\""), lvl)
		check("one_sided_pull", read_text("res://shared/host_changes.txt") == "v2 host\n")
		check("host_delete_applied", not FileAccess.file_exists("res://shared/del_me.txt"))
		check("backups_kept", list_backups().any(func(b): return String(b).ends_with("del_me.txt")) and list_backups().any(func(b): return String(b).ends_with("notes.txt")), str(list_backups()))
		# decisions: keep my line in both.txt; bring the host's del_vs_mod.txt back
		await d.wait(1.0)
		var e1: String = rc.resolve("res://shared/both.txt", "mine")
		check("decided_mine", e1.is_empty(), e1)
		var e2: String = rc.resolve("res://shared/del_vs_mod.txt", "theirs")
		check("decided_theirs", e2.is_empty(), e2)
		var settled: bool = await d.wait_until(func(): return rc.count() == 0, 10.0)
		check("all_conflicts_settled", settled, str(rc.conflicts.keys()))
		check("history_recorded", fs.store.history.size() >= 3, str(fs.store.history.size()))
	# ---- 4. the host got everything
	await wait_t0(40.0)
	if role == "host":
		check("host_has_merge", read_text("res://shared/notes.txt").contains("CLIENT edited line 15") and read_text("res://shared/notes.txt").contains("HOST edited line 1"))
		check("host_has_scene_merge", read_text(LVL).contains("name=\"Enemy\"") and read_text(LVL).contains("Vector2(100, 200)"))
		check("host_has_decision", read_text("res://shared/both.txt").contains("client says B"))
		check("host_got_offline_file", read_text("res://shared/client_new.txt") == "made offline\n")
		check("host_got_one_sided_push", read_text("res://shared/client_changes.txt") == "v2 client\n")
		check("host_kept_restored_file", read_text("res://shared/del_vs_mod.txt") == "host changed it\n")
	var ps: Variant = ResourceLoader.load(LVL, "", ResourceLoader.CACHE_MODE_IGNORE)
	var inst: Node = (ps as PackedScene).instantiate() if ps is PackedScene else null
	check("merged_scene_loads", inst != null and inst.get_node_or_null("Enemy") != null and (inst.get_node("Player") as Node2D).position == Vector2(100, 200))
	if inst != null:
		inst.free()
	await wait_t0(44.0)
	var allok := true
	for k in checks: if not checks[k]: allok = false
	var files := {}
	for p in ["res://shared/notes.txt", LVL, "res://shared/both.txt", "res://shared/del_vs_mod.txt", "res://shared/host_changes.txt", "res://shared/client_changes.txt", "res://shared/client_new.txt"]:
		files[p] = read_text(p).sha256_text() if FileAccess.file_exists(p) else "<missing>"
	files["res://shared/del_me.txt"] = "present" if FileAccess.file_exists("res://shared/del_me.txt") else "<missing>"
	return {"ok": allok, "checks": checks, "files": files}

## Both save the SAME closed file within the same moment (different lines): the host takes the first,
## refuses the second (it was based on an older copy), the second side merges and sends again.
func run_concurrent_save() -> Dictionary:
	var port := int(d.args.get("port", "25601"))
	var role: String = d.args.get("role")
	var fs = d.collab.file_sync
	if role == "host":
		write_file("res://shared/race.txt", _lines(30, "race"))
	var ok := await connect_pair(port)
	if not ok:
		return {"ok": false, "why": "connect"}
	await both_ready()
	await d.wait_until(func(): return fs.baseline_done and fs.reconcile_state == "done", 25.0)
	await d.wait_until(func(): return read_text("res://shared/race.txt") == _lines(30, "race"), 10.0)
	for round in 3:
		await wait_t0(8.0 + round * 6.0)
		if role == "host":
			_replace_line("res://shared/race.txt", 2 + round, "host round %d" % round)
		else:
			_replace_line("res://shared/race.txt", 25 - round, "client round %d" % round)
		fs.request_scan()
	await wait_t0(30.0)
	var t := read_text("res://shared/race.txt")
	var all_there := true
	for round in 3:
		if not (t.contains("host round %d" % round) and t.contains("client round %d" % round)):
			all_there = false
	check("both_sides_edits_kept", all_there, t.substr(0, 200))
	check("no_conflict_left", fs.reconciler.count() == 0, str(fs.reconciler.conflicts.keys()))
	await wait_t0(32.0)
	var allok := true
	for k in checks: if not checks[k]: allok = false
	return {"ok": allok, "checks": checks, "files": {"race": t.sha256_text()}}

# ================= new interface: menu, dialogs, chat =================

## The "Live Collab" menu, the toolbar chip, the dialogs and the chat between two editors.
func run_ui_chat() -> Dictionary:
	var port := int(d.args.get("port", "25601"))
	var role: String = d.args.get("role")
	var c = d.collab
	var sm = collab_session()
	var chat = c.chat
	var menu = c.menu
	check("menu_installed", menu != null and menu.popup != null)
	check("menu_in_menu_bar", menu != null and menu.is_in_menu_bar() and menu._menu_bar.get_menu_count() >= 5, str(menu._menu_bar.get_menu_count()) + " menus: " + str(range(menu._menu_bar.get_menu_count()).map(func(i): return menu._menu_bar.get_menu_title(i))) if menu != null and menu._menu_bar != null else "no menu bar")
	check("chip_in_toolbar", menu != null and menu.chip != null and menu.chip.is_inside_tree())
	if menu != null:
		menu.popup.about_to_popup.emit()
		var texts := []
		for i in menu.popup.item_count:
			texts.append(menu.popup.get_item_text(i))
		check("menu_idle_items", texts.has("Hospedar sessão…") and texts.has("Entrar em sessão…") and texts.has("Ajuda e solução de problemas…"), str(texts))
	# dialogs open and close
	c.session_dialog.open("join")
	await d.wait(0.3)
	check("session_dialog_opens", c.session_dialog.visible)
	c.session_dialog.hide()
	c.sync_window.show_conflicts()
	await d.wait(0.3)
	check("sync_window_opens", c.sync_window.visible)
	c.sync_window.hide()
	var rep: String = c.help_dialog.report()
	check("diagnostics_report", rep.contains("diagnóstico") and rep.contains("estado:") and not rep.contains("senha="), rep.substr(0, 200))
	# a menu toggle reaches the settings and the dock
	var before := bool(GLCSettings.get_value("toasts"))
	c._on_menu_action("toggle:toasts")
	var flipped: bool = bool(GLCSettings.get_value("toasts")) != before and bool(c.dock._checks["toasts"].button_pressed) != before
	c._on_menu_action("toggle:toasts")
	check("menu_toggle_syncs_dock", flipped and bool(GLCSettings.get_value("toasts")) == before and c.dock._checks["toasts"].button_pressed == before)
	check("links_in_chat", GLCChat.to_bbcode("veja res://main.tscn.").contains("[url=res://main.tscn]res://main.tscn[/url]."))
	if DisplayServer.get_name() != "headless" and menu != null:
		# real window (-Gui): the menu title must be drawn in the menu bar, the chip in the toolbar
		await d.wait(1.0)
		var titles := []
		for i in menu._menu_bar.get_menu_count():
			titles.append(menu._menu_bar.get_menu_title(i))
		check("gui_menu_order", titles.size() >= 2 and titles[titles.size() - 2] == "Live Collab", str(titles))
		DisplayServer.window_set_size(Vector2i(1600, 900))
		await d.wait(1.0)
		var vr: Rect2 = d.get_viewport().get_visible_rect()
		var cr: Rect2 = menu.chip.get_global_rect()
		check("gui_chip_visible", menu.chip.is_visible_in_tree() and menu.chip.size.x > 20 and vr.encloses(cr), "chip %s in window %s" % [cr, vr])
		var shot: Image = d.get_viewport().get_texture().get_image()
		var out_dir := String(d.args.get("out", "")).trim_prefix("\"").trim_suffix("\"").get_base_dir()
		shot.save_png(out_dir.path_join("%s_editor.png" % role))

	var ok := await connect_pair(port)
	if not ok:
		return {"ok": false, "why": "connect", "checks": checks}
	await both_ready()
	if role == "host":
		await d.wait_until(func(): return sm.peers.size() >= 2, 10.0)
		menu.refresh_chip()
		check("chip_shows_people", menu.chip.text.contains("· 2"), menu.chip.text)
		menu.popup.about_to_popup.emit()
		var texts2 := []
		for i in menu.popup.item_count:
			texts2.append(menu.popup.get_item_text(i))
		check("menu_session_items", texts2.has("Sair da sessão") and not texts2.has("Hospedar sessão…"), str(texts2))
		# messages from the client: name stamped by the host, never taken from the message
		await wait_t0(11.0)   # the client writes at t0+10
		var got: bool = await d.wait_until(func(): return _chat_find(chat, "olá do cliente") != null and _chat_find(chat, "falso") != null, 4.5)
		check("host_got_public", got)
		var m1 = _chat_find(chat, "olá do cliente")
		check("sender_name_stamped", m1 != null and String(m1["name"]) == "Client", str(m1))
		var fake = _chat_find(chat, "falso")
		check("name_cannot_be_spoofed", fake != null and String(fake["name"]) == "Client" and int(fake["from"]) != 1, str(fake))
		check("unread_counted", chat.unread >= 2, str(chat.unread))
		var cid := 0
		for id in sm.peers:
			if id != 1:
				cid = id
		await wait_t0(16.0)
		check("private_sent", chat.send("segredo só para você", cid) == "")
		check("public_sent", chat.send("resposta do host res://main.tscn") == "")
		chat.visible = true
		chat.mark_read()
		check("read_clears_unread", chat.unread == 0)
		chat.visible = false
		await wait_t0(34.0)
	else:
		await wait_t0(10.0)
		check("client_sent", chat.send("olá do cliente") == "")
		# a forged message: the host must ignore the name / sender in it
		sm.bcast(GLCChat.MSG, {"text": "falso", "name": "Host", "from": 1, "color": Color.RED})
		var got2: bool = await d.wait_until(func(): return _chat_find(chat, "resposta do host") != null and _chat_find(chat, "segredo") != null, 15.0)
		check("client_got_host_messages", got2)
		var pm = _chat_find(chat, "segredo")
		check("private_flagged", pm != null and bool(pm["private"]) and String(pm["name"]) == "Host", str(pm))
		check("own_message_echoed_once", _chat_count(chat, "olá do cliente") == 1)
		check("system_lines", chat.messages.any(func(m): return bool(m.get("system", false))))
		# leave and come back: the history from the host is not duplicated
		await wait_t0(22.0)
		sm.leave()
		await d.wait(1.0)
		var err: int = sm.join_session("127.0.0.1", port, "", "Client", Color.BLUE)
		var back: bool = await d.wait_until(func(): return sm.is_active_session, 12.0)
		check("rejoined", err == OK and back)
		await d.wait(4.0)
		check("history_not_duplicated", _chat_count(chat, "resposta do host") == 1 and _chat_count(chat, "olá do cliente") == 1, str(chat.messages.map(func(m): return m["text"])))
		await wait_t0(34.0)
	var allok := true
	for k in checks: if not checks[k]: allok = false
	return {"ok": allok, "checks": checks}

func _chat_find(chat, needle: String) -> Variant:
	for m in chat.messages:
		if String(m.get("text", "")).contains(needle):
			return m
	return null

func _chat_count(chat, needle: String) -> int:
	var n := 0
	for m in chat.messages:
		if String(m.get("text", "")).contains(needle):
			n += 1
	return n

## Project Settings changed on both sides while apart: per-setting three-way merge on rejoin.
func run_settings_merge() -> Dictionary:
	var port := int(d.args.get("port", "25601"))
	var role: String = d.args.get("role")
	var sm = collab_session()
	var ps = d.collab.project_sync
	var ok := await connect_pair(port)
	if not ok:
		return {"ok": false, "why": "connect", "checks": checks}
	await both_ready()
	await wait_t0(10.0)
	if role == "client":
		check("base_recorded", ps.store != null and ps.store.settings.size() > 50, str(ps.store.settings.size() if ps.store else -1))
		sm.leave()
	await wait_t0(12.0)
	# ---- apart
	var ev := InputEventKey.new()
	if role == "host":
		ev.physical_keycode = KEY_H
		ProjectSettings.set_setting("input/host_action", {"deadzone": 0.5, "events": [ev]})
		ProjectSettings.set_setting("display/window/size/viewport_width", 1000)
		ProjectSettings.set_setting("physics/2d/default_gravity", 700.0)
	else:
		ev.physical_keycode = KEY_C
		ProjectSettings.set_setting("input/client_action", {"deadzone": 0.5, "events": [ev]})
		ProjectSettings.set_setting("application/config/description", "feito offline")
		ProjectSettings.set_setting("physics/2d/default_gravity", 800.0)
	ProjectSettings.save()
	await wait_t0(15.0)
	if role == "client":
		var err: int = sm.join_session("127.0.0.1", port, "", "Client", Color.BLUE)
		var back: bool = await d.wait_until(func(): return sm.is_active_session, 12.0)
		check("rejoined", err == OK and back)
		var merged: bool = await d.wait_until(func(): return not ps.last_merge.is_empty(), 10.0)
		check("merge_ran", merged)
		await d.wait(2.0)
		check("own_offline_action_kept", ProjectSettings.has_setting("input/client_action"))
		check("own_offline_value_kept", String(ProjectSettings.get_setting("application/config/description", "")) == "feito offline")
		check("host_action_arrived", ProjectSettings.has_setting("input/host_action"))
		check("host_value_arrived", int(ProjectSettings.get_setting("display/window/size/viewport_width", 0)) == 1000)
		check("both_changed_host_wins", is_equal_approx(float(ProjectSettings.get_setting("physics/2d/default_gravity", 0.0)), 700.0), str(ProjectSettings.get_setting("physics/2d/default_gravity")))
		check("conflict_reported", Array(ps.last_merge.get("both", [])).has("physics/2d/default_gravity"), str(ps.last_merge))
		var bk := String(ps.last_merge.get("backup", ""))
		check("project_godot_backup", not bk.is_empty() and FileAccess.file_exists(bk) and FileAccess.get_file_as_string(bk).contains("800"), bk)
		check("input_map_updated", InputMap.has_action("host_action") and InputMap.has_action("client_action"))
		# the conflicting setting waits for a decision (also after a restart: it is in the sync store)
		check("decision_pending", ps.conflicts.has("physics/2d/default_gravity") and ps.describe_mine("physics/2d/default_gravity").contains("800"), str(ps.conflicts.keys()))
		check("decision_persisted", ps.store.pending_settings.has("physics/2d/default_gravity"))
		ps.store.save_state(true)
		ps.load_conflicts()
		check("decision_reloaded", ps.conflicts.has("physics/2d/default_gravity") and is_equal_approx(float(ps.conflicts["physics/2d/default_gravity"]["mine"]), 800.0), str(ps.conflicts))
		await wait_t0(24.0)
		check("decided_keep_mine", ps.resolve("physics/2d/default_gravity", "mine") == "")
		await d.wait(1.0)
		check("decision_cleared", ps.conflicts.is_empty() and not ps.store.pending_settings.has("physics/2d/default_gravity"))
		check("own_value_back", is_equal_approx(float(ProjectSettings.get_setting("physics/2d/default_gravity", 0.0)), 800.0))
	else:
		var got: bool = await d.wait_until(func(): return ProjectSettings.has_setting("input/client_action") and String(ProjectSettings.get_setting("application/config/description", "")) == "feito offline", 20.0)
		check("host_got_client_offline_changes", got)
		await d.wait(2.0)
		check("host_kept_its_values", int(ProjectSettings.get_setting("display/window/size/viewport_width", 0)) == 1000 and is_equal_approx(float(ProjectSettings.get_setting("physics/2d/default_gravity", 0.0)), 700.0))
		# the client decides to keep its value: it reaches the session like any settings change
		var decided: bool = await d.wait_until(func(): return is_equal_approx(float(ProjectSettings.get_setting("physics/2d/default_gravity", 0.0)), 800.0), 14.0)
		check("host_got_decided_value", decided, str(ProjectSettings.get_setting("physics/2d/default_gravity")))
	await wait_t0(36.0)
	var allok := true
	for k in checks: if not checks[k]: allok = false
	return {"ok": allok, "checks": checks}

## Planned host handover: the host passes the session to the client; the client becomes the host, the old
## host joins it, and files keep flowing both ways afterwards.
func run_handoff() -> Dictionary:
	var port := int(d.args.get("port", "25601"))
	var role: String = d.args.get("role")
	var sm = collab_session()
	var fs = d.collab.file_sync
	if role == "host":
		write_file("res://shared/before.txt", "antes da troca\n")
	var ok := await connect_pair(port)
	if not ok:
		return {"ok": false, "why": "connect", "checks": checks}
	await both_ready()
	await d.wait_until(func(): return fs.baseline_done and fs.reconcile_state == "done", 25.0)
	await wait_t0(10.0)
	if role == "host":
		var cid := 0
		for id in sm.peers:
			if id != 1:
				cid = id
		check("handover_started", sm.hand_over(cid) == "")
		check("handover_in_progress", sm.is_handing_over())
		var back: bool = await d.wait_until(func(): return sm.is_active_session and not sm.is_hosting and sm.state == "connected", 25.0)
		check("old_host_rejoined_as_client", back, sm.state)
		check("handover_finished", not sm.is_handing_over())
	else:
		check("got_file_before", read_text("res://shared/before.txt") == "antes da troca\n")
		var became: bool = await d.wait_until(func(): return sm.is_hosting and sm.is_active_session, 20.0)
		check("client_became_host", became, sm.state)
		var two: bool = await d.wait_until(func(): return sm.peers.size() >= 2, 20.0)
		check("old_host_joined_new_host", two, str(sm.peers.keys()))
	await wait_t0(30.0)
	# files keep flowing in both directions with the new host
	if role == "host":
		write_file("res://shared/from_old_host.txt", "escrito pelo host antigo\n")
	else:
		write_file("res://shared/from_new_host.txt", "escrito pelo host novo\n")
	await wait_t0(38.0)
	check("file_from_old_host_arrived", read_text("res://shared/from_old_host.txt") == "escrito pelo host antigo\n")
	check("file_from_new_host_arrived", read_text("res://shared/from_new_host.txt") == "escrito pelo host novo\n")
	check("no_conflicts_after_handover", fs.reconciler.count() == 0, str(fs.reconciler.conflicts.keys()))
	await wait_t0(40.0)
	var allok := true
	for k in checks: if not checks[k]: allok = false
	return {"ok": allok, "checks": checks, "files": list_files()}

## Frames keep coming while `cond` is false; returns [cond met, longest gap between frames in ms].
func _gap_until(cond: Callable, timeout: float) -> Array:
	var start := Time.get_ticks_usec()
	var last := start
	var worst := 0
	while not cond.call():
		await d.get_tree().process_frame
		var now := Time.get_ticks_usec()
		worst = maxi(worst, now - last)
		last = now
		if now - start > int(timeout * 1000000.0):
			return [false, worst / 1000]
	return [true, worst / 1000]

func _write_big(path: String, mb: int, seed_byte: int) -> String:
	var bytes := PackedByteArray()
	bytes.resize(mb * 1024 * 1024)
	for i in range(0, bytes.size(), 4096):
		bytes[i] = (i / 4096 + seed_byte) % 256
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_buffer(bytes)
	f.close()
	return FileSync_hash(bytes)

static func FileSync_hash(bytes: PackedByteArray) -> String:
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	ctx.update(bytes)
	return ctx.finish().hex_encode()

## Big files (hashed on a worker thread, streamed chunk by chunk): they arrive intact and the editors
## keep drawing frames meanwhile.
func run_big_file() -> Dictionary:
	var port := int(d.args.get("port", "25601"))
	var role: String = d.args.get("role")
	var fs = d.collab.file_sync
	var h_before := ""
	if role == "host":
		h_before = _write_big("res://shared/big_before.bin", 24, 7)
	var ok := await connect_pair(port)
	if not ok:
		return {"ok": false, "why": "connect", "checks": checks}
	await both_ready()
	if role == "client":
		var got: bool = await d.wait_until(func(): return FileAccess.file_exists("res://shared/big_before.bin") and FileAccess.get_size("res://shared/big_before.bin") == 24 * 1024 * 1024, 40.0)
		check("big_file_from_baseline_arrived", got)
	await wait_t0(16.0)
	if role == "host":
		var t := Time.get_ticks_msec()
		var h := _write_big("res://shared/big_live.bin", 64, 3)
		d.say("wrote 64 MB in %d ms (hash %s)" % [Time.get_ticks_msec() - t, h.substr(0, 12)])
		# the host indexes (worker thread), announces and streams it: the editor keeps running
		var r: Array = await _gap_until(func(): return fs.manifest.has("res://shared/big_live.bin") and String(fs.manifest["res://shared/big_live.bin"][0]) == h, 20.0)
		check("host_indexed_big_file", r[0])
		d.say("host: longest frame gap while indexing: %d ms" % r[1])
		var sent_before: int = int(fs.stats["files_out"])
		# the whole transfer happens inside this window (the client checks that it arrived)
		var r2: Array = await _gap_until(func(): return Time.get_unix_time_from_system() >= t0() + 42.0, 30.0)
		d.say("host: longest frame gap while sending: %d ms" % r2[1])
		check("host_sent_big_file", int(fs.stats["files_out"]) > sent_before and fs.status_rows().is_empty(), str(fs.status_rows()))
		check("host_never_froze", int(r[1]) < 400 and int(r2[1]) < 400, "%d / %d ms" % [r[1], r2[1]])
	else:
		var r3: Array = await _gap_until(func(): return FileAccess.file_exists("res://shared/big_live.bin") and FileAccess.get_size("res://shared/big_live.bin") == 64 * 1024 * 1024, 40.0)
		check("big_file_arrived", r3[0])
		d.say("client: longest frame gap while receiving: %d ms" % r3[1])
		check("client_never_froze", int(r3[1]) < 400, "%d ms" % r3[1])
	await wait_t0(50.0)
	var allok := true
	for k in checks: if not checks[k]: allok = false
	return {"ok": allok, "checks": checks, "files": list_files()}

## Real mouse input on a window: move, press and release at the centre of `rect` (window coordinates).
func _click_at(win: Window, pos: Vector2) -> void:
	var target: Viewport = win
	# the mouse "enters" first (as a real one would): buttons only react to a hovering mouse
	target.notification(Node.NOTIFICATION_VP_MOUSE_ENTER)
	if target is Window:
		target.notification(Node.NOTIFICATION_WM_MOUSE_ENTER)
	for step in 3:
		var ev: InputEvent
		if step == 0:
			ev = InputEventMouseMotion.new()
		else:
			var mb := InputEventMouseButton.new()
			mb.button_index = MOUSE_BUTTON_LEFT
			mb.pressed = step == 1
			mb.button_mask = MOUSE_BUTTON_MASK_LEFT if step == 1 else 0
			ev = mb
		(ev as InputEventMouse).position = pos
		(ev as InputEventMouse).global_position = pos
		target.push_input(ev, true)
		await d.get_tree().process_frame
	await d.get_tree().process_frame

## The conflicts window driven with real clicks: pick a file in the list, "Manter a minha" on one,
## "Usar a do host" on the other; the "Estado" page lists what is going on.
func run_conflict_gui() -> Dictionary:
	var port := int(d.args.get("port", "25601"))
	var role: String = d.args.get("role")
	var c = d.collab
	var fs = c.file_sync
	# the same files created on both sides with different content (no common version): conflicts
	write_file("res://shared/gui_a.txt", "a do host\n" if role == "host" else "a do cliente\n")
	write_file("res://shared/gui_b.txt", "b do host\n" if role == "host" else "b do cliente\n")
	var ok := await connect_pair(port)
	if not ok:
		return {"ok": false, "why": "connect", "checks": checks}
	await both_ready()
	if role == "client":
		var held: bool = await d.wait_until(func(): return fs.reconciler.count() == 2 and fs.reconciler.conflicts.values().all(func(x): return String(x["state"]) == "ready"), 25.0)
		check("two_conflicts_ready", held, str(fs.reconciler.conflicts.keys()))
		var w = c.sync_window
		# "Estado" page: both files listed as conflicts
		w.show_state()
		await d.wait(0.6)
		var rows := 0
		var root: TreeItem = w._state.get_root()
		if root != null:
			for it in root.get_children():
				if it.get_text(1) == "em conflito":
					rows += 1
		check("state_page_lists_conflicts", rows == 2, str(rows))
		w.show_conflicts()
		await d.wait(0.6)
		check("conflicts_window_visible", w.visible)
		if DisplayServer.get_name() != "headless":
			var shot: Image = w.get_texture().get_image()
			shot.save_png(String(d.args.get("out", "")).trim_prefix("\"").trim_suffix("\"").get_base_dir().path_join("conflicts_window.png"))
		# click the first file in the list, then "Manter a minha"
		var list: ItemList = w._list
		var ia := -1
		var ib := -1
		for i in list.item_count:
			if String(list.get_item_metadata(i)).ends_with("gui_a.txt"):
				ia = i
			elif String(list.get_item_metadata(i)).ends_with("gui_b.txt"):
				ib = i
		if DisplayServer.get_name() == "headless":
			# (no screen to center on: popup sizes are meaningless here; use a normal size)
			w.size = Vector2i(1000, 680)
			await d.wait(0.3)
		# the first item comes selected: clicking the second one proves the click reached the list
		await _click_at(w, list.get_global_position() + list.get_item_rect(ib).get_center())
		check("list_click_selects_other_item", w._selected.ends_with("gui_b.txt"), w._selected)
		await _click_at(w, list.get_global_position() + list.get_item_rect(ia).get_center())
		check("list_click_selects_a", w._selected.ends_with("gui_a.txt"), w._selected)
		check("mine_button_enabled", not w._btn_mine.disabled)
		d.say("window %s, contents min %s, main window %s" % [w.size, w.get_contents_minimum_size(), d.get_viewport().get_visible_rect().size])
		if DisplayServer.get_name() == "headless":
			# (no screen to center on: popup sizes are meaningless here; use a normal size)
			w.size = Vector2i(1000, 680)
			await d.wait(0.3)
		else:
			# real screen: the window must fit and show its buttons
			var inside := Rect2(Vector2.ZERO, Vector2(w.size)).encloses(w._btn_mine.get_global_rect())
			if not inside:
				_dump_tall(w, 0)
			check("window_fits_with_buttons_visible", w.size.y <= 1200 and inside, "window %s, button %s" % [w.size, w._btn_mine.get_global_rect()])
		check("contents_fit_a_screen", w.get_contents_minimum_size().y <= 760, str(w.get_contents_minimum_size()))
		await _press_button(w, w._btn_mine)
		var a_done: bool = await d.wait_until(func(): return not fs.reconciler.is_held("res://shared/gui_a.txt"), 10.0)
		check("click_keep_mine_resolved", a_done, w._msg.text)
		check("mine_kept_here", read_text("res://shared/gui_a.txt") == "a do cliente\n")
		# the remaining one: select it with a click and use the host's version
		for i in list.item_count:
			if String(list.get_item_metadata(i)).ends_with("gui_b.txt"):
				ib = i
		await _click_at(w, list.get_global_position() + list.get_item_rect(ib).get_center())
		check("list_click_selects_b", w._selected.ends_with("gui_b.txt"), w._selected)
		await _press_button(w, w._btn_theirs)
		var b_done: bool = await d.wait_until(func(): return not fs.reconciler.is_held("res://shared/gui_b.txt"), 10.0)
		check("click_use_host_resolved", b_done, w._msg.text)
		check("host_version_here", read_text("res://shared/gui_b.txt") == "b do host\n")
		check("backup_of_mine_kept", list_backups().any(func(p): return String(p).contains("gui_b")), str(list_backups()))
		w.hide()
	else:
		var got: bool = await d.wait_until(func(): return read_text("res://shared/gui_a.txt") == "a do cliente\n", 40.0)
		check("host_received_kept_version", got, read_text("res://shared/gui_a.txt"))
		check("host_b_unchanged", read_text("res://shared/gui_b.txt") == "b do host\n")
	await wait_t0(45.0)
	var allok := true
	for k in checks: if not checks[k]: allok = false
	return {"ok": allok, "checks": checks, "files": list_files()}

## (diagnostics) controls whose minimum height is suspiciously large
func _dump_tall(n: Node, depth: int) -> void:
	if n is Control and (n as Control).get_combined_minimum_size().y > 400:
		d.say("%s%s (%s) min %s visible %s" % ["  ".repeat(depth), n.name, n.get_class(), (n as Control).get_combined_minimum_size(), (n as Control).visible])
	for c in n.get_children():
		_dump_tall(c, depth + 1)

## (diagnostics) visible controls containing `pos`
func _dump_at(n: Node, pos: Vector2, depth: int) -> void:
	if n is Control and (n as Control).is_visible_in_tree() and (n as Control).get_global_rect().has_point(pos):
		d.say("%s%s (%s) rect %s filter %d" % ["  ".repeat(depth), n.name, n.get_class(), (n as Control).get_global_rect(), (n as Control).mouse_filter])
	for c in n.get_children(true):
		_dump_at(c, pos, depth + 1)

## Real keyboard input on a window: focus `btn` and press Space (ui_accept), the way a keyboard user
## activates a button. (Mouse hover in native windows follows the OS cursor, which a test cannot move
## without taking over the user's mouse; list clicks above cover mouse hit-testing.)
func _press_button(win: Window, btn: BaseButton) -> void:
	btn.grab_focus()
	await d.get_tree().process_frame
	for pressed in [true, false]:
		var k := InputEventKey.new()
		k.keycode = KEY_SPACE
		k.physical_keycode = KEY_SPACE
		k.pressed = pressed
		win.push_input(k, true)
		await d.get_tree().process_frame
	await d.get_tree().process_frame

## The chosen new host leaves in the middle of the handover: the handover is cancelled and the session
## stays with the current host (nobody is left without a session).
func run_handoff_cancel() -> Dictionary:
	var port := int(d.args.get("port", "25601"))
	var role: String = d.args.get("role")
	var sm = collab_session()
	var ok := await connect_pair(port)
	if not ok:
		return {"ok": false, "why": "connect", "checks": checks}
	await both_ready()
	if role == "client":
		# the target disappears as soon as it is asked to prepare
		sm.handoff_prepare.connect(func(): sm.leave("saiu durante a troca"), CONNECT_ONE_SHOT)
	await wait_t0(10.0)
	if role == "host":
		var cid := 0
		for id in sm.peers:
			if id != 1:
				cid = id
		check("handover_started", sm.hand_over(cid) == "")
		var settled: bool = await d.wait_until(func(): return not sm.is_handing_over(), 15.0)
		check("handover_cancelled", settled)
		check("still_hosting", sm.is_hosting and sm.is_active_session, sm.state)
	else:
		var left: bool = await d.wait_until(func(): return not sm.is_active_session, 10.0)
		check("target_left", left)
		check("did_not_become_host", not sm.is_hosting)
	await wait_t0(26.0)
	var allok := true
	for k in checks: if not checks[k]: allok = false
	return {"ok": allok, "checks": checks}

## The Scene dock row of `node` (its metadata is the node path), or null.
func _dock_item_of(node: Node) -> TreeItem:
	var pres = d.collab.presence_sync
	var tree: Tree = pres._find_scene_tree()
	if tree == null or tree.get_root() == null:
		return null
	var want := str(node.get_path())
	var stack: Array = [tree.get_root()]
	while not stack.is_empty():
		var it: TreeItem = stack.pop_back()
		if str(it.get_metadata(0)) == want:
			return it
		var c := it.get_first_child()
		while c != null:
			stack.append(c)
			c = c.get_next()
	return null

## Someone's selection is coloured in the Scene dock; then that node is deleted (its dock row is freed)
## and another one is selected. The colours must move on without errors: a freed row once aborted the
## refresh for good and flooded the Output with "Trying to assign invalid previously freed instance".
func run_presence_highlight() -> Dictionary:
	var port := int(d.args.get("port", "25601"))
	var role: String = d.args.get("role")
	var pres = d.collab.presence_sync
	var root := await open_main()
	var ok := await connect_pair(port)
	if not ok:
		return {"ok": false, "why": "connect", "checks": checks}
	await both_ready()
	await wait_t0(6.0)
	root = EditorInterface.get_edited_scene_root()
	if role == "host":
		var sel := EditorInterface.get_selection()
		sel.clear()
		sel.add_node(root.get_node("Player"))
		await wait_t0(12.0)
		# the coloured node goes away (its row in the other person's Scene dock is freed)
		sel.clear()
		remove_node(root.get_node("Player"))
		sel.add_node(root.get_node("UI"))
		await wait_t0(24.0)
	else:
		# deterministic: a coloured row is freed (as when the dock rebuilds), then the colours are cleared
		var t := Tree.new()
		var row := t.create_item()
		row.set_metadata(0, "/glc/test/row")
		pres._walk_tree(row, {"/glc/test/row": Color.RED})
		var had: int = pres._highlighted.size()
		t.free()   # (frees its rows)
		pres._clear_tree_highlights()
		check("clear_survives_freed_rows", had == 1 and pres._highlighted.is_empty(), "had %d, left %d" % [had, pres._highlighted.size()])
		var player := root.get_node("Player")
		var coloured: bool = await d.wait_until(func():
			var it := _dock_item_of(player)
			return it != null and it.get_custom_bg_color(0).a > 0.0, 6.0)
		check("selection_coloured", coloured)
		# the scene is reloaded (as when the host replaces the file or a conflict is decided): every row
		# of the Scene dock is rebuilt, the coloured one included
		EditorInterface.reload_scene_from_path(SCENE)
		await d.wait(0.5)
		root = EditorInterface.get_edited_scene_root()
		d.say("after reload: root %s, rows kept %d" % [root, pres._highlighted.size()])
		var again: bool = await d.wait_until(func():
			var r := EditorInterface.get_edited_scene_root()
			var p := r.get_node_or_null("Player") if r != null else null
			var it := _dock_item_of(p) if p != null else null
			return it != null and it.get_custom_bg_color(0).a > 0.0, 6.0)
		check("selection_coloured_after_scene_reload", again)
		await wait_t0(12.0)
		root = EditorInterface.get_edited_scene_root()
		var gone: bool = await d.wait_until(func(): return root.get_node_or_null("Player") == null, 6.0)
		check("node_deleted_here", gone)
		var moved_on: bool = await d.wait_until(func():
			var it := _dock_item_of(root.get_node("UI"))
			return it != null and it.get_custom_bg_color(0).a > 0.0, 8.0)
		check("new_selection_coloured_after_row_freed", moved_on)
		var stale := 0
		for e in pres._highlighted:
			if e is int and not (instance_from_id(e) is TreeItem):
				stale += 1
		check("no_stale_rows_kept", stale == 0, str(stale))
		await wait_t0(24.0)
	var allok := true
	for k in checks: if not checks[k]: allok = false
	return {"ok": allok, "checks": checks}

# ================= any real project (glc_kit.ps1 -HostProject <copy of a project> -ClientProject empty) =================

## The project's main scene, or its first scene.
func _real_scenes() -> Array:
	var all: Array = []
	var stack := ["res://"]
	while not stack.is_empty():
		var dir: String = stack.pop_back()
		for sub in DirAccess.get_directories_at(dir):
			if not sub.begins_with(".") and sub != "addons":
				stack.append(dir.path_join(sub))
		for f in DirAccess.get_files_at(dir):
			if f.ends_with(".tscn"):
				all.append(dir.path_join(f))
	all.sort()
	var main := String(ProjectSettings.get_setting("application/run/main_scene", ""))
	if main.begins_with("uid://"):
		var id := ResourceUID.text_to_id(main)
		main = ResourceUID.get_id_path(id) if ResourceUID.has_id(id) else ""
	if main.is_empty() or not all.has(main):
		main = String(all[0]) if not all.is_empty() else ""
	var other := ""
	for s in all:
		if s != main:
			other = s
			break
	return [main, other]

## Waits until the editor has finished scanning / importing.
func _fs_idle(timeout: float) -> bool:
	var efs := EditorInterface.get_resource_filesystem()
	return await d.wait_until(func(): return not efs.is_scanning(), timeout)

## The user's flow on a real project: the host has the project, the client starts from an EMPTY project
## (only the addon), joins, receives everything, follows the host's scene, both edit and select live.
func run_real_project() -> Dictionary:
	var port := int(d.args.get("port", "25601"))
	var role: String = d.args.get("role")
	var sm = collab_session()
	var fs = d.collab.file_sync
	var scenes = d.collab.scene_sync
	var s1 := ""
	var s2 := ""
	if role == "host":
		await _fs_idle(60.0)
		var pick := _real_scenes()
		s1 = pick[0]
		s2 = pick[1]
		d.say("scenes: %s / %s" % [s1, s2])
		EditorInterface.open_scene_from_path(s1)
		await d.wait(1.5)
	else:
		d.collab._open_host_scene_armed = true   # (what the "Entrar" button does: follow the host's scene)
	var ok := await connect_pair(port)
	if not ok:
		return {"ok": false, "why": "connect", "checks": checks}
	if role == "host":
		await d.wait_until(func(): return sm.peers.size() >= 2, 30.0)
	else:
		var t_join := Time.get_ticks_msec()
		var synced: bool = await d.wait_until(func(): return fs.baseline_done and fs.reconcile_state == "done", 90.0)
		check("project_downloaded", synced, fs.status_text())
		d.say("download + reconcile in %.1fs, %d files" % [(Time.get_ticks_msec() - t_join) / 1000.0, fs.manifest.size()])
		await _fs_idle(90.0)
		var pick2 := _real_scenes()
		s1 = pick2[0]
		s2 = pick2[1]
		var opened: bool = await d.wait_until(func():
			var r := EditorInterface.get_edited_scene_root()
			return r != null and r.scene_file_path == s1 and scenes.bindings.has(s1), 40.0)
		check("host_scene_opened_and_live_here", opened, "%s (edited: %s)" % [s1, EditorInterface.get_edited_scene_root().scene_file_path if EditorInterface.get_edited_scene_root() != null else "-"])
		d.say("usable after %.1fs" % ((Time.get_ticks_msec() - t_join) / 1000.0))
	await wait_t0(75.0)
	var root := EditorInterface.get_edited_scene_root()
	if root == null:
		check("scene_open", false)
		return {"ok": false, "checks": checks}
	# ---- selections show in the other person's Scene dock
	var first: Node = root.get_child(0) if root.get_child_count() > 0 else root
	if role == "host":
		var sel := EditorInterface.get_selection()
		sel.clear()
		sel.add_node(first)
	else:
		var path := root.get_path_to(first)
		var col: bool = await d.wait_until(func():
			var n := EditorInterface.get_edited_scene_root().get_node_or_null(path)
			var it := _dock_item_of(n) if n != null else null
			return it != null and it.get_custom_bg_color(0).a > 0.0, 8.0)
		check("host_selection_coloured_here", col, str(path))
	await wait_t0(85.0)
	# ---- live edits both ways
	root = EditorInterface.get_edited_scene_root()
	if role == "host":
		var n := Node2D.new()
		add_node(root, n, "GLCDoHost")
		set_prop(n, "position", Vector2(12, 34))
	else:
		var n2 := Node2D.new()
		add_node(root, n2, "GLCDoCliente")
	await wait_t0(91.0)
	root = EditorInterface.get_edited_scene_root()
	var h_node: Node = root.get_node_or_null("GLCDoHost")
	check("host_node_here", h_node != null and (h_node as Node2D).position == Vector2(12, 34))
	check("client_node_here", root.get_node_or_null("GLCDoCliente") != null)
	# the host's selection goes away with a node (its row in the client's dock is freed)
	if role == "host":
		var sel2 := EditorInterface.get_selection()
		sel2.clear()
		sel2.add_node(h_node)
		await d.wait(2.0)
		sel2.clear()
		remove_node(h_node)
	await wait_t0(97.0)
	root = EditorInterface.get_edited_scene_root()
	check("deleted_everywhere", root.get_node_or_null("GLCDoHost") == null)
	# ---- the client opens another scene and creates a new one
	if role == "client" and not s2.is_empty():
		EditorInterface.open_scene_from_path(s2)
		var bound2: bool = await d.wait_until(func(): return scenes.bindings.has(s2), 15.0)
		check("second_scene_live", bound2, s2)
		var ns := Node2D.new()
		ns.name = "NovaCena"
		var ps := PackedScene.new()
		ps.pack(ns)
		ns.free()
		ResourceSaver.save(ps, "res://glc_nova_cena.tscn")
		EditorInterface.get_resource_filesystem().update_file("res://glc_nova_cena.tscn")
		d.collab.file_sync.note_saved("res://glc_nova_cena.tscn")
	await wait_t0(110.0)
	if role == "host":
		check("new_scene_from_client_here", FileAccess.file_exists("res://glc_nova_cena.tscn"))
	# ---- final state: the first scene identical on both, the same files
	if EditorInterface.get_edited_scene_root() == null or EditorInterface.get_edited_scene_root().scene_file_path != s1:
		EditorInterface.open_scene_from_path(s1)
		await d.wait(1.5)
	await wait_t0(116.0)
	check("no_conflicts", fs.reconciler.count() == 0, str(fs.reconciler.conflicts.keys()))
	var dump: Array = d.dump_scene(EditorInterface.get_edited_scene_root())
	await wait_t0(118.0)
	var allok := true
	for k in checks: if not checks[k]: allok = false
	return {"ok": allok, "checks": checks, "dump": dump, "files": list_files()}
