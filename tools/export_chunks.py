import json
import os
import shutil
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

# category ids: 0 other, 1 residential, 2 commercial, 3 worship, 4 civic
RESIDENTIAL = {"house", "residential", "detached", "semidetached_house",
               "terrace", "apartments", "bungalow", "hut", "dormitory"}
COMMERCIAL = {"commercial", "retail", "office", "industrial", "warehouse",
              "supermarket", "hotel", "kiosk"}
WORSHIP = {"church", "mosque", "cathedral", "chapel", "temple", "synagogue"}
CIVIC = {"school", "university", "college", "hospital", "civic", "public",
         "government", "fire_station", "kindergarten"}
CIVIC_AMENITY = {"school", "university", "college", "hospital", "clinic",
                 "townhall", "police", "fire_station", "kindergarten"}


def categorize(row, area):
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


def main():
    gdf = ox.features_from_point((CENTER_LAT, CENTER_LON),
                                 tags={"building": True}, dist=RADIUS_M)
    gdf = gdf[gdf.geometry.type.isin(["Polygon", "MultiPolygon"])]
    utm = gdf.estimate_utm_crs()
    gdf = gdf.to_crs(utm)
    center = gpd.GeoSeries([Point(CENTER_LON, CENTER_LAT)], crs=4326).to_crs(utm).iloc[0]
    ox0, oy0 = center.x, center.y

    chunks = defaultdict(lambda: {"v": [], "i": [], "c": [], "b": []})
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
            ch["v"].extend(np.round(verts, 2).flatten().tolist())
            ch["i"].extend((tris.astype(np.int64) + base).tolist())
            ch["c"].extend([cat] * len(verts))
            ch["b"].append({
                "id": f"{etype[0]}{osmid}" + (f"_{n}" if len(parts) > 1 else ""),
                "t": cat,
                "bb": [round(minx - org[0], 1), round(miny - org[1], 1),
                       round(maxx - org[0], 1), round(maxy - org[1], 1)],
            })
            kept += 1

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
    print(f"Buildings kept: {kept}")
    print(f"Chunks written: {len(chunks)}")
    print(f"Buildings per chunk: avg {sum(counts)/len(counts):.0f}, max {max(counts)}")
    print(f"Total triangles: {tri_total}")
    cats = defaultdict(int)
    for ch in chunks.values():
        for b in ch["b"]:
            cats[b["t"]] += 1
    print("By category (0 other, 1 res, 2 com, 3 worship, 4 civic):", dict(cats))


if __name__ == "__main__":
    main()
