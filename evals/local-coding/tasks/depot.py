"""A made-up order system of about 3,000 lines for the tasks that need finding a fault in unfamiliar code. `files(fault)` gives it with one of two faults:
"index" (Table.update leaves a row in the index under its old value) or "allocate" (money.allocate loses cents of a negative amount)."""

# name, plural, what it is, states (first to last; the last two lock it), fields: (name, type)
KINDS = (
    ("customer", "customers", "people who order", ("new", "active", "blocked", "closed"), (("name", "text"), ("email", "text"), ("credit_limit", "cents"), ("segment", "text"))),
    ("supplier", "suppliers", "companies we buy from", ("new", "approved", "paused", "dropped"), (("name", "text"), ("country", "text"), ("lead_days", "count"), ("minimum_order", "cents"))),
    ("product", "products", "things we sell", ("draft", "listed", "hidden", "retired"), (("sku", "text"), ("title", "text"), ("price", "cents"), ("weight_grams", "count"))),
    ("category", "categories", "groups of products", ("draft", "shown", "hidden", "removed"), (("title", "text"), ("position", "count"), ("parent", "text"))),
    ("warehouse", "warehouses", "places that hold stock", ("planned", "open", "closing", "closed"), (("code", "text"), ("city", "text"), ("shelves", "count"))),
    ("stock_item", "stock_items", "units of a product in a warehouse", ("counted", "available", "frozen", "written_off"), (("sku", "text"), ("warehouse", "text"), ("units", "count"), ("unit_cost", "cents"))),
    ("shipment", "shipments", "parcels on their way", ("packed", "handed_over", "delivered", "lost"), (("order_id", "count"), ("carrier", "text"), ("weight_grams", "count"), ("cost", "cents"))),
    ("carrier", "carriers", "companies that deliver", ("trial", "active", "paused", "ended"), (("name", "text"), ("base_price", "cents"), ("kilo_price", "cents"))),
    ("coupon", "coupons", "codes that lower a price", ("draft", "live", "expired", "revoked"), (("code", "text"), ("percent", "count"), ("minimum", "cents"))),
    ("campaign", "campaigns", "times when coupons are sent out", ("planned", "running", "finished", "stopped"), (("title", "text"), ("budget", "cents"), ("coupon_code", "text"))),
    ("ticket", "tickets", "questions from customers", ("open", "waiting", "solved", "merged"), (("subject", "text"), ("customer_id", "count"), ("priority", "count"))),
    ("review", "reviews", "what customers write about products", ("received", "published", "hidden", "deleted"), (("sku", "text"), ("stars", "count"), ("body", "text"))),
    ("purchase", "purchases", "orders we place with suppliers", ("draft", "sent", "received", "cancelled"), (("supplier", "text"), ("sku", "text"), ("units", "count"), ("cost", "cents"))),
    ("subscription", "subscriptions", "orders that repeat", ("trial", "running", "ended", "failed"), (("customer_id", "count"), ("sku", "text"), ("every_days", "count"), ("price", "cents"))),
    ("gift_card", "gift_cards", "money paid in advance", ("sold", "active", "empty", "void"), (("code", "text"), ("balance", "cents"), ("customer_id", "count"))),
    ("employee", "employees", "people who work here", ("invited", "active", "away", "left"), (("name", "text"), ("team", "text"), ("hours", "count"))),
    ("payout", "payouts", "money we send to suppliers", ("planned", "approved", "sent", "bounced"), (("supplier", "text"), ("amount", "cents"), ("reference", "text"))),
    ("address", "addresses", "where parcels go", ("entered", "checked", "outdated", "removed"), (("customer_id", "count"), ("street", "text"), ("city", "text"), ("country", "text"))),
    ("audit", "audits", "counts of a warehouse", ("planned", "counting", "closed", "void"), (("warehouse", "text"), ("difference", "count"), ("note", "text"))),
    ("template", "templates", "texts of our mails", ("draft", "used", "replaced", "deleted"), (("name", "text"), ("language", "text"), ("body", "text"))),
)
INDEXED = ("email", "sku", "warehouse", "supplier", "customer_id", "order_id", "code", "name")


def entity(one, many, about, states, fields):
    table, words = many.upper(), one.replace("_", " ")
    indexes = ["status"] + [name for name, _ in fields if name in INDEXED]
    names = ", ".join(name for name, _ in fields)
    lines = ['"""%s: %s."""' % (many.replace("_", " ").capitalize(), about), "from depot.core import clock, events, validate", "from depot.core.errors import NotFound, Refused",
             "from depot.core.store import Table", "", "%s = Table(%r, indexes=%r)" % (table, many, tuple(indexes)), "STATES = %r" % (states,), "LOCKED = %r" % (states[-2:],),
             "MOVES = {"] + ["    %r: %r," % (state, tuple(states[at + 1:at + 3])) for at, state in enumerate(states)] + ["}", "", "",
             "def create(%s):" % names, '    """Add a %s; it starts as %s."""' % (words, states[0])]
    lines += ["    validate.%s(%r, %s)" % (kind, name, name) for name, kind in fields]
    lines += ["    row = %s.insert({" % table] + ["        %r: %s," % (name, name) for name, _ in fields] + [
        "        'status': STATES[0],", "        'created': clock.now(),", "        'changed': None,", "    })", "    events.emit(%r, row)" % (one + ".created"), "    return row", "", "",
        "def get(%s_id):" % one, '    """The %s with this id."""' % words, "    row = %s.get(%s_id)" % (table, one), "    if row is None:", "        raise NotFound(%r %% %s_id)" % ("no %s %%s" % words, one), "    return row"]
    for name, kind in fields:
        plain = name.replace("_", " ")
        lines += ["", "", "def set_%s(%s_id, %s):" % (name, one, name), '    """Change the %s of a %s that is not locked."""' % (plain, words), "    validate.%s(%r, %s)" % (kind, name, name),
                  "    row = get(%s_id)" % one, "    if row['status'] in LOCKED:", "        raise Refused(%r %% (%s_id, row['status']))" % (words + " %s is %s: its " + plain + " cannot change", one),
                  "    if row[%r] == %s:" % (name, name), "        return row", "    row = %s.update(%s_id, %s=%s, changed=clock.now())" % (table, one, name, name), "    events.emit(%r, row)" % (one + ".changed"), "    return row"]
    lines += ["", "", "def move(%s_id, state):" % one, '    """Take a %s to its next state; only the moves in MOVES are possible."""' % words, "    row = get(%s_id)" % one, "    if state not in MOVES[row['status']]:",
              "        raise Refused('%s %%s cannot go from %%s to %%s' %% (%s_id, row['status'], state))" % (words, one), "    row = %s.update(%s_id, status=state, changed=clock.now())" % (table, one),
              "    events.emit(%r + state, row)" % (one + "."), "    return row", "", "", "def in_state(state):", '    """All %s in this state."""' % many.replace("_", " "), "    if state not in STATES:",
              "        raise Refused('unknown state %s' % state)", "    return %s.find(status=state)" % table]
    for name in indexes[1:]:
        lines += ["", "", "def by_%s(%s):" % (name, name), '    """All %s with this %s."""' % (many.replace("_", " "), name.replace("_", " ")), "    return %s.find(%s=%s)" % (table, name, name)]
    amounts = [name for name, kind in fields if kind != "text"]
    if amounts:
        lines += ["", "", "def totals():", '    """Sums over the %s that are not locked."""' % many.replace("_", " "), "    rows = [row for row in %s.all() if row['status'] not in LOCKED]" % table, "    return {"]
        lines += ["        %r: sum(row[%r] for row in rows)," % (name, name) for name in amounts] + ["        'rows': len(rows),", "    }"]
    lines += ["", "", "def as_text(row):", '    """One line for a list on the screen."""', "    parts = ['#%d' % row['id'], row['status']]"]
    lines += ["    parts.append(%s)" % ("money.show(row[%r])" % name if kind == "cents" else "str(row[%r])" % name) for name, kind in fields] + ["    return '  '.join(parts)"]
    if any(kind == "cents" for _, kind in fields):
        lines[1] = "from depot.core import clock, events, money, validate"
    return "\n".join(lines).replace("'", '"') + "\n"


STORE = '''"""Tables in memory. Every module of depot keeps its rows in one of these."""


class Table:
    """Rows are dicts with an id. `indexes` names the fields that find() can look up without reading every row."""

    def __init__(self, name, indexes=()):
        self.name = name
        self._rows = {}
        self._next = 1
        self._indexes = {field: {} for field in indexes}

    def insert(self, values):
        row = dict(values, id=self._next)
        self._next += 1
        self._rows[row["id"]] = row
        for field, index in self._indexes.items():
            index.setdefault(row.get(field), set()).add(row["id"])
        return dict(row)

    def get(self, row_id):
        row = self._rows.get(row_id)
        return None if row is None else dict(row)

    def update(self, row_id, **changes):
        row = self._rows[row_id]
%s
        return dict(row)

    def delete(self, row_id):
        row = self._rows.pop(row_id)
        for field, index in self._indexes.items():
            index.get(row.get(field), set()).discard(row_id)

    def find(self, **where):
        """Rows whose fields have these values, by id."""
        ids, rest = self._rows, dict(where)
        for field, index in self._indexes.items():
            if field in rest:
                ids = index.get(rest.pop(field), ())
                break
        found = (self._rows[row_id] for row_id in sorted(ids))
        return [dict(row) for row in found if all(row.get(field) == value for field, value in rest.items())]

    def all(self):
        return [dict(self._rows[row_id]) for row_id in sorted(self._rows)]

    def clear(self):
        self._rows.clear()
        for index in self._indexes.values():
            index.clear()
'''
UPDATE_GOOD = '''        for field, index in self._indexes.items():
            if field in changes:
                index.get(row.get(field), set()).discard(row_id)
                index.setdefault(changes[field], set()).add(row_id)
        row.update(changes)'''
UPDATE_BAD = '''        row.update(changes)
        for field, index in self._indexes.items():
            if field in changes:
                index.get(row.get(field), set()).discard(row_id)
                index.setdefault(row[field], set()).add(row_id)'''
MONEY = '''"""Amounts are integer cents."""


def show(cents):
    """12345 -> 123.45"""
    sign = "-" if cents < 0 else ""
    return "%%s%%d.%%02d" %% (sign, abs(cents) // 100, abs(cents) %% 100)


def percent(cents, share):
    """That share of an amount, rounded half up."""
    return (cents * share + 50) // 100


def allocate(cents, weights):
    """Split an amount in proportion to the weights. The parts add up to the amount; cents left over go to the first parts."""
    total = sum(weights)
    if total <= 0:
        raise ValueError("nothing to split over")
%s
    for at in range(cents - sum(parts)):
        parts[at] += 1
    return parts
'''
PARTS_GOOD = "    if cents < 0:\n        return [-part for part in allocate(-cents, weights)]\n    parts = [cents * weight // total for weight in weights]"
PARTS_BAD = "    parts = [int(cents * weight / total) for weight in weights]"
CORE = {
    "clock.py": '"""The time, which tests can stop."""\nimport datetime\n\n_fixed = None\n\n\ndef stop(moment):\n    """Make now() return this until stop(None)."""\n    global _fixed\n    _fixed = moment\n\n\n'
                'def now():\n    return _fixed or datetime.datetime.now().isoformat(timespec="seconds")\n\n\ndef today():\n    return now()[:10]\n',
    "errors.py": '"""What callers of depot handle."""\n\n\nclass DepotError(Exception):\n    """Any of the errors below."""\n\n\nclass NotFound(DepotError):\n    """There is no such row."""\n\n\n'
                 'class Refused(DepotError):\n    """The rules do not allow it."""\n\n\nclass Invalid(DepotError):\n    """A value of the wrong kind."""\n',
    "events.py": '"""Who wants to know what happened."""\n_listeners = {}\nlog = []\n\n\ndef on(name, listener):\n    """Call listener(row) on every event with this name."""\n    _listeners.setdefault(name, []).append(listener)\n\n\n'
                 'def emit(name, row):\n    log.append((name, row.get("id")))\n    for listener in _listeners.get(name, ()):\n        listener(row)\n\n\ndef forget():\n    _listeners.clear()\n    del log[:]\n',
    "validate.py": '"""Checks on single values."""\nfrom depot.core.errors import Invalid\n\n\ndef text(name, value):\n    if not isinstance(value, str) or not value.strip():\n        raise Invalid("%s must be a text" % name)\n\n\n'
                   'def count(name, value):\n    if isinstance(value, bool) or not isinstance(value, int) or value < 0:\n        raise Invalid("%s must be a whole number from 0" % name)\n\n\n'
                   'def cents(name, value):\n    if isinstance(value, bool) or not isinstance(value, int):\n        raise Invalid("%s must be an amount in cents" % name)\n    if value < 0:\n        raise Invalid("%s must not be negative" % name)\n\n\n'
                   'def day(name, value):\n    if not isinstance(value, str) or len(value) != 10 or value[4] + value[7] != "--":\n        raise Invalid("%s must be a day like 2025-01-31" % name)\n',
}
SERVICES = {
    "orders.py": '''"""Orders and what happens to them."""
from depot import customers, stock_items
from depot.core import clock, events, validate
from depot.core.errors import NotFound, Refused
from depot.core.store import Table

ORDERS = Table("orders", indexes=("status", "customer_id"))


def place(customer_id, lines, day=None):
    """A new order. `lines`: [{"sku", "price", "count"}]."""
    if not lines:
        raise Refused("an order needs a line")
    if customers.get(customer_id)["status"] in customers.LOCKED:
        raise Refused("customer %s cannot order" % customer_id)
    for line in lines:
        validate.text("sku", line["sku"])
        validate.cents("price", line["price"])
        validate.count("count", line["count"])
    total = sum(line["price"] * line["count"] for line in lines)
    row = ORDERS.insert({"customer_id": customer_id, "lines": [dict(line) for line in lines], "total": total, "status": "placed",
                         "placed_day": day or clock.today(), "paid_day": None})
    events.emit("order.placed", row)
    return row


def get(order_id):
    row = ORDERS.get(order_id)
    if row is None:
        raise NotFound("no order %s" % order_id)
    return row


def _move(order_id, wanted, state, **changes):
    row = get(order_id)
    if row["status"] not in wanted:
        raise Refused("order %s is %s" % (order_id, row["status"]))
    row = ORDERS.update(order_id, status=state, **changes)
    events.emit("order." + state, row)
    return row


def pay(order_id, day=None):
    return _move(order_id, ("placed",), "paid", paid_day=day or clock.today())


def ship(order_id):
    row = _move(order_id, ("paid",), "shipped")
    for line in row["lines"]:
        for item in stock_items.by_sku(line["sku"])[:1]:
            stock_items.STOCK_ITEMS.update(item["id"], units=max(item["units"] - line["count"], 0))
    return row


def refund(order_id):
    return _move(order_id, ("paid", "shipped"), "refunded")


def cancel(order_id):
    return _move(order_id, ("placed",), "cancelled")
''',
    "invoices.py": '''"""Invoices: the lines of an order with their part of what was charged for the order as a whole."""
from depot import orders
from depot.core import money


def shares(order, amount):
    """An amount for the whole order (postage, a discount), split over its lines by their value."""
    return money.allocate(amount, [line["price"] * line["count"] for line in order["lines"]])


def invoice(order_id, postage=0):
    order = orders.get(order_id)
    lines = []
    for line, share in zip(order["lines"], shares(order, postage)):
        lines.append({"sku": line["sku"], "amount": line["price"] * line["count"] + share})
    return {"order_id": order_id, "lines": lines, "total": order["total"] + postage}


def as_text(document):
    lines = ["%-12s %10s" % (line["sku"], money.show(line["amount"])) for line in document["lines"]]
    return "\\n".join(lines + ["%-12s %10s" % ("total", money.show(document["total"]))])
''',
    "credits.py": '''"""Credit notes: money that goes back to the customer. Their amounts are negative."""
from depot import invoices, orders
from depot.core.errors import Refused


def credit_note(order_id, amount):
    """Give back `amount` cents of an order, split over its lines by their value."""
    order = orders.get(order_id)
    if not 0 < amount <= order["total"]:
        raise Refused("cannot give back %s of %s" % (amount, order["total"]))
    parts = invoices.shares(order, -amount)
    return {"order_id": order_id, "lines": [{"sku": line["sku"], "amount": part} for line, part in zip(order["lines"], parts)], "total": -amount}
''',
    "postage.py": '''"""What carriers charge, and what they pay back."""
from depot import carriers, shipments
from depot.core import money


def price(carrier_id, weight_grams):
    carrier = carriers.get(carrier_id)
    return carrier["base_price"] + carrier["kilo_price"] * -(-weight_grams // 1000)


def book(shipment_ids, difference):
    """Correct the cost of these shipments by a difference (negative: the carrier pays back), split by weight. Returns the corrections."""
    rows = [shipments.get(shipment_id) for shipment_id in shipment_ids]
    parts = money.allocate(difference, [row["weight_grams"] for row in rows])
    for row, part in zip(rows, parts):
        shipments.SHIPMENTS.update(row["id"], cost=row["cost"] + part)
    return parts
''',
    "reports.py": '''"""Numbers for the office."""
from depot import customers, orders, shipments, stock_items, tickets


def revenue(day):
    """What was paid on a day and not given back."""
    paid = orders.ORDERS.find(status="paid") + orders.ORDERS.find(status="shipped")
    return sum(order["total"] for order in paid if order["paid_day"] == day)


def to_pack():
    """Ids of the orders the warehouse still has to pack."""
    return [order["id"] for order in orders.ORDERS.find(status="paid")]


def on_the_way():
    return [row["id"] for row in shipments.in_state("handed_over")]


def best_customers(count):
    """(name, total) of the customers who paid most."""
    spent = {}
    for order in orders.ORDERS.all():
        if order["status"] in ("paid", "shipped"):
            spent[order["customer_id"]] = spent.get(order["customer_id"], 0) + order["total"]
    ranked = sorted(spent.items(), key=lambda item: (-item[1], item[0]))[:count]
    return [(customers.get(customer_id)["name"], total) for customer_id, total in ranked]


def stock_value():
    return sum(row["units"] * row["unit_cost"] for row in stock_items.STOCK_ITEMS.all() if row["status"] != "written_off")


def workload():
    return {"tickets": len(tickets.in_state("open")), "orders": len(to_pack()), "parcels": len(on_the_way())}
''',
}
TESTS = {
    "test_store.py": '''import unittest

from depot.core.store import Table


class Store(unittest.TestCase):
    def setUp(self):
        self.table = Table("things", indexes=("colour",))
        self.red = self.table.insert({"colour": "red", "size": 1})
        self.blue = self.table.insert({"colour": "blue", "size": 1})

    def test_find(self):
        self.assertEqual(self.table.find(colour="red"), [self.red])
        self.assertEqual(self.table.find(size=1, colour="blue"), [self.blue])
        self.assertEqual(len(self.table.find(size=1)), 2)

    def test_update_and_delete(self):
        self.assertEqual(self.table.update(self.red["id"], size=5)["size"], 5)
        self.table.delete(self.red["id"])
        self.assertEqual(self.table.find(colour="red"), [])
''',
    "test_money.py": '''import unittest

from depot.core import money


class Money(unittest.TestCase):
    def test_show(self):
        self.assertEqual(money.show(-1205), "-12.05")

    def test_allocate(self):
        self.assertEqual(money.allocate(100, [1, 1, 1]), [34, 33, 33])
        self.assertEqual(money.allocate(90, [2, 1]), [60, 30])
''',
    "test_orders.py": '''import unittest

from depot import credits, customers, invoices, orders, reports
from depot.core.errors import Refused


class Orders(unittest.TestCase):
    def setUp(self):
        orders.ORDERS.clear()
        self.customer = customers.create("Ada", "ada@example.com", 0, "home")["id"]

    def place(self, *prices):
        return orders.place(self.customer, [{"sku": "s%d" % at, "price": price, "count": 1} for at, price in enumerate(prices)], day="2025-03-01")["id"]

    def test_revenue(self):
        order = self.place(1000, 500)
        self.assertEqual(reports.revenue("2025-03-01"), 0)
        orders.pay(order, day="2025-03-01")
        self.assertEqual(reports.revenue("2025-03-01"), 1500)

    def test_states(self):
        order = self.place(1000)
        with self.assertRaises(Refused):
            orders.ship(order)

    def test_invoice(self):
        order = self.place(1000, 1000, 1000)
        document = invoices.invoice(order, postage=500)
        self.assertEqual(sum(line["amount"] for line in document["lines"]), document["total"])

    def test_credit_note(self):
        order = self.place(1000, 1000)
        self.assertEqual(credits.credit_note(order, 500)["total"], -500)
''',
}


def files(fault):
    made = {"README.md": "# depot\n\nThe order system. `depot/core` holds the tables, amounts, events and checks that everything else uses.\nTests: `python3 -m unittest`\n",
            "depot/__init__.py": "", "depot/core/__init__.py": "", "tests/__init__.py": "",
            "depot/core/store.py": STORE % (UPDATE_BAD if fault == "index" else UPDATE_GOOD),
            "depot/core/money.py": MONEY % (PARTS_BAD if fault == "allocate" else PARTS_GOOD)}
    made.update({"depot/core/" + name: text for name, text in CORE.items()})
    made.update({"depot/%s.py" % kind[1]: entity(*kind) for kind in KINDS})
    made.update({"depot/" + name: text for name, text in SERVICES.items()})
    made.update({"tests/" + name: text for name, text in TESTS.items()})
    return made
