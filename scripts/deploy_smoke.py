import json
import os
from decimal import Decimal
from time import monotonic, sleep
from urllib.request import Request, urlopen
from uuid import UUID

import psycopg2
from psycopg2.errors import UndefinedTable


payload = {
    "customer_id": -1,
    "items": [{"product_id": 1, "quantity": 2, "price": 12.5}],
}
request = Request(
    "http://127.0.0.1:8000/orders",
    data=json.dumps(payload).encode(),
    headers={"Content-Type": "application/json"},
)
with urlopen(request, timeout=15) as response:
    assert response.status == 201
    result = json.load(response)
order_id = str(UUID(result["order_id"]))
assert result["status"] == "created"
assert result["total"] == 25

connection = psycopg2.connect(os.environ["DATABASE_URL"], connect_timeout=5)
connection.autocommit = True
try:
    deadline = monotonic() + 30
    with connection.cursor() as cursor:
        while monotonic() < deadline:
            try:
                cursor.execute(
                    "SELECT customer_id, total, payload FROM orders WHERE order_id = %s",
                    (order_id,),
                )
                row = cursor.fetchone()
                if row is not None:
                    assert row[0] == -1
                    assert row[1] == Decimal("25.00")
                    assert row[2]["items"] == payload["items"]
                    print(f"Smoke OK, order_id={order_id}")
                    break
            except UndefinedTable:
                pass
            sleep(0.2)
        else:
            raise RuntimeError(f"Consumer did not save order {order_id}")
finally:
    connection.close()