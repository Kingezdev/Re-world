import osmnx as ox

CENTER = (9.917864, 8.892429)
RADIUS = 1000

for tag in ["amenity", "shop", "office", "landuse"]:
    try:
        g = ox.features_from_point(CENTER, tags={tag: True}, dist=RADIUS)
    except Exception as e:
        print(tag, "-> none", e)
        continue
    polys = g[g.geometry.type.isin(["Polygon", "MultiPolygon"])]
    print(f"\n{tag}: {len(g)} features, {len(polys)} polygons")
    print(g[tag].value_counts().head(12).to_string())