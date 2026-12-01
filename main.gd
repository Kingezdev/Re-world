extends Node2D

var building_count := 5000
const WORLD_SIZE := 8000.0
const CHUNK := 256.0
const MIN_SIZE := 8.0
const MAX_SIZE := 30.0

onready var cam: Camera2D = $Camera2D
onready var info: Label = $UI/Info

var holder: Node2D
var chunked := true
var pan_speed := 800.0
var zoom_level := 1.0

var palette := [
	Color(0.75, 0.45, 0.35),
	Color(0.45, 0.55, 0.75),
	Color(0.85, 0.80, 0.50),
	Color(0.55, 0.55, 0.55),
]

func _ready() -> void:
	randomize()
	cam.position = Vector2(WORLD_SIZE / 2, WORLD_SIZE / 2)
	cam.current = true
	build_city(building_count)

func build_city(count: int) -> void:
	if holder:
		holder.queue_free()
	holder = Node2D.new()
	add_child(holder)

	# Group quads by chunk (or into one group when not chunked)
	var groups := {}
	for n in range(count):
		var center := Vector2(randf() * WORLD_SIZE, randf() * WORLD_SIZE)
		var key := Vector2.ZERO
		if chunked:
			key = Vector2(floor(center.x / CHUNK), floor(center.y / CHUNK))
		if not groups.has(key):
			groups[key] = {"v": [], "c": [], "i": []}
		_add_quad(
			groups[key],
			center - key * CHUNK,   # chunk-local position
			rand_range(MIN_SIZE, MAX_SIZE),
			rand_range(MIN_SIZE, MAX_SIZE),
			randf() * PI,
			palette[randi() % palette.size()]
		)

	# One mesh per group
	for key in groups.keys():
		var g = groups[key]
		var arr := []
		arr.resize(Mesh.ARRAY_MAX)
		arr[Mesh.ARRAY_VERTEX] = PoolVector2Array(g.v)
		arr[Mesh.ARRAY_COLOR] = PoolColorArray(g.c)
		arr[Mesh.ARRAY_INDEX] = PoolIntArray(g.i)
		var mesh := ArrayMesh.new()
		mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
		var mi := MeshInstance2D.new()
		mi.mesh = mesh
		mi.position = key * CHUNK
		holder.add_child(mi)

	print("Meshes created: %d" % groups.size())

func _add_quad(g: Dictionary, center: Vector2, w: float, h: float, angle: float, col: Color) -> void:
	var base: int = g.v.size()
	var corners := [
		Vector2(-w, -h) / 2.0,
		Vector2(w, -h) / 2.0,
		Vector2(w, h) / 2.0,
		Vector2(-w, h) / 2.0,
	]
	for c in corners:
		g.v.append(center + c.rotated(angle))
		g.c.append(col)
	g.i.append_array([base, base + 1, base + 2, base, base + 2, base + 3])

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

	info.text = "FPS: %d\nBuildings: %d\nZoom: %.2f\nMode: %s  [C] toggle\n[1] 1k  [2] 5k  [3] 20k  [4] 50k\nWASD pan, wheel zoom" % [
		Engine.get_frames_per_second(), building_count, zoom_level,
		"CHUNKED" if chunked else "SINGLE MESH"
	]

func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventMouseButton and event.pressed:
		if event.button_index == BUTTON_WHEEL_UP:
			zoom_level = max(zoom_level * 0.85, 0.05)
		elif event.button_index == BUTTON_WHEEL_DOWN:
			zoom_level = min(zoom_level * 1.15, 20.0)
		cam.zoom = Vector2(zoom_level, zoom_level)

	if event is InputEventKey and event.pressed:
		match event.scancode:
			KEY_1: _rebuild(1000)
			KEY_2: _rebuild(5000)
			KEY_3: _rebuild(20000)
			KEY_4: _rebuild(50000)
			KEY_C:
				chunked = not chunked
				_rebuild(building_count)

func _rebuild(count: int) -> void:
	building_count = count
	var t := OS.get_ticks_msec()
	build_city(count)
	print("Built %d buildings in %d ms (chunked=%s)" % [count, OS.get_ticks_msec() - t, str(chunked)])
