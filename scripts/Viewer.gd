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
const REVEAL_RADIUS := 120.0    # meters revealed at the start (and by Shift+click)
const REVEAL_TIME := 0.8        # seconds for a reveal to grow to full size
# Where the player starts, in meters from the data center (x: east is +, west is -;
# y: south is +, north is -). Keep both numbers between -850 and 850.
const START_POS := Vector2(-500.0, 0.0)

# ---- Unlocking (Step 5b.5a) ----
# category id -> meters of fog cleared when that building is unlocked
const UNLOCK_RADIUS = {1: 50.0, 2: 90.0, 3: 140.0, 4: 160.0}
const CLICK_TOLERANCE_PX := 4.0   # how far outside a building a click still counts

# ---- Resources (Step 6a) ----
const START_COINS := 30.0
# category id -> coins to unlock
const UNLOCK_COST = {1: 10.0, 2: 60.0, 3: 150.0, 4: 250.0}
# category id -> coins earned per second once unlocked
const INCOME = {1: 0.2, 2: 2.0, 3: 3.0, 4: 5.0}

# ---- Bulk unlock (Step 6c, all categories since 6e) ----
const BULK_MAX := 500           # most buildings one U press can unlock
const BULK_PASSES := 20         # how many times it re-scans as the clear area grows
const REVEALED_ALPHA := 0.5     # a fog pixel below this opacity counts as "revealed"
# false = nearest to the screen center first, whatever it costs (cheap houses and
#         expensive buildings mix, and unaffordable ones are skipped);
# true  = most expensive category first, then nearest (big buildings get bought
#         before coins go on houses).
const BULK_EXPENSIVE_FIRST := false

# ---- Paid scouting (Step 6d) ----
# Scout cost = (SCOUT_BASE + SCOUT_INCOME_SECONDS * income) * SCOUT_GROWTH ^ scouts_done
# so the price follows your economy: it is always about SCOUT_INCOME_SECONDS seconds of
# your income (plus the base), and each scout makes the next one more expensive.
const SCOUT_BASE := 15.0            # flat part of the price (what you pay with no income)
const SCOUT_INCOME_SECONDS := 45.0  # seconds of income added to the price
const SCOUT_GROWTH := 1.25          # price multiplier per scout already done
const SCOUT_MULT_CAP := 30.0        # the growth multiplier never goes above this
const BRIDGE_RADIUS := 60.0     # meters of smoke cleared by each corridor circle
const BRIDGE_STEP := 40.0       # distance between corridor circles

# ---- Saving (Step 6b) ----
const SAVE_PATH := "user://save.json"
const SAVE_VERSION := 1
const AUTOSAVE_SECS := 10.0

# ---- Smoke look (Step 5b.3) ----
const FOG_DARK := Color(0.04, 0.04, 0.07)     # thin smoke color
const FOG_LIGHT := Color(0.17, 0.16, 0.18)    # thick smoke color
const FOG_ALPHA_MIN := 0.88     # opacity of the thinnest smoke
const FOG_ALPHA_MAX := 0.98     # opacity of the thickest smoke
const SMOKE_SEED := 1337
const SMOKE_PERIOD := 48.0      # size of the smoke clouds, in fog pixels (48 = 384 m)
const SMOKE_CONTRAST := 1.6     # 1.0 = soft, 2.0 = strong cloud pattern

# ---- HUD panel (Step 6f) ----
const HUD_SCALE := 1.25                       # 1.0 = default text size, 1.5 = bigger
const HUD_MIN_WIDTH := 360.0                  # panel width before scaling (stops jittering)
const HUD_BG := Color(0.05, 0.05, 0.08, 0.80)
const HUD_BORDER := Color(0.35, 0.35, 0.42)   # normal border
const HUD_BORDER_WARN := Color(1.0, 0.6, 0.15)  # border when stuck
const HUD_GOLD := Color(1.0, 0.85, 0.3)       # coins
const HUD_TEXT := Color(0.85, 0.85, 0.88)     # normal text
const HUD_DIM := Color(0.6, 0.6, 0.65)        # quiet text
const HUD_GOOD := Color(0.5, 0.9, 0.55)       # everything unlocked
const HUD_WARN := Color(1.0, 0.65, 0.2)       # stuck, can afford to scout
const HUD_BAD := Color(1.0, 0.4, 0.35)        # stuck, cannot afford to scout

onready var cam: Camera2D = $Camera2D
onready var info: Label = $UI/Info
onready var ui: CanvasLayer = $UI

var chunk_size := 256.0
var zoom_level := 1.5
var pan_speed := 800.0
var available := {}   # Vector2(cx, cy) -> file name
var loaded := {}      # Vector2(cx, cy) -> MeshInstance2D
var buildings := {}   # Vector2(cx, cy) -> Array of building dicts (loaded chunks only)
var holder: Node2D

var unlocked := {}    # building id -> {pos: Vector2, r: float, t: int}
var coins := START_COINS
var income := 0.0     # coins per second, recalculated whenever unlocked changes
var status := "Click any house, shop, worship or civic building inside the clear area"
var save_timer := 0.0

var spots := []       # every unlockable building in the data: {id, pos, t}
var bridges := []     # extra cleared circles opened by scouting: {pos, r}
var scouts := 0       # how many times the player has scouted (raises the price)
var last_pos := START_POS   # where the player last unlocked something (corridor start)
var check_stall := true     # true = run the "is the player stuck?" check soon
var stalled := false        # true = no unlockable building in clear ground
var all_done := false       # true = every unlockable building in the data is unlocked
var stall_target = null     # {id, pos} nearest unlockable building under the smoke
var reach_counts := {1: 0, 2: 0, 3: 0, 4: 0}   # not-yet-unlocked buildings in clear ground, per category
var reach_near := {}        # category -> position of the one nearest your last unlock

var fog: Sprite
var fog_img: Image
var fog_orig: Image            # untouched copy of the smoke, used by reset
var fog_tex: ImageTexture
var base_alpha := PoolRealArray()   # starting alpha of every fog pixel
var fog_w := 0
var fog_enabled := true
var reveals := []     # growing reveals: {pos, r (final radius m), t (seconds), prev (last radius m)}
var last_reveal_us := 0

# HUD panel pieces (Step 6f)
var hud: PanelContainer
var hud_style: StyleBoxFlat
var hud_coins: Label
var hud_unlocked: Label
var hud_reach: Label
var hud_scout: Label
var hud_state := -1     # which scout-line look is showing (so colors change only when needed)

# ---- Roof textures (Step 7a.3) ----
const USE_TEXTURES := true                    # set false to compare FPS with flat colors
const ATLAS_PATH := "res://art/atlas.png"
var atlas_tex: Texture = null


func _ready() -> void:
	cam.current = true
	cam.position = START_POS
	cam.zoom = Vector2(zoom_level, zoom_level)

	var meta = _read_json(CHUNK_DIR + "/meta.json")
	if meta is Dictionary and meta.has("chunk"):
		chunk_size = float(meta["chunk"])

	holder = Node2D.new()
	add_child(holder)

	_make_fog()          # added after holder, so it draws on top of the buildings
	_make_hud()          # panel with coins, income and the scout line
	reveal_now(START_POS, REVEAL_RADIUS)   # start area is open immediately
	load_game()          # if a save exists, restore coins and unlocked buildings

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
	_build_spots()


# Reads every chunk once and remembers where each unlockable building is, so
# the stall check can look beyond the chunks that happen to be loaded.
func _build_spots() -> void:
	var t0 := OS.get_ticks_msec()
	spots.clear()
	for key in available:
		var data = _read_json(CHUNK_DIR + "/" + available[key])
		if not (data is Dictionary):
			continue
		var org: Vector2 = key * chunk_size
		for b in data["b"]:
			if b.has("d") or not UNLOCK_RADIUS.has(int(b["t"])):
				continue
			var bb: Array = b["bb"]
			var c := org + Vector2((bb[0] + bb[2]) * 0.5, (bb[1] + bb[3]) * 0.5)
			spots.append({"id": str(b["id"]), "pos": c, "t": int(b["t"])})
	print("Indexed %d unlockable buildings in %d ms" % [spots.size(), OS.get_ticks_msec() - t0])


# ---------------- HUD panel (Step 6f) ----------------

# Builds the panel in code: no scene edits needed. Every piece ignores the
# mouse, so clicking under the panel still unlocks buildings.
func _make_hud() -> void:
	hud = PanelContainer.new()
	hud.rect_position = Vector2(8, 8)
	hud.rect_scale = Vector2(HUD_SCALE, HUD_SCALE)
	hud.rect_min_size = Vector2(HUD_MIN_WIDTH, 0)
	hud.mouse_filter = Control.MOUSE_FILTER_IGNORE

	hud_style = StyleBoxFlat.new()
	hud_style.bg_color = HUD_BG
	hud_style.border_color = HUD_BORDER
	hud_style.set_border_width_all(2)
	hud_style.set_corner_radius_all(6)
	hud_style.content_margin_left = 12.0
	hud_style.content_margin_right = 12.0
	hud_style.content_margin_top = 8.0
	hud_style.content_margin_bottom = 8.0
	hud.add_stylebox_override("panel", hud_style)

	var box := VBoxContainer.new()
	box.mouse_filter = Control.MOUSE_FILTER_IGNORE
	hud.add_child(box)

	hud_coins = _hud_label(box, HUD_GOLD)
	hud_unlocked = _hud_label(box, HUD_TEXT)
	hud_reach = _hud_label(box, HUD_DIM)
	hud_scout = _hud_label(box, HUD_DIM)

	ui.add_child(hud)


func _hud_label(parent: Node, col: Color) -> Label:
	var l := Label.new()
	l.add_color_override("font_color", col)
	l.mouse_filter = Control.MOUSE_FILTER_IGNORE
	parent.add_child(l)
	return l


# Runs every frame. Setting a label to the same text it already has is free,
# and colors only change when the "look" changes.
func _update_hud() -> void:
	hud_coins.text = "COINS %d    +%.1f/s" % [int(coins), income]
	hud_unlocked.text = "Unlocked: %d" % unlocked.size()
	hud_reach.text = "In reach: %s" % _reach_text()

	# 0 normal, 1 all done, 2 stuck and can afford to scout, 3 stuck and cannot afford it
	var state := 0
	var cost := scout_cost()
	if all_done:
		state = 1
		hud_scout.text = "Every unlockable building here is unlocked"
	elif stalled:
		if coins >= cost:
			state = 2
			hud_scout.text = "STUCK: press [G] to scout for %d coins" % int(cost)
		else:
			state = 3
			hud_scout.text = "STUCK: scouting costs %d, you have %d" % [int(cost), int(coins)]
	else:
		hud_scout.text = "Scout [G]: %d coins (only when stuck)" % int(cost)

	if state != hud_state:
		hud_state = state
		var col := HUD_DIM
		var border := HUD_BORDER
		if state == 1:
			col = HUD_GOOD
		elif state == 2:
			col = HUD_WARN
			border = HUD_BORDER_WARN
		elif state == 3:
			col = HUD_BAD
			border = HUD_BORDER_WARN
		hud_scout.add_color_override("font_color", col)
		hud_style.border_color = border

	# keep the debug text just under the panel, whatever size the panel is
	info.rect_position = Vector2(8, 8 + hud.rect_size.y * HUD_SCALE + 8)


# ---------------- saving (Step 6b) ----------------

# Writes coins, the unlocked list, scouting corridors and the scout count.
# The fog is not saved: it is rebuilt from the unlocked list on load.
func save_game() -> void:
	var ul := {}
	for id in unlocked:
		var u: Dictionary = unlocked[id]
		ul[id] = {"x": u["pos"].x, "y": u["pos"].y, "r": u["r"], "t": u["t"]}
	var bl := []
	for br in bridges:
		bl.append({"x": br["pos"].x, "y": br["pos"].y, "r": br["r"]})
	var data := {"version": SAVE_VERSION, "coins": coins, "unlocked": ul, "bridges": bl, "scouts": scouts}
	var file := File.new()
	if file.open(SAVE_PATH, File.WRITE) != OK:
		status = "Save failed: cannot write " + SAVE_PATH
		return
	file.store_string(JSON.print(data))
	file.close()
	save_timer = 0.0


# Returns true if a save was found and restored. A missing or damaged save
# leaves the current game untouched. Older saves without corridors still load.
func load_game() -> bool:
	var file := File.new()
	if not file.file_exists(SAVE_PATH):
		return false
	if file.open(SAVE_PATH, File.READ) != OK:
		status = "Load failed: cannot read " + SAVE_PATH
		return false
	var res := JSON.parse(file.get_as_text())
	file.close()
	if not (res.result is Dictionary):
		status = "Load failed: save file is damaged"
		return false
	var data: Dictionary = res.result
	if not (data.has("coins") and data.has("unlocked") and data["unlocked"] is Dictionary):
		status = "Load failed: save file is missing data"
		return false

	var ul := {}
	for id in data["unlocked"]:
		var u = data["unlocked"][id]
		if not (u is Dictionary and u.has("x") and u.has("y") and u.has("r") and u.has("t")):
			continue
		if not INCOME.has(int(u["t"])):
			continue
		ul[str(id)] = {"pos": Vector2(float(u["x"]), float(u["y"])), "r": float(u["r"]), "t": int(u["t"])}

	var bl := []
	if data.has("bridges") and data["bridges"] is Array:
		for br in data["bridges"]:
			if br is Dictionary and br.has("x") and br.has("y") and br.has("r"):
				bl.append({"pos": Vector2(float(br["x"]), float(br["y"])), "r": float(br["r"])})

	unlocked = ul
	bridges = bl
	coins = float(data["coins"])
	scouts = int(data["scouts"]) if data.has("scouts") else 0

	# the unlocked building farthest from the start is the best guess for "the edge"
	last_pos = START_POS
	var far := -1.0
	for uid in unlocked:
		var dd: float = unlocked[uid]["pos"].distance_squared_to(START_POS)
		if dd > far:
			far = dd
			last_pos = unlocked[uid]["pos"]

	_recalc_income()
	rebuild_fog()
	check_stall = true
	status = "Loaded save: %d unlocked, %d coins" % [unlocked.size(), int(coins)]
	return true


# Also saves when the window is closed.
func _notification(what: int) -> void:
	if what == MainLoop.NOTIFICATION_WM_QUIT_REQUEST:
		save_game()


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


# Instant reveal (used for the start area and for rebuilding).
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


# Full reset: smoke back, nothing unlocked, start coins, only the start area open.
# Also overwrites the save, so a reset is permanent.
func reset_fog() -> void:
	unlocked.clear()
	bridges.clear()
	scouts = 0
	last_pos = START_POS
	coins = START_COINS
	_recalc_income()
	rebuild_fog()
	save_game()
	check_stall = true
	status = "Reset (save overwritten)"


# Rebuilds the fog from scratch using only START_POS, the unlocked list and the
# scouting corridors. Loading a save calls this.
func rebuild_fog() -> void:
	reveals.clear()
	fog_img.copy_from(fog_orig)
	fog_img.lock()
	_clear_circle(START_POS, REVEAL_RADIUS, 0.0)
	for id in unlocked:
		var u: Dictionary = unlocked[id]
		_clear_circle(u["pos"], u["r"], 0.0)
	for br in bridges:
		_clear_circle(br["pos"], br["r"], 0.0)
	fog_img.unlock()
	fog_tex.set_data(fog_img)


# ---------------- resources ----------------

func _recalc_income() -> void:
	income = 0.0
	for id in unlocked:
		income += INCOME[int(unlocked[id]["t"])]


# ---------------- unlocking ----------------

# True if a world point sits inside an area that is already (nearly) clear.
func _is_revealed(p: Vector2) -> bool:
	if p.distance_to(START_POS) <= REVEAL_RADIUS * 0.8:
		return true
	for id in unlocked:
		var u: Dictionary = unlocked[id]
		if p.distance_to(u["pos"]) <= u["r"] * 0.8:
			return true
	for br in bridges:
		if p.distance_to(br["pos"]) <= br["r"] * 0.8:
			return true
	return false


# Returns {b: building dict, org: chunk origin} for the interactable building
# closest to world point p (within a small click tolerance), or null.
# Uses the exported bounding boxes.
func _find_building(p: Vector2):
	var tol: float = CLICK_TOLERANCE_PX * zoom_level   # tolerance in meters
	var key := (p / chunk_size).floor()
	if not buildings.has(key):
		return null
	var org: Vector2 = key * chunk_size
	var local := p - org
	var best = null
	var best_d: float = INF
	for b in buildings[key]:
		if b.has("d"):
			continue                          # decoration marker, not interactable
		if not UNLOCK_RADIUS.has(int(b["t"])):
			continue                          # "other" buildings are scenery
		var bb: Array = b["bb"]
		if local.x < bb[0] - tol or local.x > bb[2] + tol:
			continue
		if local.y < bb[1] - tol or local.y > bb[3] + tol:
			continue
		var c := Vector2((bb[0] + bb[2]) * 0.5, (bb[1] + bb[3]) * 0.5)
		var d: float = local.distance_to(c)
		if d < best_d:
			best_d = d
			best = {"b": b, "org": org}
	return best


func try_unlock(p: Vector2) -> void:
	var hit = _find_building(p)
	if hit == null:
		status = "No unlockable building there"
		return
	var b: Dictionary = hit["b"]
	var id: String = str(b["id"])
	if unlocked.has(id):
		status = "%s is already unlocked" % id
		return
	var bb: Array = b["bb"]
	var center: Vector2 = hit["org"] + Vector2((bb[0] + bb[2]) * 0.5, (bb[1] + bb[3]) * 0.5)
	if not _is_revealed(center):
		status = "%s is still under the smoke: unlock something closer first" % id
		return
	var cat: int = int(b["t"])
	var cost: float = UNLOCK_COST[cat]
	if coins < cost:
		status = "Not enough coins: %s costs %d, you have %d" % [id, int(cost), int(coins)]
		return
	coins -= cost
	var r: float = UNLOCK_RADIUS[cat]
	unlocked[id] = {"pos": center, "r": r, "t": cat}
	_recalc_income()
	start_reveal(center, r)
	last_pos = center
	check_stall = true
	status = "Unlocked %s (category %d) for %d coins. Total unlocked: %d" % [id, cat, int(cost), unlocked.size()]


# ---------------- bulk unlock (Step 6c, all categories since 6e) ----------------

# fog_img must be locked. A building counts as revealed when the fog at its
# center is mostly clear (this is the fast version of _is_revealed).
func _pixel_revealed(p: Vector2) -> bool:
	var px := int(floor((p.x + FOG_HALF) / FOG_CELL))
	var py := int(floor((p.y + FOG_HALF) / FOG_CELL))
	if px < 0 or py < 0 or px >= fog_w or py >= fog_w:
		return false
	return fog_img.get_pixel(px, py).a < REVEALED_ALPHA


func _by_dist(a: Dictionary, b: Dictionary) -> bool:
	return a["d"] < b["d"]


func _cheapest_cost() -> float:
	var m := INF
	for k in UNLOCK_COST:
		m = min(m, UNLOCK_COST[k])
	return m


# Unlocks every unlockable building (any category) that is on screen, in clear
# ground and affordable. Order: see BULK_EXPENSIVE_FIRST. A building you cannot
# afford is skipped and cheaper ones after it are still bought. Repeats as the
# clear area grows (still only on screen) until coins run out, nothing new is
# reachable, or BULK_MAX is hit.
func bulk_unlock() -> void:
	var min_cost := _cheapest_cost()
	var half := get_viewport_rect().size * zoom_level * 0.5
	var view := Rect2(cam.position - half, half * 2.0)
	var added := 0
	var spent := 0.0
	var counts := {1: 0, 2: 0, 3: 0, 4: 0}
	var blocked := 0              # in reach and on screen, but too expensive right now
	var blocked_cost := INF       # cheapest of those

	fog_img.lock()
	for pass_i in range(BULK_PASSES):
		var cands := []
		for key in buildings:
			var org: Vector2 = key * chunk_size
			for b in buildings[key]:
				if b.has("d"):
					continue
				var cat := int(b["t"])
				if not UNLOCK_COST.has(cat):
					continue
				var id := str(b["id"])
				if unlocked.has(id):
					continue
				var bb: Array = b["bb"]
				var c := org + Vector2((bb[0] + bb[2]) * 0.5, (bb[1] + bb[3]) * 0.5)
				if not view.has_point(c):
					continue
				var d: float = c.distance_squared_to(cam.position)
				if BULK_EXPENSIVE_FIRST:
					d -= UNLOCK_COST[cat] * 100000000.0
				cands.append({"id": id, "pos": c, "d": d, "t": cat})
		cands.sort_custom(self, "_by_dist")

		var pass_added := 0
		blocked = 0
		blocked_cost = INF
		for cd in cands:
			if added >= BULK_MAX:
				break
			if not _pixel_revealed(cd["pos"]):
				continue
			var t: int = cd["t"]
			var cost: float = UNLOCK_COST[t]
			if coins < cost:
				blocked += 1
				blocked_cost = min(blocked_cost, cost)
				continue
			coins -= cost
			spent += cost
			unlocked[cd["id"]] = {"pos": cd["pos"], "r": UNLOCK_RADIUS[t], "t": t}
			_clear_circle(cd["pos"], UNLOCK_RADIUS[t], 0.0)
			last_pos = cd["pos"]
			counts[t] += 1
			added += 1
			pass_added += 1
		if pass_added == 0 or coins < min_cost or added >= BULK_MAX:
			break
	fog_img.unlock()
	fog_tex.set_data(fog_img)

	if added > 0:
		_recalc_income()
		save_game()
		check_stall = true
		status = "Bulk unlocked %d (%d houses, %d shops, %d worship, %d civic) for %d coins. Total unlocked: %d" % [
			added, counts[1], counts[2], counts[3], counts[4], int(spent), unlocked.size()]
		if blocked > 0:
			status += " | %d more in reach cost more than you have" % blocked
	elif blocked > 0:
		status = "Not enough coins: %d buildings on screen are in reach, the cheapest costs %d and you have %d" % [blocked, int(blocked_cost), int(coins)]
	elif coins < min_cost:
		status = "Not enough coins: the cheapest unlock costs %d, you have %d" % [int(min_cost), int(coins)]
	else:
		status = _bulk_empty_message()


# Explains why U found nothing on screen, using the counts from the last stall check.
func _bulk_empty_message() -> String:
	var total: int = reach_counts[1] + reach_counts[2] + reach_counts[3] + reach_counts[4]
	if total == 0:
		return "Nothing to bulk unlock: no unlockable buildings in the clear area"
	var best = null
	var best_d: float = INF
	for t in reach_near:
		var d: float = reach_near[t].distance_squared_to(cam.position)
		if d < best_d:
			best_d = d
			best = reach_near[t]
	return "%d unlockable buildings are in the clear area but not on screen (%s). Nearest at (%d, %d) m: pan there and press U" % [total, _reach_text(), int(best.x), int(best.y)]


# ---------------- paid scouting (Step 6d) ----------------

# Price of the next scout: follows your income, grows with every scout done.
func scout_cost() -> float:
	var mult: float = min(pow(SCOUT_GROWTH, float(scouts)), SCOUT_MULT_CAP)
	return ceil((SCOUT_BASE + SCOUT_INCOME_SECONDS * income) * mult)


func _reach_text() -> String:
	return "%d houses, %d shops, %d worship, %d civic" % [reach_counts[1], reach_counts[2], reach_counts[3], reach_counts[4]]


# Runs once the fog animation has finished. Counts the not-yet-unlocked
# buildings that sit in clear ground (per category) and works out whether the
# player is stuck (none at all) and which building a scout would head for.
# It never opens anything by itself.
# (Not being able to afford a reachable building is NOT a stall: income pays for it.)
func _check_stall() -> void:
	check_stall = false
	stalled = false
	all_done = false
	stall_target = null
	reach_counts = {1: 0, 2: 0, 3: 0, 4: 0}
	reach_near = {}
	var near_d := {}
	var best = null
	var best_d: float = INF

	fog_img.lock()
	for s in spots:
		if unlocked.has(s["id"]):
			continue
		var t: int = s["t"]
		var d: float = s["pos"].distance_squared_to(last_pos)
		if _pixel_revealed(s["pos"]):
			reach_counts[t] += 1
			if not near_d.has(t) or d < near_d[t]:
				near_d[t] = d
				reach_near[t] = s["pos"]
		elif d < best_d:
			best_d = d
			best = s
	fog_img.unlock()

	var total: int = reach_counts[1] + reach_counts[2] + reach_counts[3] + reach_counts[4]
	if total > 0:
		return
	if best == null:
		all_done = true
		return
	stalled = true
	stall_target = best


# The G key. Only works when the player is stuck, so coins are never wasted.
func scout() -> void:
	if not reveals.empty():
		status = "Wait for the smoke to finish clearing"
		return
	if check_stall:
		_check_stall()
	if all_done:
		status = "Nothing left to scout: every unlockable building here is unlocked"
		return
	if not stalled:
		status = "No need to scout: in the clear area there are still %s to unlock" % _reach_text()
		return
	var cost := scout_cost()
	if coins < cost:
		status = "Not enough coins to scout: it costs %d, you have %d" % [int(cost), int(coins)]
		return
	coins -= cost
	scouts += 1
	var dist := last_pos.distance_to(stall_target["pos"])
	_open_corridor(stall_target["pos"])
	check_stall = true
	save_game()
	status = "Scouted %d m toward %s for %d coins. Next scout will cost about %d" % [int(dist), stall_target["id"], int(cost), int(scout_cost())]


func _open_corridor(target: Vector2) -> void:
	var dist := last_pos.distance_to(target)
	var steps := int(max(ceil(dist / BRIDGE_STEP), 1.0))
	for i in range(1, steps + 1):
		var p := last_pos.linear_interpolate(target, float(i) / float(steps))
		bridges.append({"pos": p, "r": BRIDGE_RADIUS})
		start_reveal(p, BRIDGE_RADIUS)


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
			buildings.erase(key)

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

	# Atlas UVs from the exporter (Step 7a.2): flat u, v, u, v, ...
	var use_tex := false
	var uvs := PoolVector2Array()
	if USE_TEXTURES and data.has("u"):
		if atlas_tex == null:
			atlas_tex = load(ATLAS_PATH)
		if atlas_tex != null:
			var uflat: Array = data["u"]
			if uflat.size() == flat.size():
				for k in range(0, uflat.size(), 2):
					uvs.append(Vector2(uflat[k], uflat[k + 1]))
				use_tex = true

	var arr := []
	arr.resize(Mesh.ARRAY_MAX)
	arr[Mesh.ARRAY_VERTEX] = verts
	arr[Mesh.ARRAY_COLOR] = cols
	arr[Mesh.ARRAY_INDEX] = idx
	if use_tex:
		arr[Mesh.ARRAY_TEX_UV] = uvs
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)

	var mi := MeshInstance2D.new()
	mi.mesh = mesh
	if use_tex:
		mi.texture = atlas_tex
	mi.position = key * chunk_size
	holder.add_child(mi)
	loaded[key] = mi
	buildings[key] = data["b"]               # kept for click tests (Step 5b.5a)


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
	coins += income * delta
	save_timer += delta
	if save_timer >= AUTOSAVE_SECS:
		save_game()
	_update_chunks()
	_update_reveals(delta)
	if check_stall and reveals.empty():
		_check_stall()
	fog.visible = fog_enabled and holder.visible
	_update_hud()
	var mp := get_global_mouse_position()
	info.text = "%s\nmouse (%d, %d) m | FPS %d | loaded %d/%d | view %d m | zoom %.2f\nFog: %s [F] | click unlocks | [U] bulk unlock | [G] scout | Shift+click free reveal | [R] reset | [B] rebuild | [K] save | [L] load | growing %d | cost %d us" % [
		status,
		int(mp.x), int(mp.y),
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
			if event.shift:
				start_reveal(get_global_mouse_position(), REVEAL_RADIUS)   # debug reveal, free
			else:
				try_unlock(get_global_mouse_position())
		cam.zoom = Vector2(zoom_level, zoom_level)

	if event is InputEventKey and event.pressed and not event.echo:
		if event.scancode == KEY_F:
			fog_enabled = not fog_enabled
		elif event.scancode == KEY_R:
			reset_fog()
		elif event.scancode == KEY_B:
			rebuild_fog()
			status = "Fog rebuilt from %d unlocked buildings" % unlocked.size()
		elif event.scancode == KEY_K:
			save_game()
			status = "Saved: %d unlocked, %d coins" % [unlocked.size(), int(coins)]
		elif event.scancode == KEY_L:
			if not load_game():
				status = "No save to load"
		elif event.scancode == KEY_U:
			bulk_unlock()
		elif event.scancode == KEY_G:
			scout()
