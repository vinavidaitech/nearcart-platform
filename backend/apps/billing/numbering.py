# apps/billing/numbering.py
from django.utils import timezone

from apps.shops.models import Shop


def financial_year(day=None):
    """Indian financial year (April to March) as 'YYNN', e.g. 2026-27 -> '2627'."""
    day = day or timezone.localdate()
    start = day.year if day.month >= 4 else day.year - 1
    return f"{start % 100:02d}{(start + 1) % 100:02d}"


def next_number(shop, model, field, prefix, shop_lookup="shop"):
    """
    Next sequential document number for one shop, e.g. 'SO/2627/00001'.

    MUST be called inside transaction.atomic(): it locks the shop row so two
    requests cannot get the same number.
    """
    Shop.objects.select_for_update().get(pk=shop.pk)
    stem = f"{prefix}/{financial_year()}/"
    last = (
        model.objects.filter(**{shop_lookup: shop, f"{field}__startswith": stem})
        .order_by(f"-{field}")
        .values_list(field, flat=True)
        .first()
    )
    n = int(last.rsplit("/", 1)[1]) + 1 if last else 1
    return f"{stem}{n:05d}"
