extends RefCounted

# Single-player local server for Dungekon Online.
# Mirrors the client's Sim on the server side and speaks the NetClient protocol.

var store: RefCounted
var steam: RefCounted
var local: bool = false
var sync_min_ms: int = 0
var terms_ver: int = 0
var audit_bp: int = 0
var admin: Variant = null

var _rng: RandomNumberGenerator = RandomNumberGenerator.new()
var _tokens: Dictionary = {}
var _sess: Dictionary = {}

const DEBUG: bool = true


func _init(p_store: RefCounted = null, p_steam: RefCounted = null, p_local: bool = false) -> void:
	store = p_store
	steam = p_steam
	local = p_local
	_rng.randomize()
	Sim.dev_enabled = true


func _log(what: String) -> void:
	if DEBUG:
		print("[sp] ", what)


# ------------------------------------------------------------------ helpers

func _now() -> int:
	return int(Time.get_unix_time_from_system())


func _rand_seed() -> int:
	return (_rng.randi() % 4294967294) + 1


func _new_token() -> String:
	return "%08x%08x%08x" % [_rng.randi(), _rng.randi(), _rng.randi()]


static func _seed_from(index: int, table: Dictionary) -> int:
	return int(table.get(index, 0))


func _ensure_chars(acct: Dictionary) -> void:
	if typeof(acct.get("chars")) != TYPE_ARRAY:
		acct["chars"] = []
	var c: Array = acct["chars"]
	while c.size() < Defs.CHAR_SLOTS:
		c.append(null)
	if c.size() > Defs.CHAR_SLOTS:
		c.resize(Defs.CHAR_SLOTS)


static func _summary_of(st: Dictionary) -> Dictionary:
	var h: Dictionary = st.get("hero", {})
	return {"name": str(h.get("name", "")), "cls": str(h.get("cls", "")), "skin": Profile.skin_of(st), "lvl": int(h.get("lvl", 1)), "plvl": int(h.get("plvl", 0)),
		"zone": int(st.get("zone", 1)), "depth": int(st.get("depth", 1)), "diff": int(st.get("diff", 0)), "ticks": int(st.get("tick", 0)), "wpn": Profile.weapon_look(st)}


func _summaries(user: String) -> Array:
	var acct: Dictionary = store.account(user)
	var chars: Array = acct["chars"] if typeof(acct.get("chars")) == TYPE_ARRAY else []
	var out: Array = []
	for i in Defs.CHAR_SLOTS:
		var st: Variant = chars[i] if i < chars.size() else null
		out.append(_summary_of(st) if typeof(st) == TYPE_DICTIONARY else null)
	return out


func _seed_slice(s: Dictionary) -> Dictionary:
	var sim: Sim = s["sim"]
	var cur: int = int(sim.st["tick"]) / Sim.RESEED_TICKS
	var seeds: Dictionary = s["seeds"]
	for w in range(maxi(0, cur - 1), cur + 5):
		if not seeds.has(w):
			seeds[w] = _rand_seed()
	var out: Dictionary = {}
	for w: Variant in seeds:
		if int(w) >= cur - 1:
			out[str(w)] = int(seeds[w])
	return out


func _bundle(s: Dictionary) -> Dictionary:
	var sim: Sim = s["sim"]
	var now: int = _now()
	sim.now = now
	return {"state": sim.save_state(), "slot": int(s["slot"]), "now": now, "seq": int(s["seq"]),
		"seeds": _seed_slice(s), "holds": {}, "standing": {}}


# The client receives every full state through JSON (key order sorted). Re-normalize the shadow
# Sim the same way whenever we hand a full state out, so both sides hash dictionaries identically.
func _normalize_sim(s: Dictionary) -> void:
	var sim: Sim = s["sim"]
	var txt: String = JSON.stringify(sim.save_state())
	var st2: Variant = JSON.parse_string(txt)
	var ns: Sim = Sim.new(st2)
	ns.rare_mode = "server"
	ns.rec_claims = false
	ns.claims = []
	ns.grants.clear()
	ns.now = sim.now
	ns.seed_fn = _seed_from.bind(s["seeds"])
	s["sim"] = ns


func _save_session(s: Dictionary) -> void:
	var user: String = str(s["user"])
	var acct: Dictionary = store.account(user)
	_ensure_chars(acct)
	var sim: Sim = s["sim"]
	acct["chars"][int(s["slot"])] = sim.save_state()
	acct["saved_at"] = _now()
	store.set_account(user, acct)


func _drop_session(user: String) -> void:
	if not _sess.has(user):
		return
	var s: Dictionary = _sess[user]
	_save_session(s)
	_sess.erase(user)


func _leave_active(user: String) -> void:
	if _sess.has(user):
		_drop_session(user)


func _start(user: String, slot: int, state: Dictionary) -> Dictionary:
	# Normalize through JSON so the server's copy is bit-identical to what the client receives.
	var st: Variant = JSON.parse_string(JSON.stringify(state))
	var sim: Sim = Sim.new(st)
	sim.rare_mode = "server"
	sim.rec_claims = false
	sim.claims = []
	sim.grants.clear()
	var s: Dictionary = {"user": user, "slot": slot, "sim": sim, "seq": 0, "seeds": {}, "next_pid": 1, "packets": [], "dirty": false}
	sim.seed_fn = _seed_from.bind(s["seeds"])
	_sess[user] = s
	_log("start user=%s slot=%d tick=%d cls=%s" % [user, slot, int(sim.st["tick"]), str(sim.st["hero"]["cls"])])
	return s


func _step_to(sim: Sim, target: int) -> void:
	var guard: int = 0
	while int(sim.st["tick"]) < target:
		sim.step()
		guard += 1
		if guard > 200000:
			_log("step guard hit target=%d tick=%d" % [target, int(sim.st["tick"])])
			break


func _take_packet(s: Dictionary, pid: int) -> Dictionary:
	var arr: Array = s["packets"]
	for i in arr.size():
		if int(arr[i]["id"]) == pid:
			var p: Dictionary = arr[i]
			arr.remove_at(i)
			return p
	return {}


func _replay_one(s: Dictionary, seg: Variant) -> Dictionary:
	if typeof(seg) != TYPE_DICTIONARY:
		return {"ok": false, "reason": "bad_seg"}
	var sim: Sim = s["sim"]
	if int(seg.get("seq", -1)) != int(s["seq"]):
		return {"ok": false, "reason": "seq"}
	if int(seg.get("from", -1)) != int(sim.st["tick"]):
		return {"ok": false, "reason": "from"}
	var pk: Variant = seg.get("pk", [])
	if typeof(pk) == TYPE_ARRAY:
		for pid: Variant in pk:
			var p: Dictionary = _take_packet(s, int(pid))
			if not p.is_empty():
				sim.apply_intent({"a": "packet", "gids": p["gids"]})
	var ins: Variant = seg.get("in", [])
	if typeof(ins) == TYPE_ARRAY:
		for it: Variant in ins:
			if typeof(it) != TYPE_ARRAY or it.size() < 2:
				continue
			_step_to(sim, int(it[0]))
			var x: Variant = it[1]
			if typeof(x) == TYPE_DICTIONARY:
				var apply_err: String = sim.apply_intent(x)
				if apply_err != "":
					_log("replay intent err=%s at tick=%d a=%s" % [apply_err, int(sim.st["tick"]), str(x.get("a", ""))])
			else:
				sim.claim(x)
	_step_to(sim, int(seg.get("to", 0)))
	var exp: String = str(seg.get("h", ""))
	var got: String = sim.econ_digest()
	if exp != got:
		_log("DIGEST MISMATCH seq=%d tick=%d diff=%s" % [int(seg.get("seq", -1)), int(sim.st["tick"]), JSON.stringify(Sim.digest_diff(exp, got))])
		if typeof(seg.get("hp")) == TYPE_DICTIONARY:
			_log("  parts diff=%s" % str(Sim.parts_diff(seg["hp"], sim.econ_parts())))
		return {"ok": false, "reason": "mismatch"}
	var ack: Dictionary = {"seq": int(seg["seq"]), "seeds": _seed_slice(s)}
	if not sim.grants.is_empty():
		var np: Dictionary = {"id": int(s["next_pid"]), "gids": sim.grants.duplicate()}
		s["next_pid"] = int(s["next_pid"]) + 1
		sim.grants.clear()
		(s["packets"] as Array).append(np)
		ack["packet"] = np
		_log("packet %d gids=%s" % [int(np["id"]), str(np["gids"])])
	s["seq"] = int(s["seq"]) + 1
	s["dirty"] = true
	return {"ok": true, "ack": ack}


func _replay_list(s: Dictionary, segs: Variant) -> Dictionary:
	var acks: Array = []
	if typeof(segs) == TYPE_ARRAY:
		for seg: Variant in segs:
			var r: Dictionary = _replay_one(s, seg)
			if not bool(r.get("ok", false)):
				return {"ok": false, "acks": acks, "reason": str(r.get("reason", "out_of_sync"))}
			acks.append(r["ack"])
	return {"ok": true, "acks": acks}


func _resync_body(s: Dictionary, acks: Array, reason: String) -> Dictionary:
	s["packets"] = []
	var bnd: Dictionary = _bundle(s)
	_normalize_sim(s)
	return {"acks": acks, "resync": bnd, "rejected": {"reason": reason}, "wait_ms": 0}


# ------------------------------------------------------------------ endpoints

func _h_session(b: Dictionary) -> Dictionary:
	var user: String = str(b.get("dev_user", ""))
	if user == "":
		var g: String = str(b.get("guest", ""))
		if g != "":
			user = "guest_" + g.left(16)
	if user == "":
		var tk: String = str(b.get("ticket", ""))
		user = "steam_" + (tk.sha256_text().left(16) if tk != "" else "local")
	var token: String = _new_token()
	_tokens[token] = user
	_log("session user=%s build=%s" % [user, str(b.get("build", ""))])
	return {"status": 200, "body": {"token": token, "steam_id": user, "chars": _summaries(user), "market": false, "trade": false, "dev": true,
		"terms": 0, "shop": {}, "pt": {"skins": true}, "terms_ver": 0}}


func _h_terms(b: Dictionary) -> Dictionary:
	return {"status": 200, "body": {"terms": int(b.get("v", 0)), "terms_ver": 0}}


func _h_create(user: String, b: Dictionary) -> Dictionary:
	var slot: int = int(b.get("slot", -1))
	var cls: String = str(b.get("cls", ""))
	var nm: String = NameFilter.clean(str(b.get("name", "")), Defs.NAME_MAX)
	if slot < 0 or slot >= Defs.CHAR_SLOTS:
		return {"status": 400, "body": {"error": "bad_request"}}
	if not Defs.CLASSES.has(cls):
		return {"status": 400, "body": {"error": "bad_char"}}
	if not Sim.class_open(cls):
		return {"status": 403, "body": {"error": "class_locked"}}
	if nm.length() < 1 or not NameFilter.ok(nm):
		return {"status": 400, "body": {"error": "name_bad"}}
	_leave_active(user)
	var acct: Dictionary = store.account(user)
	_ensure_chars(acct)
	if acct["chars"][slot] != null:
		return {"status": 409, "body": {"error": "slot_taken"}}
	var want: String = nm.to_lower()
	for c: Variant in acct["chars"]:
		if typeof(c) == TYPE_DICTIONARY and str(c.get("hero", {}).get("name", "")).strip_edges().to_lower() == want:
			return {"status": 409, "body": {"error": "name_taken"}}
	var state: Dictionary = Sim.new_state(_rand_seed(), cls, nm)
	state["adv"] = true
	acct["chars"][slot] = state
	acct["saved_at"] = _now()
	store.set_account(user, acct)
	_log("create slot=%d cls=%s name=%s" % [slot, cls, nm])
	var s: Dictionary = _start(user, slot, acct["chars"][slot])
	return {"status": 200, "body": _bundle(s)}


func _h_select(user: String, b: Dictionary) -> Dictionary:
	var slot: int = int(b.get("slot", -1))
	_leave_active(user)
	var acct: Dictionary = store.account(user)
	_ensure_chars(acct)
	if slot < 0 or slot >= Defs.CHAR_SLOTS or typeof(acct["chars"][slot]) != TYPE_DICTIONARY:
		return {"status": 409, "body": {"error": "no_char"}}
	var s: Dictionary = _start(user, slot, acct["chars"][slot])
	var sim: Sim = s["sim"]
	var gap: int = _now() - int(acct.get("saved_at", 0))
	if gap >= 60 and sim.offline_cap_ticks() > 0:
		sim.apply_intent({"a": "offline", "secs": gap})
	var bnd: Dictionary = _bundle(s)
	if sim.st.has("last_off"):
		sim.st.erase("last_off")
	_normalize_sim(s)
	return {"status": 200, "body": bnd}


func _h_leave(user: String) -> Dictionary:
	_drop_session(user)
	_log("leave user=%s" % user)
	return {"status": 200, "body": {"chars": _summaries(user)}}


func _h_delete(user: String, b: Dictionary) -> Dictionary:
	var slot: int = int(b.get("slot", -1))
	if _sess.has(user) and int(_sess[user]["slot"]) == slot:
		_drop_session(user)
	var acct: Dictionary = store.account(user)
	_ensure_chars(acct)
	if slot >= 0 and slot < Defs.CHAR_SLOTS:
		acct["chars"][slot] = null
		store.set_account(user, acct)
	_log("delete slot=%d" % slot)
	return {"status": 200, "body": {"chars": _summaries(user)}}


func _h_sync(user: String, b: Dictionary) -> Dictionary:
	if not _sess.has(user):
		return {"status": 409, "body": {"error": "no_char"}}
	var s: Dictionary = _sess[user]
	var r: Dictionary = _replay_list(s, b.get("segments", []))
	if not bool(r.get("ok", false)):
		_log("sync resync reason=%s" % str(r.get("reason", "")))
		return {"status": 200, "body": _resync_body(s, r["acks"], str(r.get("reason", "out_of_sync")))}
	return {"status": 200, "body": {"acks": r["acks"], "wait_ms": 0, "holds": {}, "standing": {}}}


# Pick a roll such that the client's replay (DRng.new(mix32(roll)).range_i(1,100) <= chance) succeeds.
func _winning_roll(chance: int) -> int:
	if chance >= 100:
		return 1
	if chance <= 0:
		return 0
	for r in range(1, 1000):
		if DRng.new(Sim.mix32(r)).range_i(1, 100) <= chance:
			return r
	return 0


# T0 ascension: Items.craft does rng.chance_bp(ForgeData.T0_BP) as its first rng call.
func _winning_t0_roll() -> int:
	var bp: int = int(ForgeData.T0_BP)
	for r in range(1, 1000):
		if DRng.new(Sim.mix32(r)).next() % 10000 < bp:
			return r
	return 0


func _act_item(sim: Sim, it: Dictionary) -> Variant:
	if it.has("id"):
		return sim.find_item(int(it["id"]))
	var eq: Dictionary = sim.st["hero"]["equip"]
	var sl: String = str(it.get("slot", ""))
	return eq[sl] if eq.has(sl) and eq[sl] != null else null


# Auto-craft target: client sends "want" (affix family) + "wt" (tier ceiling).
# Items.craft is pure on (rng, item, ...), so try rolls on a deep clone until the result matches.
func _winning_reroll_roll(sim: Sim, it: Dictionary) -> int:
	var want: String = str(it.get("want", ""))
	if want == "":
		return 0
	var wt: int = int(it.get("wt", 1))
	var item: Variant = _act_item(sim, it)
	if typeof(item) != TYPE_DICTIONARY:
		_log("rw: item not found id=%s" % str(it.get("id", "")))
		return 0
	var base: Dictionary = (item as Dictionary).duplicate(true)
	var key: String = str(it.get("to", ""))
	var cls: String = str(sim.st["hero"]["cls"])
	var cerr: String = Items.craft_error(base, "reroll", key, cls)
	if cerr != "":
		_log("rw: craft_error=%s key=%s" % [cerr, key])
		return 0
	var start: int = 1 + (_rng.randi() % 5999)
	for i in range(0, 6000):
		var r: int = ((start - 1 + i) % 6000) + 1
		var clone: Dictionary = base.duplicate(true)
		var res: String = Items.craft(DRng.new(Sim.mix32(r)), clone, "reroll", key, cls)
		if res == "" or res.begins_with("!"):
			continue
		if Items.pool_key(res) != want:
			continue
		if ForgeData.tier(clone, res) <= wt:
			_log("rw: hit roll=%d want=%s wt=%d res=%s" % [r, want, wt, res])
			return r
	_log("rw: not found want=%s wt=%d key=%s cls=%s" % [want, wt, key, cls])
	return 0


func _h_act(user: String, b: Dictionary) -> Dictionary:
	if not _sess.has(user):
		return {"status": 409, "body": {"error": "no_char"}}
	var s: Dictionary = _sess[user]
	var r: Dictionary = _replay_list(s, b.get("segments", []))
	if not bool(r.get("ok", false)):
		_log("act resync reason=%s" % str(r.get("reason", "")))
		return {"status": 200, "body": _resync_body(s, r["acks"], str(r.get("reason", "out_of_sync")))}
	var acks: Array = r["acks"]
	var sim: Sim = s["sim"]
	var it: Variant = b.get("intent", {})
	if typeof(it) != TYPE_DICTIONARY or not (str(it.get("a", "")) in Sim.ACT_INTENTS):
		return {"status": 200, "body": {"acks": acks, "error": "unknown", "roll": 0, "h": sim.econ_digest()}}
	if int(b.get("tick", -1)) != int(sim.st["tick"]):
		_log("act tick mismatch body=%s sim=%s" % [str(b.get("tick", -1)), str(int(sim.st["tick"]))])
		return {"status": 200, "body": _resync_body(s, acks, "tick")}
	sim.last_roll = 0
	var err: String = ""
	var roll: int = 0
	var win_roll: int = 0
	var act_a: String = str(it.get("a", ""))
	if act_a == "upgrade":
		var u_item: Variant = _act_item(sim, it)
		if typeof(u_item) == TYPE_DICTIONARY:
			win_roll = _winning_roll(Items.upgrade_chance(u_item))
	elif act_a == "forge" and str(it.get("gem", "")) == "t0":
		win_roll = _winning_t0_roll()
	elif act_a == "forge" and str(it.get("gem", "")) == "reroll" and it.has("want"):
		win_roll = _winning_reroll_roll(sim, it)
		_log("forge reroll to=%s want=%s wt=%s win=%d" % [str(it.get("to", "")), str(it.get("want", "")), str(it.get("wt", "")), win_roll])
	elif act_a == "forge":
		_log("forge gem=%s to=%s (no want)" % [str(it.get("gem", "")), str(it.get("to", ""))])
	if win_roll > 0:
		var it2: Dictionary = it.duplicate(true)
		it2["roll"] = win_roll
		var old_mode: String = sim.rare_mode
		sim.rare_mode = "client"
		err = sim.apply_intent(it2)
		sim.rare_mode = old_mode
		roll = win_roll
	else:
		err = sim.apply_intent(it)
		roll = sim.last_roll
	var out: Dictionary = {"acks": acks, "roll": roll, "error": err, "h": sim.econ_digest(), "wait_ms": 0}
	if not sim.grants.is_empty():
		_log("WARN grants after act: %s" % str(sim.grants))
		sim.grants.clear()
	_log("act %s -> err=%s roll=%d tick=%d" % [str(it.get("a", "")), err, roll, int(sim.st["tick"])])
	s["dirty"] = true
	return {"status": 200, "body": out}


func _h_resync(user: String) -> Dictionary:
	if not _sess.has(user):
		return {"status": 409, "body": {"error": "no_char"}}
	var s: Dictionary = _sess[user]
	s["packets"] = []
	_log("resync full at tick=%d" % int((s["sim"] as Sim).st["tick"]))
	var rb: Dictionary = _bundle(s)
	_normalize_sim(s)
	return {"status": 200, "body": rb}


# Exact Sigil grant for the dev console "sigils <id|effect name>" command.
func _give_sigil(sim: Sim, sid: String) -> String:
	var sg: Dictionary = {}
	if SigilData.SIGILS.has(sid):
		sg = Items.make_sigil(sid)
	elif SkillData.SUPPORTS.has(sid) or SkillData.SKILLS.has(sid):
		sg = Items.make_stone(sid)
	if sg.is_empty():
		return "unknown"
	sg["id"] = int(sim.st["next_id"])
	sim.st["next_id"] = int(sim.st["next_id"]) + 1
	var placed: bool = bool(sim.call("_stash_put", sg))
	if not placed and sim.st["inv"].size() < sim.inv_cap():
		sim.st["inv"].append(sg)
		placed = true
	if not placed:
		sim.st["next_id"] = int(sim.st["next_id"]) - 1
		return "inv_full"
	sim.recompute()
	_log("gave sigil %s id=%d" % [sid, int(sg["id"])])
	return ""


func _h_op(user: String, b: Dictionary) -> Dictionary:
	if not _sess.has(user):
		return {"status": 409, "body": {"error": "no_char"}}
	var s: Dictionary = _sess[user]
	var sim: Sim = s["sim"]
	var op_name: String = str(b.get("op", ""))
	if op_name == "dev":
		var it: Variant = b.get("intent", {})
		var derr: String = "unknown"
		if typeof(it) == TYPE_DICTIONARY:
			if str(it.get("c", "")) == "sigils" and it.has("id"):
				derr = _give_sigil(sim, str(it["id"]))
			else:
				derr = sim.apply_intent(it)
		s["dirty"] = true
		_log("dev c=%s -> err=%s" % [str(it.get("c", "")) if typeof(it) == TYPE_DICTIONARY else "?", derr])
		var out: Dictionary = _bundle(s)
		out["error"] = derr
		_normalize_sim(s)
		return {"status": 200, "body": out}
	_log("op %s (unknown)" % op_name)
	var unk: Dictionary = _bundle(s)
	unk["error"] = "unknown"
	return {"status": 200, "body": unk}


# ------------------------------------------------------------------ api

func handle(method: String, path: String, token: String, body: Variant) -> Dictionary:
	if typeof(body) != TYPE_DICTIONARY:
		body = {}
	var b: Dictionary = body
	match path:
		"/auth/session":
			return _h_session(b)
		"/auth/terms":
			return _h_terms(b)
		"/rank":
			return {"status": 200, "body": {"rows": []}}
		"/trade":
			return {"status": 200, "body": {"rows": []}}
		"/trade_price":
			return {"status": 200, "body": {"points": []}}
		"/uber_first":
			return {"status": 200, "body": {"rows": []}}
		"/shop":
			return {"status": 200, "body": {"error": "shop_closed", "shop": {}, "skins": {}, "shop_on": false}}
		"/anticheat/report":
			return {"status": 200, "body": {}}
	var user: String = str(_tokens.get(token, ""))
	if user == "":
		return {"status": 401, "body": {"error": "session"}}
	match path:
		"/char/create":
			return _h_create(user, b)
		"/char/select":
			return _h_select(user, b)
		"/char/leave":
			return _h_leave(user)
		"/char/delete":
			return _h_delete(user, b)
		"/sync":
			return _h_sync(user, b)
		"/act":
			return _h_act(user, b)
		"/resync":
			return _h_resync(user)
		"/op":
			return _h_op(user, b)
	return {"status": 404, "body": {"error": "unknown"}}


func housekeeping() -> void:
	for user: Variant in _sess.keys():
		var s: Dictionary = _sess[user]
		if bool(s.get("dirty", false)):
			_save_session(s)
			s["dirty"] = false


func import_account(_user: String, chars: Array, _account: Dictionary) -> bool:
	var acct: Dictionary = store.account("local")
	_ensure_chars(acct)
	var any: bool = false
	for i in mini(Defs.CHAR_SLOTS, chars.size()):
		if typeof(chars[i]) == TYPE_DICTIONARY and acct["chars"][i] == null:
			acct["chars"][i] = chars[i]
			any = true
	if any:
		acct["saved_at"] = _now()
		store.set_account("local", acct)
	return any
