#!/usr/bin/env bash
# Removes PostGIS / GeoDjango from nearcart-platform in one go.
# Run from the repo root:  bash remove_postgis.sh
# Optional: PY="uv run python" (default) or PY=/path/to/python
set -euo pipefail

ROOT="$(pwd)"
[ -d "$ROOT/backend/apps/shops" ] || {
  echo "Run this from the nearcart-platform folder."
  exit 1
}
PY="${PY:-uv run python}"

echo "== 1/6 Backup =="
BK="$HOME/backup-before-postgis-removal-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BK"
cp -r backend/apps/shops backend/apps/accounts/serializers.py backend/config backend/conftest.py \
  backend/Dockerfile docker-compose.yml "$BK"/ 2>/dev/null || true
echo "Backup in $BK"

echo "== 2/6 Editing code =="
python3 - <<'PYEOF'
import re, pathlib

def edit(path, fn):
    p = pathlib.Path(path)
    if not p.exists():
        print("  skip (missing):", path); return
    old = p.read_text(encoding="utf-8")
    new = fn(old)
    if new != old:
        p.write_text(new, encoding="utf-8"); print("  edited:", path)
    else:
        print("  unchanged:", path)

def sub(text, pattern, repl, flags=0, required=True, label=""):
    new, n = re.subn(pattern, repl, text, flags=flags)
    if n == 0 and required:
        print(f"  WARNING: pattern not found ({label or pattern[:40]})")
    return new

# ---- shops/models.py -------------------------------------------------------
def models_py(t):
    t = sub(t, r"from django\.contrib\.gis\.db import models as gis_models\n", "", label="gis import")
    t = sub(t, r"from django\.contrib\.postgres\.indexes import GistIndex\n", "", label="GistIndex import")
    t = sub(t, r"\(gis_models\.Model\)", "(models.Model)", required=False, label="model base class")
    t = sub(t, r"    # [^\n]*Geo field \(PostGIS\)\n    location = gis_models\.PointField\(srid=4326\)\n",
            "    # Location in plain decimal degrees (no PostGIS needed)\n"
            "    latitude = models.DecimalField(max_digits=9, decimal_places=6)\n"
            "    longitude = models.DecimalField(max_digits=9, decimal_places=6)\n", label="location field")
    t = sub(t, r'GistIndex\(fields=\["location"\]\),[^\n]*\n',
            'models.Index(fields=["latitude", "longitude"]),  # bounding-box prefilter\n', label="index")
    t = sub(t, r"\n    # [^\n]*Helper properties for frontend\n    @property\n    def latitude\(self\):\n"
               r"        return self\.location\.y\n\n    @property\n    def longitude\(self\):\n        return self\.location\.x\n",
            "\n", label="properties")
    return t
edit("backend/apps/shops/models.py", models_py)

# ---- shops/serializers.py ---------------------------------------------------
def serializers_py(t):
    t = sub(t, r"from django\.contrib\.gis\.geos import Point\n", "", label="Point import")
    t = sub(t, r'"total_reviews", "floor_plan_url", "images",', '"total_reviews", "floor_plan_url", "images", "distance_km",', label="fields")
    t = sub(t, r"    lng = serializers\.FloatField\(write_only=True, required=False\)\n",
            "    lng = serializers.FloatField(write_only=True, required=False)\n"
            "    distance_km = serializers.SerializerMethodField()\n", label="distance field")
    t = sub(t, r"    def validate\(self, attrs\):",
            "    def get_distance_km(self, obj):\n"
            "        d = getattr(obj, \"distance_km\", None)  # set by the nearby search\n"
            "        return round(d, 2) if d is not None else None\n\n"
            "    def validate(self, attrs):", label="validate")
    t = sub(t, r"            attrs\[\"location\"\] = Point\(lng, lat, srid=4326\)\n",
            "            if not (-90 <= lat <= 90 and -180 <= lng <= 180):\n"
            "                raise serializers.ValidationError(\n"
            "                    {\"lat\": \"lat must be -90..90 and lng -180..180.\"}\n"
            "                )\n"
            "            attrs[\"latitude\"] = round(lat, 6)\n"
            "            attrs[\"longitude\"] = round(lng, 6)\n", label="Point use")
    return t
edit("backend/apps/shops/serializers.py", serializers_py)

# ---- shops/views.py (nearby search with the Haversine formula) ---------------
NEARBY = '''class NearbyShopsView(APIView):
    """Active shops within `radius` km of lat/lng, nearest first.
    Plain SQL (Haversine formula), no PostGIS needed."""

    permission_classes = [permissions.AllowAny]

    def get(self, request):
        try:
            lat = float(request.query_params["lat"])
            lng = float(request.query_params["lng"])
            radius_km = float(request.query_params.get("radius", 5))
        except KeyError:
            return Response({"error": "lat and lng are required"}, status=400)
        except ValueError:
            return Response({"error": "lat, lng and radius must be numbers"}, status=400)
        if not (-90 <= lat <= 90 and -180 <= lng <= 180) or not (0 < radius_km <= 500):
            return Response(
                {"error": "lat/lng out of range, or radius not between 0 and 500 km"},
                status=400,
            )

        lat_r, lng_r = math.radians(lat), math.radians(lng)
        # Bounding box first (cheap, uses the index), exact distance second.
        dlat = radius_km / 111.0
        dlng = radius_km / (111.0 * max(math.cos(lat_r), 0.01))
        shop_lat = Cast("latitude", FloatField())
        shop_lng = Cast("longitude", FloatField())
        cos_angle = Value(math.sin(lat_r)) * Sin(Radians(shop_lat)) + (
            Value(math.cos(lat_r))
            * Cos(Radians(shop_lat))
            * Cos(Radians(shop_lng) - Value(lng_r))
        )
        distance = Value(6371.0) * ACos(
            Least(Value(1.0), Greatest(Value(-1.0), cos_angle))
        )
        shops = (
            Shop.objects.filter(
                status=Shop.Status.ACTIVE,
                latitude__range=(lat - dlat, lat + dlat),
                longitude__range=(lng - dlng, lng + dlng),
            )
            .annotate(distance_km=distance)
            .filter(distance_km__lte=radius_km)
            .order_by("distance_km")
            .select_related("primary_category")
            .prefetch_related("images")
        )
        return Response(ShopSerializer(shops, many=True).data)
'''
def views_py(t):
    t = sub(t, r"from django\.contrib\.gis\.geos import Point\n", "", label="Point import")
    t = sub(t, r"from django\.contrib\.gis\.measure import Distance as D\n", "", label="Distance import")
    if "import math" not in t:
        t = ("import math\n"
             "from django.db.models import FloatField, Value\n"
             "from django.db.models.functions import ACos, Cast, Cos, Greatest, Least, Radians, Sin\n") + t
    i = t.index("class NearbyShopsView")
    j = t.find("\nclass ", i + 5)
    return t[:i] + NEARBY + (t[j:] if j != -1 else "")
edit("backend/apps/shops/views.py", views_py)

# ---- shops/admin.py ---------------------------------------------------------
def admin_py(t):
    t = sub(t, r'readonly_fields = \["slug", "created_at", "updated_at", "latitude", "longitude"\]',
            'readonly_fields = ["slug", "created_at", "updated_at"]', label="readonly")
    t = sub(t, r'                    "location",\n                    "latitude",', '                    "latitude",', label="fieldset")
    return t
edit("backend/apps/shops/admin.py", admin_py)

# ---- accounts/serializers.py (unused import) ----------------------------------
edit("backend/apps/accounts/serializers.py",
     lambda t: sub(t, r"from django\.contrib\.gis\.geos import Point\n", "", required=False))

# ---- settings -----------------------------------------------------------------
def base_py(t):
    t = sub(t, r'GDAL_LIBRARY_PATH = [^\n]*\nGEOS_LIBRARY_PATH = [^\n]*\n\n?', "", label="gdal paths")
    t = sub(t, r'# [^\n]*FORCE PostGIS engine\nDATABASES\["default"\]\["ENGINE"\] = "django\.contrib\.gis\.db\.backends\.postgis"\n\n?', "", label="engine")
    return t
edit("backend/config/settings/base.py", base_py)

def test_settings(t):
    t = t.replace("Needs a PostGIS database", "Needs a PostgreSQL database")
    return t.replace("postgis://", "postgres://")
edit("backend/config/settings/test.py", test_settings)

def conftest_py(t):
    t = sub(t, r"from django\.contrib\.gis\.geos import Point\n", "", label="Point import")
    t = sub(t, r"location=Point\(78\.1198, 9\.9252, srid=4326\),",
            'latitude=Decimal("9.9252"),\n        longitude=Decimal("78.1198"),', label="Point use")
    return t
edit("backend/conftest.py", conftest_py)

# ---- docker ---------------------------------------------------------------------
edit("docker-compose.yml", lambda t: sub(
    sub(t, r"image: postgis/postgis:16-3\.4", "image: postgres:16", label="image"),
    r'pg_isready -U \$\{DB_USER\}', "pg_isready -U vinavidai -d vinavidai", label="healthcheck"))

def dockerfile(t):
    for pkg in ("gdal-bin", "libgdal-dev", "libgeos-dev", "libproj-dev"):
        t = sub(t, rf"    {pkg} \\\n", "", required=False)
    t = sub(t, r"# [^\n]*VERY IMPORTANT[^\n]*\n", "", required=False)
    t = sub(t, r"ENV (CPLUS_INCLUDE_PATH|C_INCLUDE_PATH|GDAL_LIBRARY_PATH|GEOS_LIBRARY_PATH)=[^\n]*\n", "", required=False)
    return t
edit("backend/Dockerfile", dockerfile)

# ---- README wording ---------------------------------------------------------------
def readme(t):
    t = t.replace("PostgreSQL 16 + PostGIS (GeoDjango)", "PostgreSQL 16")
    t = t.replace("Shops with PostGIS `location`", "Shops with latitude/longitude")
    t = t.replace("Must use the `postgis://` scheme", "Use the `postgres://` scheme")
    t = sub(t, r"- Hard-coded GDAL/GEOS paths[^\n]*\n", "", required=False)
    return t
edit("backend/README.md", readme)
PYEOF

echo "== 3/6 .env files =="
for f in backend/.env backend/.env.local .env; do
  [ -f "$f" ] && sed -i 's#postgis://#postgres://#' "$f" && echo "  updated $f"
done

echo "== 4/6 Fixing the shops migration (it used PointField and a GiST index) =="
python3 - <<'PYEOF'
import re, pathlib
p = pathlib.Path("backend/apps/shops/migrations/0001_initial.py")
t = p.read_text(encoding="utf-8")
t = t.replace("import django.contrib.gis.db.models.fields\n", "")
t = t.replace("import django.contrib.postgres.indexes\n", "")
t, n1 = re.subn(r"\( *'location', django\.contrib\.gis\.db\.models\.fields\.PointField\(srid=4326\)\),",
                "('latitude', models.DecimalField(decimal_places=6, max_digits=9)),\n"
                "                ('longitude', models.DecimalField(decimal_places=6, max_digits=9)),", t)
t, n2 = re.subn(r"\n        migrations\.AddIndex\(\n            model_name='shop',\n"
                r"            index=django\.contrib\.postgres\.indexes\.GistIndex\([^\n]*\),\n        \),", "", t)
p.write_text(t, encoding="utf-8")
print(f"  migration edited (field: {n1}, index removed: {n2})")
if n1 != 1 or n2 != 1:
    print("  WARNING: the migration did not match what I expected - send me the file.")
PYEOF
(cd backend &&
  DJANGO_SETTINGS_MODULE=config.settings.test \
    DATABASE_URL="${DATABASE_URL:-postgres://vinavidai:yourpassword@localhost:5432/vinavidai}" \
    $PY manage.py makemigrations shops -n shop_latlng_index)

echo "== 5/6 Adding tests for the nearby search =="
cat >backend/apps/shops/test_nearby.py <<'TESTEOF'
import pytest
from decimal import Decimal

from apps.shops.models import Shop

pytestmark = pytest.mark.django_db

NEARBY = "/api/shops/nearby/"
MADURAI = (9.9252, 78.1198)


def make_shop(owner, category, name, lat, lng, status=Shop.Status.ACTIVE):
    return Shop.objects.create(
        owner=owner, primary_category=category, name=name,
        address_line="1 Road", city="Town",
        latitude=Decimal(str(lat)), longitude=Decimal(str(lng)), status=status,
    )


def test_nearby_returns_close_shops_nearest_first(client_for, owner, shop_category):
    far = make_shop(owner, shop_category, "Far", 9.9252, 78.2000)      # ~9 km
    near = make_shop(owner, shop_category, "Near", 9.9300, 78.1200)    # ~0.5 km
    make_shop(owner, shop_category, "Chennai", 13.0827, 80.2707)       # ~400 km
    res = client_for(owner).get(NEARBY, {"lat": MADURAI[0], "lng": MADURAI[1], "radius": 15})
    assert res.status_code == 200
    assert [s["name"] for s in res.data] == ["Near", "Far"]
    assert res.data[0]["distance_km"] < res.data[1]["distance_km"]
    assert 0.3 < res.data[0]["distance_km"] < 0.8
    assert near.pk and far.pk


def test_nearby_respects_radius(client_for, owner, shop_category):
    make_shop(owner, shop_category, "Far", 9.9252, 78.2000)            # ~9 km
    res = client_for(owner).get(NEARBY, {"lat": MADURAI[0], "lng": MADURAI[1], "radius": 5})
    assert res.data == []


def test_nearby_hides_inactive_shops(client_for, owner, shop_category):
    make_shop(owner, shop_category, "Pending", 9.9300, 78.1200, status=Shop.Status.PENDING)
    res = client_for(owner).get(NEARBY, {"lat": MADURAI[0], "lng": MADURAI[1]})
    assert res.data == []


@pytest.mark.parametrize("params", [{}, {"lat": "x", "lng": "1"}, {"lat": 95, "lng": 10}, {"lat": 9, "lng": 78, "radius": 0}])
def test_nearby_bad_input_is_400(client_for, owner, params):
    assert client_for(owner).get(NEARBY, params).status_code == 400


def test_shop_created_through_api_keeps_coordinates(client_for, owner, shop_category):
    res = client_for(owner).post(
        "/api/shops/",
        {"name": "New Shop", "address_line": "2 Road", "city": "Madurai",
         "primary_category": shop_category.pk, "lat": 9.9252, "lng": 78.1198},
        format="json",
    )
    assert res.status_code == 201, res.content
    assert abs(res.data["latitude"] - 9.9252) < 1e-6
    assert abs(res.data["longitude"] - 78.1198) < 1e-6
TESTEOF

echo "== 6/6 Checking nothing GIS is left =="
if grep -rIn --include=*.py --include=*.yml --include=Dockerfile -e "django.contrib.gis" -e "gis_models" -e "PointField" -e "GistIndex" backend docker-compose.yml 2>/dev/null | grep -v "/\.venv/"; then
  echo "!! The lines above still mention GIS - tell me about them."
else
  echo "No GeoDjango / PostGIS references left."
fi
echo
echo "Done. Next:  see the commands printed in the chat (start Docker, reset DB, run tests)."
