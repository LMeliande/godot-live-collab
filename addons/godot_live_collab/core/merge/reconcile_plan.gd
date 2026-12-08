@tool
class_name GLCReconcilePlan
extends RefCounted
## Decides what happens to every file when two copies of a project meet again (pure logic, unit tested).
##
## Three versions per path, given as content hashes ("" = file absent):
##   base   = the version both sides last agreed on (the sync base kept by this machine)
##   local  = this machine's file now
##   remote = the host's file now
##
##   local == remote                         -> SAME          nothing to do
##   local == base   (remote changed)        -> PULL          take theirs (or DELETE_LOCAL if they deleted it)
##   remote == base  (local changed)         -> PUSH          send mine   (or DELETE_REMOTE if I deleted it)
##   both changed, both still have the file  -> CONFLICT both_modified   (three-way merge is attempted)
##   I deleted it, they changed it           -> CONFLICT delete_modify
##   I changed it, they deleted it           -> CONFLICT modify_delete
##   no base, both created it, different     -> CONFLICT both_added / no_base
## Editor metadata (.import / .uid) never becomes a conflict: the host's copy wins (a backup is kept).

const SAME := "same"
const PULL := "pull"
const PUSH := "push"
const DELETE_LOCAL := "delete_local"
const DELETE_REMOTE := "delete_remote"
const CONFLICT := "conflict"
const FORGET := "forget"   # gone everywhere: only the base entry is dropped

## `base`, `local`, `remote`: path -> hash. `has_base`: false when this machine has never synchronized
## this project (every difference is then a "no_base" conflict instead of being guessed).
static func classify(base: Dictionary, local: Dictionary, remote: Dictionary, has_base: bool = true) -> Array:
	var out: Array = []
	var paths := {}
	for d in [base, local, remote]:
		for p in d:
			paths[p] = true
	var keys := paths.keys()
	keys.sort()
	for p in keys:
		out.append(classify_one(String(p), String(base.get(p, "")), String(local.get(p, "")), String(remote.get(p, "")), has_base))
	return out

static func classify_one(path: String, b: String, l: String, r: String, has_base: bool = true) -> Dictionary:
	var item := {"path": path, "base": b, "local": l, "remote": r, "action": SAME, "kind": ""}
	if l == r:
		item["action"] = SAME if not l.is_empty() else FORGET
		return item
	var meta := path.ends_with(".import") or path.ends_with(".uid")
	if not has_base:
		if l.is_empty():
			item["action"] = PULL            # only the host has it
		elif r.is_empty():
			item["action"] = PUSH            # only I have it
		elif meta:
			item["action"] = PULL
			item["kind"] = "meta"
		else:
			item["action"] = CONFLICT
			item["kind"] = "no_base"
		return item
	if l == b:
		item["action"] = DELETE_LOCAL if r.is_empty() else PULL
		return item
	if r == b:
		item["action"] = DELETE_REMOTE if l.is_empty() else PUSH
		return item
	# both sides changed it, differently
	if meta:
		item["action"] = PULL if not r.is_empty() else (PUSH if not l.is_empty() else FORGET)
		item["kind"] = "meta"
		return item
	item["action"] = CONFLICT
	if l.is_empty():
		item["kind"] = "delete_modify"
	elif r.is_empty():
		item["kind"] = "modify_delete"
	elif b.is_empty():
		item["kind"] = "both_added"
	else:
		item["kind"] = "both_modified"
	return item

## Human description of a conflict kind (pt-BR, shown in the Conflicts window).
static func describe(kind: String) -> String:
	match kind:
		"both_modified":
			return "alterado por você e pelo host"
		"both_added":
			return "criado por você e pelo host, com conteúdos diferentes"
		"delete_modify":
			return "você apagou, o host alterou"
		"modify_delete":
			return "você alterou, o host apagou"
		"no_base":
			return "diferente do host (primeira sincronização: sem histórico comum)"
		"concurrent":
			return "alterado ao mesmo tempo por você e por outra pessoa"
	return kind

## Counts per action (for the summary line).
static func summary(items: Array) -> Dictionary:
	var s := {}
	for it in items:
		var a := String(it["action"])
		s[a] = int(s.get(a, 0)) + 1
	return s
