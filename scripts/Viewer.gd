extends Node2D

const CHUNK_DIR := "res://chunks"
const PALETTE := [
	Color(0.55, 0.55, 0.55),  # 0 other
	Color(0.75, 0.45, 0.35),  # 1 residential
	Color(0.85, 0.80, 0.50),  # 2 commercial
	Color(0.65, 0.40, 0.80),  # 3 worship
	Color(0.45, 0.55, 0.75),  # 4 civic
]
const MARGIN_CHUNKS := 1        # extra ring of chunks kept around the view
const LOADS_PER_FRAME := 2      # spreads loading over frames to avoid hitches
const MAX_VIEW_WIDTH := 3000.0  # zoomed out beyond this, hide buildings

onready var cam: Camera2D = $Camera2D
onready var info: Label = $UI/Info

var chunk_size := 256.0
var zoom_level := 1.5
var pan_speed := 800.0
var available := {}   # Vector2(cx, cy) -> file name
var loaded := {}      # Vector2(cx, cy) -> MeshInstance2D
var holder: Node2D


func _ready() -> void:
	cam.current = true
	cam.position = Vector2.ZERO
	cam.zoom = Vector2(zoom_level, zoom_level)

	var meta = _read_json(CHUNK_DIR + "/meta.json")
	if meta is Dictionary and meta.has("chunk"):
		chunk_size = float(meta["chunk"])

	holder = Node2D.new()
	add_child(holder)

	var dir := Directory.new()
	if dir.open(CHUNK_DIR) != OK:
		print("Cannot open ", CHUNK_DIR)
		return
	dir.list_dir_begin(true, true)
	var f := dir.get_next()
	while f != "":
		if f.ends_with(".json") and f != "meta.json":
			var parts := f.get_basename().split("_")
			available[Vector2(int(parts[0]), int(parts[1]))] = f
		f = dir.get_next()
	dir.list_dir_end()
	print("Found %d chunk files" % available.size())


func _update_chunks() -> void:
	var view_w := get_viewport_rect().size.x * zoom_level
	holder.visible = view_w <= MAX_VIEW_WIDTH
	if not holder.visible:
		return

	var half := get_viewport_rect().size * zoom_level * 0.5
	var m := Vector2(MARGIN_CHUNKS, MARGIN_CHUNKS)
	var min_c := ((cam.position - half) / chunk_size).floor() - m
	var max_c := ((cam.position + half) / chunk_size).floor() + m

	# unload chunks that left the range
	for key in loaded.keys():
		if key.x < min_c.x or key.x > max_c.x or key.y < min_c.y or key.y > max_c.y:
			loaded[key].queue_free()
			loaded.erase(key)

	# load missing chunks, a few per frame
	var budget := LOADS_PER_FRAME
	for cx in range(int(min_c.x), int(max_c.x) + 1):
		for cy in range(int(min_c.y), int(max_c.y) + 1):
			var key := Vector2(cx, cy)
			if available.has(key) and not loaded.has(key):
				_load_chunk(key)
				budget -= 1
				if budget <= 0:
					return


func _load_chunk(key: Vector2) -> void:
	var data = _read_json(CHUNK_DIR + "/" + available[key])
	if not (data is Dictionary):
		return

	var flat: Array = data["v"]
	var verts := PoolVector2Array()
	for k in range(0, flat.size(), 2):
		verts.append(Vector2(flat[k], flat[k + 1]))

	var cols := PoolColorArray()
	for v in data["c"]:                      # v = category + 10 * variant (Step 5a)
		var code := int(v)
		var base: Color = PALETTE[code % 10]
		var f := 0.88 + 0.035 * float(int(code / 10))
		cols.append(Color(base.r * f, base.g * f, base.b * f))

	var idx := PoolIntArray()
	for t in data["i"]:
		idx.append(int(t))

	var arr := []
	arr.resize(Mesh.ARRAY_MAX)
	arr[Mesh.ARRAY_VERTEX] = verts
	arr[Mesh.ARRAY_COLOR] = cols
	arr[Mesh.ARRAY_INDEX] = idx
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)

	var mi := MeshInstance2D.new()
	mi.mesh = mesh
	mi.position = key * chunk_size
	holder.add_child(mi)
	loaded[key] = mi


func _read_json(path: String):
	var file := File.new()
	if file.open(path, File.READ) != OK:
		return null
	var res := JSON.parse(file.get_as_text())
	file.close()
	return res.result


func _process(delta: float) -> void:
	var dir := Vector2.ZERO
	if Input.is_key_pressed(KEY_W) or Input.is_key_pressed(KEY_UP):
		dir.y -= 1
	if Input.is_key_pressed(KEY_S) or Input.is_key_pressed(KEY_DOWN):
		dir.y += 1
	if Input.is_key_pressed(KEY_A) or Input.is_key_pressed(KEY_LEFT):
		dir.x -= 1
	if Input.is_key_pressed(KEY_D) or Input.is_key_pressed(KEY_RIGHT):
		dir.x += 1
	cam.position += dir.normalized() * pan_speed * zoom_level * delta
	_update_chunks()
	info.text = "FPS %d | loaded %d/%d | view %d m | zoom %.2f" % [
		Engine.get_frames_per_second(), loaded.size(), available.size(),
		int(get_viewport_rect().size.x * zoom_level), zoom_level]


func _input(event: InputEvent) -> void:
	if event is InputEventMouseButton and event.pressed:
		if event.button_index == BUTTON_WHEEL_UP:
			zoom_level = max(zoom_level * 0.85, 0.05)
		elif event.button_index == BUTTON_WHEEL_DOWN:
			zoom_level = min(zoom_level * 1.15, 20.0)
		cam.zoom = Vector2(zoom_level, zoom_level)
