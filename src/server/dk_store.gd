extends RefCounted


var dir: String = ""
var path: String = ""
var data: Dictionary = {"accounts": {}}


func _init(p_dir: String = "") -> void:
	dir = p_dir
	path = dir.path_join("store.json")
	DirAccess.make_dir_recursive_absolute(dir)
	if FileAccess.file_exists(path):
		var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
		if typeof(parsed) == TYPE_DICTIONARY:
			data = parsed
	if typeof(data.get("accounts")) != TYPE_DICTIONARY:
		data["accounts"] = {}


func account(user: String) -> Dictionary:
	if data["accounts"].has(user) and typeof(data["accounts"][user]) == TYPE_DICTIONARY:
		return data["accounts"][user]
	return {"chars": [], "saved_at": 0}


func set_account(user: String, acct: Dictionary) -> void:
	data["accounts"][user] = acct
	flush()


func flush() -> void:
	var tmp: String = path + ".tmp"
	var f: FileAccess = FileAccess.open(tmp, FileAccess.WRITE)
	if f == null:
		return
	f.store_string(JSON.stringify(data))
	f.close()
	DirAccess.rename_absolute(tmp, path)
