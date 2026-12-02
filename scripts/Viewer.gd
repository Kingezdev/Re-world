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

# ---- Fog of war ----
const FOG_HALF := 1280.0        # fog covers -1280..+1280 m around the origin
const FOG_CELL := 8.0           # meters per fog pixel
const REVEAL_RADIUS := 120.0    # meters revealed per click (and at the start)
const REVEAL_TIME := 0.8        # seconds for a reveal to grow to full size

# ---- Smoke look (Step 5b.3) ----
const FOG_DARK := Color(0.04, 0.04, 0.07)     # thin smoke color
const FOG_LIGHT := Color(0.17, 0.16, 0.18)    # thick smoke color
const FOG_ALPHA_MIN := 0.88     # opacity of the thinnest smoke
const FOG_ALPHA_MAX := 0.98     # opacity of the thickest smoke
const SMOKE_SEED := 1337
const SMOKE_PERIOD := 48.0      # size of the smoke clouds, in fog pixels (48 = 384 m)
const SMOKE_CONTRAST := 1.6     # 1.0 = soft, 2.0 = strong cloud pattern

onready var cam: Camera2D = $Camera2D
onready var info: Label = $UI/Info

var chunk_size := 256.0
var zoom_level := 1.5
var pan_speed := 800.0
var available := {}   # Vector2(cx, cy) -> file name
var loaded := {}      # Vector2(cx, cy) -> MeshInstance2D
var holder: Node2D

var fog: Sprite
var fog_img: Image
var fog_orig: Image            # untouched copy of the smoke, used by reset
var fog_tex: ImageTexture
var base_alpha := PoolRealArray()   # starting alpha of every fog pixel
var fog_w := 0
var fog_enabled := true
var reveals := []     # growing reveals: {pos, r (final radius m), t (seconds), prev (last radius m)}
var last_reveal_us := 0


func _ready() -> void:
	cam.current = true
	cam.position = Vector2.ZERO
	cam.zoom = Vector2(zoom_level, zoom_level)

	var meta = _read_json(CHUNK_DIR + "/meta.json")
	if meta is Dictionary and meta.has("chunk"):
		chunk_size = float(meta["chunk"])

	holder = Node2D.new()
	add_child(holder)

	_make_fog()          # added after holder, so it draws on top of the buildings
	reveal_now(Vector2.ZERO, REVEAL_RADIUS)   # start area is open immediately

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


# ---------------- fog ----------------

func _make_fog() -> void:
	var t0 := OS.get_ticks_msec()
	fog_w = int(ceil(FOG_HALF * 2.0 / FOG_CELL))

	# Cloud pattern from Godot's built-in noise (runs in C++, so it is fast)
	var noise := OpenSimplexNoise.new()
	noise.seed = SMOKE_SEED
	noise.octaves = 4
	noise.period = SMOKE_PERIOD
	noise.persistence = 0.55
	var nimg: Image = noise.get_image(fog_w, fog_w)

	fog_img = Image.new()
	fog_img.create(fog_w, fog_w, false, Image.FORMAT_RGBA8)
	base_alpha.resize(fog_w * fog_w)

	nimg.lock()
	fog_img.lock()
	for y in range(fog_w):
		for x in range(fog_w):
			var n: float = nimg.get_pixel(x, y).r
			n = clamp((n - 0.5) * SMOKE_CONTRAST + 0.5, 0.0, 1.0)
			var col: Color = FOG_DARK.linear_interpolate(FOG_LIGHT, n)
			var a: float = FOG_ALPHA_MIN + (FOG_ALPHA_MAX - FOG_ALPHA_MIN) * n
			col.a = a
			fog_img.set_pixel(x, y, col)
			base_alpha[y * fog_w + x] = a
	fog_img.unlock()
	nimg.unlock()

	fog_orig = Image.new()
	fog_orig.copy_from(fog_img)

	fog_tex = ImageTexture.new()
	fog_tex.create_from_image(fog_img, Texture.FLAG_FILTER)   # filter = soft edges

	fog = Sprite.new()
	fog.texture = fog_tex
	fog.centered = false
	fog.position = Vector2(-FOG_HALF, -FOG_HALF)
	fog.scale = Vector2(FOG_CELL, FOG_CELL)
	fog.z_index = 10
	add_child(fog)
	print("Fog mask: %d x %d pixels, smoke built in %d ms" % [fog_w, fog_w, OS.get_ticks_msec() - t0])


# Clears fog inside a circle (world meters). Never raises alpha, so overlapping
# reveals can never cover anything again. The image must already be locked.
# skip_m: pixels closer than 60% of this radius are already fully clear from an
# earlier step of the same reveal, so they are not touched again.
func _clear_circle(pos: Vector2, radius_m: float, skip_m: float) -> void:
	var cx: float = (pos.x + FOG_HALF) / FOG_CELL
	var cy: float = (pos.y + FOG_HALF) / FOG_CELL
	var r: float = radius_m / FOG_CELL
	if r <= 0.0:
		return
	var inner: float = r * 0.6          # fully clear inside 60% of the radius
	var skip_px: float = skip_m / FOG_CELL * 0.6

	var x0 := int(max(floor(cx - r), 0))
	var x1 := int(min(ceil(cx + r), fog_w - 1))
	var y0 := int(max(floor(cy - r), 0))
	var y1 := int(min(ceil(cy + r), fog_w - 1))

	for y in range(y0, y1 + 1):
		for x in range(x0, x1 + 1):
			var d := Vector2(x + 0.5 - cx, y + 0.5 - cy).length()
			if d >= r or d < skip_px:
				continue
			var a: float = base_alpha[y * fog_w + x] * smoothstep(inner, r, d)
			var c := fog_img.get_pixel(x, y)
			if a < c.a:
				c.a = a
				fog_img.set_pixel(x, y, c)


# Instant reveal (used for the start area).
func reveal_now(pos: Vector2, radius_m: float) -> void:
	fog_img.lock()
	_clear_circle(pos, radius_m, 0.0)
	fog_img.unlock()
	fog_tex.set_data(fog_img)


# Animated reveal: grows from 0 to radius_m over REVEAL_TIME seconds.
func start_reveal(pos: Vector2, radius_m: float) -> void:
	reveals.append({"pos": pos, "r": radius_m, "t": 0.0, "prev": 0.0})


func _update_reveals(delta: float) -> void:
	if reveals.empty():
		return
	var t0 := OS.get_ticks_usec()
	fog_img.lock()
	for i in range(reveals.size() - 1, -1, -1):
		var rv: Dictionary = reveals[i]
		rv["t"] += delta
		var k: float = min(rv["t"] / REVEAL_TIME, 1.0)
		var e: float = 1.0 - pow(1.0 - k, 3.0)      # ease-out: fast start, slow finish
		var cur: float = rv["r"] * e
		_clear_circle(rv["pos"], cur, rv["prev"])
		rv["prev"] = cur
		if k >= 1.0:
			reveals.remove(i)
	fog_img.unlock()
	fog_tex.set_data(fog_img)
	last_reveal_us = OS.get_ticks_usec() - t0


func reset_fog() -> void:
	reveals.clear()
	fog_img.copy_from(fog_orig)
	fog_tex.set_data(fog_img)
	reveal_now(Vector2.ZERO, REVEAL_RADIUS)


# ---------------- chunks ----------------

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


# ---------------- loop and input ----------------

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
	_update_reveals(delta)
	fog.visible = fog_enabled and holder.visible
	info.text = "FPS %d | loaded %d/%d | view %d m | zoom %.2f\nFog: %s [F] | click reveals | [R] reset | growing %d | frame cost %d us" % [
		Engine.get_frames_per_second(), loaded.size(), available.size(),
		int(get_viewport_rect().size.x * zoom_level), zoom_level,
		"ON" if fog_enabled else "OFF", reveals.size(), last_reveal_us]


func _input(event: InputEvent) -> void:
	if event is InputEventMouseButton and event.pressed:
		if event.button_index == BUTTON_WHEEL_UP:
			zoom_level = max(zoom_level * 0.85, 0.05)
		elif event.button_index == BUTTON_WHEEL_DOWN:
			zoom_level = min(zoom_level * 1.15, 20.0)
		elif event.button_index == BUTTON_LEFT:
			start_reveal(get_global_mouse_position(), REVEAL_RADIUS)
		cam.zoom = Vector2(zoom_level, zoom_level)

	if event is InputEventKey and event.pressed and not event.echo:
		if event.scancode == KEY_F:
			fog_enabled = not fog_enabled
		elif event.scancode == KEY_R:
			reset_fog()
