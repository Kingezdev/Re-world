import json
import os
import shutil
import zlib
from collections import defaultdict

import geopandas as gpd
import mapbox_earcut as earcut
import numpy as np
import osmnx as ox
from shapely import affinity
from shapely.geometry import MultiPolygon, Point, Polygon

# ---------- settings (edit these) ----------
CENTER_LAT, CENTER_LON = 9.917864, 8.892429   # demo area in Jos
RADIUS_M = 1000                                # start small
CHUNK = 256
SIMPLIFY_M = 0.8
MIN_AREA_M2 = 12
OUT_DIR = "chunks"   # relative to where you run the script: run from the project root
NEAR_M = 15          # max distance (m) from an unmatched point to a building
MARKER_M = 10        # side length (m) of the square drawn for a point with no building

# category ids: 0 other, 1 residential, 2 commercial, 3 worship, 4 civic
RESIDENTIAL = {"house", "residential", "detached", "semidetached_house",
               "terrace", "apartments", "bungalow", "hut", "dormitory"}
COMMERCIAL = {"commercial", "retail", "office", "industrial", "warehouse",
              "supermarket", "hotel", "kiosk"}
WORSHIP = {"church", "mosque", "cathedral", "chapel", "temple", "synagogue"}
CIVIC = {"school", "university", "college", "hospital", "civic", "public",
         "government", "fire_station", "kindergarten"}
CIVIC_AMENITY = {"school", "university", "college", "hospital", "clinic",
                 "townhall", "police", "fire_station", "kindergarten",
                 "courthouse"}
COMMERCIAL_AMENITY = {"bank", "pharmacy", "restaurant", "fast_food", "cafe", "bar",
                      "fuel", "marketplace", "atm", "bureau_de_change"}
PRIORITY = {3: 3, 4: 2, 2: 1}   # worship beats civic beats commercial
VARIANTS = 8         # per-building look variants; stored as c = category + 10 * variant

# ---- Step 7a.2: texture atlas layout (must match tools/make_atlas.py) ----
ATLAS_COLS = 8       # variants 0-7 across
ATLAS_ROWS = 5       # categories 0-4 down
UV_PAD = 0.02        # fraction of a tile kept free at each edge (avoids bleeding)


def variant(building_id):
    """Stable 0..VARIANTS-1 number from the building id (same on every run)."""
    return zlib.crc32(building_id.encode()) % VARIANTS


def atlas_uv(xy, bb, cat, var):
    """Step 7a.2: atlas UVs for chunk-local points xy (N x 2 array).
    The building's bounding box bb = (minx, miny, maxx, maxy) is stretched over
    the tile for (cat, var). Returns a flat [u, v, u, v, ...] list."""
    minx, miny, maxx, maxy = bb
    w = max(maxx - minx, 0.01)
    h = max(maxy - miny, 0.01)
    lu = np.clip((xy[:, 0] - minx) / w, 0.0, 1.0)
    lv = np.clip((xy[:, 1] - miny) / h, 0.0, 1.0)
    lu = UV_PAD + lu * (1.0 - 2.0 * UV_PAD)
    lv = UV_PAD + lv * (1.0 - 2.0 * UV_PAD)
    u = (var + lu) / ATLAS_COLS
    v = (cat + lv) / ATLAS_ROWS
    return np.round(np.stack([u, v], axis=1), 3).flatten().tolist()


def categorize(row, area):
    pc = row.get("poi_cat")
    if pc is not None and pc >= 0:
        return int(pc)

    b = str(row.get("building", "")).lower()
    amenity = str(row.get("amenity", "")).lower()
    if amenity == "place_of_worship" or b in WORSHIP:
        return 3
    if amenity in CIVIC_AMENITY or b in CIVIC:
        return 4
    if b in RESIDENTIAL:
        return 1
    if b in COMMERCIAL or isinstance(row.get("shop"), str):
        return 2
    if b == "yes" and area < 200:   # untagged small buildings: treat as houses
        return 1
    return 0


def poi_category(row):
    amenity = str(row.get("amenity", "")).lower()
    if amenity == "place_of_worship":
        return 3
    if amenity in CIVIC_AMENITY:
        return 4
    if amenity in COMMERCIAL_AMENITY or isinstance(row.get("shop"), str):
        return 2
    return None


def build_poi_overrides(buildings, utm):
    """Returns (override, leftovers).
    override: {building position: category} for buildings that contain, or sit
    within NEAR_M of, an amenity/shop point.
    leftovers: GeoDataFrame of points that matched no building (cat, pid)."""
    feats = ox.features_from_point((CENTER_LAT, CENTER_LON),
                                   tags={"amenity": True, "shop": True}, dist=RADIUS_M)
    feats = feats.to_crs(utm)
    pts, cats, pids = [], [], []
    for idx, row in feats.iterrows():
        cat = poi_category(row)
        if cat is None or row.geometry is None or row.geometry.is_empty:
            continue
        pts.append(row.geometry.representative_point())
        cats.append(cat)
        pids.append(f"poi_{idx[0][0]}{idx[1]}")
    pois = gpd.GeoDataFrame({"cat": cats, "pid": pids}, geometry=pts, crs=utm)

    bld = buildings[["geometry"]].copy()
    bld["bidx"] = range(len(bld))

    inside = gpd.sjoin(pois, bld, how="inner", predicate="within")
    rest = pois.drop(index=inside.index.unique())
    near = gpd.sjoin_nearest(rest, bld, how="inner",
                             max_distance=NEAR_M, distance_col="dist")
    leftovers = rest.drop(index=near.index.unique())

    override = {}
    for df in (inside, near):
        for _, r in df.iterrows():
            b, c = int(r["bidx"]), int(r["cat"])
            if b not in override or PRIORITY[c] > PRIORITY[override[b]]:
                override[b] = c
    print(f"POIs: {len(pois)}, inside a building: {inside.index.nunique()}, "
          f"snapped within {NEAR_M} m: {near.index.nunique()}, "
          f"no building (drawn as markers): {len(leftovers)}, "
          f"buildings recategorised: {len(override)}")
    return override, leftovers


def main():
    gdf = ox.features_from_point((CENTER_LAT, CENTER_LON),
                                 tags={"building": True}, dist=RADIUS_M)
    gdf = gdf[gdf.geometry.type.isin(["Polygon", "MultiPolygon"])]
    utm = gdf.estimate_utm_crs()
    gdf = gdf.to_crs(utm)

    override, leftovers = build_poi_overrides(gdf, utm)
    gdf["poi_cat"] = [override.get(i, -1) for i in range(len(gdf))]

    center = gpd.GeoSeries([Point(CENTER_LON, CENTER_LAT)], crs=4326).to_crs(utm).iloc[0]
    ox0, oy0 = center.x, center.y

    chunks = defaultdict(lambda: {"v": [], "i": [], "c": [], "u": [], "b": []})
    kept = 0

    for idx, row in gdf.iterrows():
        etype, osmid = idx
        geom = row.geometry.buffer(0)  # repair invalid shapes
        # move origin to the center and flip Y for Godot
        geom = affinity.affine_transform(geom, [1, 0, 0, -1, -ox0, oy0])
        geom = geom.simplify(SIMPLIFY_M, preserve_topology=True)
        parts = list(geom.geoms) if isinstance(geom, MultiPolygon) else [geom]

        for n, poly in enumerate(parts):
            if not isinstance(poly, Polygon) or poly.is_empty or poly.area < MIN_AREA_M2:
                continue
            c = poly.centroid
            cx, cy = int(c.x // CHUNK), int(c.y // CHUNK)
            org = np.array([cx * CHUNK, cy * CHUNK], dtype=np.float64)

            rings, ring_ends, total = [], [], 0
            for r in [poly.exterior] + list(poly.interiors):   # holes handled by earcut
                pts = np.array(r.coords[:-1], dtype=np.float64) - org
                rings.append(pts)
                total += len(pts)
                ring_ends.append(total)
            verts = np.vstack(rings)
            tris = earcut.triangulate_float64(verts, np.array(ring_ends, dtype=np.uint32))
            if len(tris) == 0:
                continue

            ch = chunks[(cx, cy)]
            base = len(ch["v"]) // 2
            cat = categorize(row, poly.area)
            minx, miny, maxx, maxy = poly.bounds
            bb_local = (minx - org[0], miny - org[1], maxx - org[0], maxy - org[1])
            bid = f"{etype[0]}{osmid}" + (f"_{n}" if len(parts) > 1 else "")
            var = variant(bid)
            ch["v"].extend(np.round(verts, 2).flatten().tolist())
            ch["i"].extend((tris.astype(np.int64) + base).tolist())
            ch["c"].extend([cat + 10 * var] * len(verts))
            ch["u"].extend(atlas_uv(verts, bb_local, cat, var))      # Step 7a.2
            ch["b"].append({
                "id": bid,
                "t": cat,
                "bb": [round(bb_local[0], 1), round(bb_local[1], 1),
                       round(bb_local[2], 1), round(bb_local[3], 1)],
            })
            kept += 1

    # Points with no building: draw a small square marker, flagged "d": 1 (decor)
    markers = 0
    h = MARKER_M / 2
    for _, p in leftovers.iterrows():
        x = p.geometry.x - ox0
        y = oy0 - p.geometry.y          # same Y flip as the buildings
        cx, cy = int(x // CHUNK), int(y // CHUNK)
        lx, ly = x - cx * CHUNK, y - cy * CHUNK
        cat = int(p["cat"])
        var = variant(p["pid"])
        ch = chunks[(cx, cy)]
        base = len(ch["v"]) // 2
        ch["v"].extend([round(v, 2) for v in (lx - h, ly - h, lx + h, ly - h,
                                              lx + h, ly + h, lx - h, ly + h)])
        ch["i"].extend([base, base + 1, base + 2, base, base + 2, base + 3])
        ch["c"].extend([cat + 10 * var] * 4)
        quad = np.array([[lx - h, ly - h], [lx + h, ly - h],
                         [lx + h, ly + h], [lx - h, ly + h]])
        ch["u"].extend(atlas_uv(quad, (lx - h, ly - h, lx + h, ly + h), cat, var))  # Step 7a.2
        ch["b"].append({"id": p["pid"], "t": cat, "d": 1,
                        "bb": [round(lx - h, 1), round(ly - h, 1),
                               round(lx + h, 1), round(ly + h, 1)]})
        markers += 1

    if os.path.exists(OUT_DIR):
        shutil.rmtree(OUT_DIR)
    os.makedirs(OUT_DIR)
    for (cx, cy), ch in chunks.items():
        with open(os.path.join(OUT_DIR, f"{cx}_{cy}.json"), "w") as f:
            json.dump(ch, f, separators=(",", ":"))
    with open(os.path.join(OUT_DIR, "meta.json"), "w") as f:
        json.dump({"chunk": CHUNK, "center": [CENTER_LAT, CENTER_LON],
                   "crs": str(utm), "origin_utm": [ox0, oy0]}, f)

    counts = [len(ch["b"]) for ch in chunks.values()]
    tri_total = sum(len(ch["i"]) // 3 for ch in chunks.values())
    bad = sum(1 for ch in chunks.values() if len(ch["u"]) != len(ch["v"]))
    print(f"Buildings kept: {kept} (+ {markers} markers)")
    print(f"Chunks written: {len(chunks)}")
    print(f"Buildings per chunk: avg {sum(counts)/len(counts):.0f}, max {max(counts)}")
    print(f"Total triangles: {tri_total}")
    print(f"Chunks where UV count != vertex count (should be 0): {bad}")
    cats = defaultdict(int)
    for ch in chunks.values():
        for b in ch["b"]:
            cats[b["t"]] += 1
    print("By category (0 other, 1 res, 2 com, 3 worship, 4 civic):", dict(cats))


if __name__ == "__main__":
    main()