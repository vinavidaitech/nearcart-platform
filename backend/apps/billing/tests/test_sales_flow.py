import pytest

from apps.billing.models import Invoice, SalesOrder
from apps.inventory.models import ProductVariant, StockMovement

pytestmark = pytest.mark.django_db

ORDERS = "/api/billing/sales-orders/"


def order_payload(variant, qty=1, price="100.00", **extra):
    return {
        "channel": "pos",
        "payment_method": "cash",
        "amount_paid": "500.00",
        "items": [{"variant": str(variant.pk), "quantity": qty, "unit_price": price}],
        **extra,
    }


def stock(variant):
    return ProductVariant.objects.get(pk=variant.pk).stock_count


def test_missing_shop_header_returns_400_not_500(owner, client_for):
    client = client_for(owner)  # no X-Shop-ID
    assert client.get(ORDERS).status_code == 400
    assert client.post(ORDERS, {}, format="json").status_code == 400


def test_shop_of_another_owner_is_404(owner, other_shop, client_for):
    client = client_for(owner, other_shop)
    assert client.get(ORDERS).status_code == 404


def test_create_order_computes_totals(api, shop, make_variant):
    variant = make_variant(shop, stock=10)
    res = api.post(ORDERS, order_payload(variant, qty=3), format="json")
    assert res.status_code == 201, res.content
    order = SalesOrder.objects.get(pk=res.data["id"])
    assert str(order.grand_total) == "300.00"
    assert stock(variant) == 10  # creating does not deduct stock


def test_two_orders_in_same_shop_both_succeed(api, shop, make_variant):
    variant = make_variant(shop, stock=10)
    first = api.post(ORDERS, order_payload(variant), format="json")
    second = api.post(ORDERS, order_payload(variant), format="json")
    assert first.status_code == 201, first.content
    assert second.status_code == 201, second.content


def test_create_rejects_more_than_stock(api, shop, make_variant):
    variant = make_variant(shop, stock=2)
    res = api.post(ORDERS, order_payload(variant, qty=5), format="json")
    assert res.status_code == 400
    assert SalesOrder.objects.count() == 0


def test_create_rejects_variant_from_another_shop(api, other_shop, make_variant):
    foreign = make_variant(other_shop, stock=10)
    res = api.post(ORDERS, order_payload(foreign), format="json")
    assert res.status_code == 400
    assert SalesOrder.objects.count() == 0


def test_create_rejects_zero_quantity(api, shop, make_variant):
    variant = make_variant(shop, stock=10)
    res = api.post(ORDERS, order_payload(variant, qty=0), format="json")
    assert res.status_code == 400


def test_complete_deducts_stock_and_creates_invoice(api, shop, make_variant):
    variant = make_variant(shop, stock=10)
    order_id = api.post(ORDERS, order_payload(variant, qty=4), format="json").data["id"]

    res = api.post(f"{ORDERS}{order_id}/complete/")
    assert res.status_code == 200, res.content

    assert stock(variant) == 6
    movement = StockMovement.objects.get(variant=variant)
    assert movement.change_qty == -4
    assert movement.reason == StockMovement.Reason.SALE
    order = SalesOrder.objects.get(pk=order_id)
    assert order.status == SalesOrder.Status.COMPLETED
    assert Invoice.objects.filter(sales_order=order).count() == 1
    variant.product.refresh_from_db()
    assert variant.product.total_stock == 6


def test_complete_twice_does_not_deduct_twice(api, shop, make_variant):
    variant = make_variant(shop, stock=10)
    order_id = api.post(ORDERS, order_payload(variant, qty=4), format="json").data["id"]
    assert api.post(f"{ORDERS}{order_id}/complete/").status_code == 200
    assert api.post(f"{ORDERS}{order_id}/complete/").status_code == 400
    assert stock(variant) == 6
    assert Invoice.objects.count() == 1


def test_complete_fails_when_stock_dropped_after_order_created(api, shop, make_variant):
    variant = make_variant(shop, stock=5)
    order_id = api.post(ORDERS, order_payload(variant, qty=4), format="json").data["id"]
    # someone else sells the stock in the meantime
    ProductVariant.objects.filter(pk=variant.pk).update(stock_count=1)

    res = api.post(f"{ORDERS}{order_id}/complete/")
    assert res.status_code == 400
    assert str(res.data["items"][0]["available"]) == "1"
    # nothing changed: no partial deduction, no invoice, still open
    assert stock(variant) == 1
    assert StockMovement.objects.count() == 0
    assert Invoice.objects.count() == 0
    assert SalesOrder.objects.get(pk=order_id).status != SalesOrder.Status.COMPLETED


def test_same_variant_on_two_lines_is_checked_together(api, shop, make_variant):
    variant = make_variant(shop, stock=5)
    payload = order_payload(variant, qty=3)
    payload["items"].append(
        {"variant": str(variant.pk), "quantity": 3, "unit_price": "100.00"}
    )
    res = api.post(ORDERS, payload, format="json")
    assert res.status_code == 400  # 3 + 3 > 5


def test_cancel_open_order_leaves_stock_untouched(api, shop, make_variant):
    variant = make_variant(shop, stock=10)
    order_id = api.post(ORDERS, order_payload(variant, qty=2), format="json").data["id"]
    assert api.post(f"{ORDERS}{order_id}/cancel/").status_code == 200
    assert stock(variant) == 10
    assert api.post(f"{ORDERS}{order_id}/complete/").status_code == 400


def test_cannot_cancel_completed_order(api, shop, make_variant):
    variant = make_variant(shop, stock=10)
    order_id = api.post(ORDERS, order_payload(variant), format="json").data["id"]
    api.post(f"{ORDERS}{order_id}/complete/")
    assert api.post(f"{ORDERS}{order_id}/cancel/").status_code == 400


def test_other_owner_cannot_complete_my_order(
    api, shop, other_owner, other_shop, make_variant, client_for
):
    variant = make_variant(shop, stock=10)
    order_id = api.post(ORDERS, order_payload(variant), format="json").data["id"]
    intruder = client_for(other_owner, other_shop)
    assert intruder.post(f"{ORDERS}{order_id}/complete/").status_code == 404
    assert stock(variant) == 10


def test_create_returns_full_order_with_id_and_number(api, shop, make_variant):
    variant = make_variant(shop, stock=10)
    res = api.post(ORDERS, order_payload(variant, qty=2), format="json")
    assert res.status_code == 201
    assert res.data["id"]
    assert res.data["order_number"].startswith("SO/")
    assert res.data["items"][0]["product_name"]


def test_numbers_are_sequential_per_shop(api, shop, make_variant):
    variant = make_variant(shop, stock=10)
    numbers = [
        api.post(ORDERS, order_payload(variant), format="json").data["order_number"]
        for _ in range(3)
    ]
    assert [n.rsplit("/", 1)[1] for n in numbers] == ["00001", "00002", "00003"]


def test_complete_returns_invoice_number(api, shop, make_variant):
    variant = make_variant(shop, stock=10)
    order_id = api.post(ORDERS, order_payload(variant), format="json").data["id"]
    res = api.post(f"{ORDERS}{order_id}/complete/")
    assert res.status_code == 200
    assert res.data["invoice_number"].endswith("/00001")
    assert len(res.data["invoice_number"]) <= 16
