extends RefCounted


class Fake:
	var path: String = ""

	func _init(p_path: String = "") -> void:
		path = p_path

	func _inv(_steam_id: String) -> Dictionary:
		return {"n": 1, "items": []}
