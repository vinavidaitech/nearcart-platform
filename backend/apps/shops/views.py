import math
from django.db.models import FloatField, Value
from django.db.models.functions import ACos, Cast, Cos, Greatest, Least, Radians, Sin
from rest_framework import generics, permissions
from rest_framework.views import APIView
from rest_framework.response import Response
from rest_framework.exceptions import NotFound

from .serializers import ShopSerializer, ShopCategorySerializer
from .models import ShopCategory, Shop
from .permissions import IsShopOwnerOrReadOnly


class ShopCategoryListView(generics.ListAPIView):
    queryset = ShopCategory.objects.filter(is_active=True)
    serializer_class = ShopCategorySerializer
    permission_classes = [permissions.AllowAny]


class MyShopsView(generics.ListAPIView):
    serializer_class = ShopSerializer
    permission_classes = [permissions.IsAuthenticated]

    def get_queryset(self):
        return self.request.user.owned_shops.select_related(
            "primary_category"
        ).prefetch_related("images")


class ShopListCreateView(generics.ListCreateAPIView):
    queryset = Shop.objects.select_related("primary_category").prefetch_related(
        "images"
    )
    serializer_class = ShopSerializer
    permission_classes = [permissions.IsAuthenticatedOrReadOnly]

    def perform_create(self, serializer):
        serializer.save(owner=self.request.user)


class ShopDetailView(generics.RetrieveUpdateDestroyAPIView):
    queryset = Shop.objects.select_related("primary_category").prefetch_related(
        "images"
    )
    serializer_class = ShopSerializer
    lookup_field = "slug"
    permission_classes = [
        permissions.IsAuthenticatedOrReadOnly,
        IsShopOwnerOrReadOnly,
    ]


class NearbyShopsView(APIView):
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
