"""Shared pytest fixtures for the NearCart backend."""
from decimal import Decimal

import pytest
from django.contrib.gis.geos import Point
from rest_framework.test import APIClient

from apps.accounts.models import CustomUser
from apps.inventory.models import Product, ProductCategory, ProductVariant
from apps.shops.models import Shop, ShopCategory


@pytest.fixture
def shop_category(db):
    return ShopCategory.objects.create(name="General", slug="general")


@pytest.fixture
def product_category(db):
    return ProductCategory.objects.create(name="Groceries")


@pytest.fixture
def owner(db):
    return CustomUser.objects.create_user(
        email="owner@example.com",
        password="pass12345",
        full_name="Owner One",
        role=CustomUser.Role.OWNER,
    )


@pytest.fixture
def other_owner(db):
    return CustomUser.objects.create_user(
        email="other@example.com",
        password="pass12345",
        full_name="Owner Two",
        role=CustomUser.Role.OWNER,
    )


def _make_shop(owner, category, name):
    return Shop.objects.create(
        owner=owner,
        primary_category=category,
        name=name,
        address_line="1 Main Road",
        city="Madurai",
        location=Point(78.1198, 9.9252, srid=4326),
        status=Shop.Status.ACTIVE,
    )


@pytest.fixture
def shop(owner, shop_category):
    return _make_shop(owner, shop_category, "Test Shop")


@pytest.fixture
def other_shop(other_owner, shop_category):
    return _make_shop(other_owner, shop_category, "Other Shop")


@pytest.fixture
def make_variant(product_category):
    counter = {"n": 0}

    def _make(shop, stock=10, price="100.00", name=None):
        counter["n"] += 1
        n = counter["n"]
        product = Product.objects.create(
            shop=shop,
            category=product_category,
            name=name or f"Product {n}",
            sku=f"SKU-{shop.pk.hex[:6]}-{n}",
            base_price=Decimal(price),
        )
        variant = ProductVariant.objects.create(
            product=product, variant_attributes={}, stock_count=stock
        )
        product.recalculate_stock()
        return variant

    return _make


@pytest.fixture
def client_for(db):
    def _client(user, shop=None):
        client = APIClient()
        client.force_authenticate(user=user)
        if shop is not None:
            client.credentials(HTTP_X_SHOP_ID=str(shop.pk))
        return client

    return _client


@pytest.fixture
def api(owner, shop, client_for):
    return client_for(owner, shop)
