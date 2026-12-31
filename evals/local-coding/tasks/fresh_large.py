"""Fresh split: a fault to find in a larger codebase the session has not seen, a town library's loan system."""
from .steps import bash, commit, done, edit, read, write

MODELS = '''"""The records the library keeps."""
import datetime
from dataclasses import dataclass, field
from typing import FrozenSet, List, Optional


@dataclass(frozen=True)
class Branch:
    code: str
    name: str
    closed_weekdays: FrozenSet[int]  # as date.weekday(): Monday is 0
    holidays: FrozenSet[datetime.date]


@dataclass
class Item:
    id: str
    title: str
    kind: str  # a key of policies.POLICIES
    branch: str


@dataclass
class Member:
    id: str
    name: str
    email: str = ""
    owes: int = 0  # cents


@dataclass
class Loan:
    item_id: str
    member_id: str
    branch: str
    out_on: datetime.date
    due: datetime.date
    renewals: int = 0
    returned_on: Optional[datetime.date] = None


@dataclass
class Hold:
    item_id: str
    member_id: str
    placed_on: datetime.date
    ready_on: Optional[datetime.date] = None


@dataclass
class Library:
    branches: dict = field(default_factory=dict)
    items: dict = field(default_factory=dict)
    members: dict = field(default_factory=dict)
    loans: List[Loan] = field(default_factory=list)
    holds: List[Hold] = field(default_factory=list)
'''
ERRORS = '''"""What the desk is told when something cannot be done."""


class LibraryError(Exception):
    """A request the rules do not allow."""
'''
OPENING = '''"""When a branch is open."""
import datetime

ONE_DAY = datetime.timedelta(days=1)


def is_open(branch, day):
    """Whether the branch opens its doors on `day`."""
    return day.weekday() not in branch.closed_weekdays and day not in branch.holidays


def next_open_day(branch, day):
    """`day` itself when the branch is open then, else the first day after it that it is."""
    while not is_open(branch, day):
        day += ONE_DAY
    return day


def open_days(branch, first, last):
    """The days from `first` to `last`, both included, on which the branch is open."""
    day = first
    while day <= last:
        if is_open(branch, day):
            yield day
        day += ONE_DAY
'''
POLICIES = '''"""How long each kind of item may be kept, and what lateness costs."""
from collections import namedtuple

from library.errors import LibraryError

Policy = namedtuple("Policy", "days renewals fine_per_day fine_cap")

POLICIES = {
    "book": Policy(days=21, renewals=2, fine_per_day=20, fine_cap=600),
    "dvd": Policy(days=10, renewals=1, fine_per_day=50, fine_cap=750),
    "magazine": Policy(days=14, renewals=0, fine_per_day=10, fine_cap=200),
    "game": Policy(days=12, renewals=1, fine_per_day=50, fine_cap=1000),
}

LOAN_LIMIT = 10
BLOCKED_AT = 1000  # cents owed from which a member may not borrow
PICKUP_DAYS = 6


def policy_for(kind):
    try:
        return POLICIES[kind]
    except KeyError:
        raise LibraryError("unknown kind of item: %s" % kind)
'''
CONFIG = '''"""Reading config/branches.json."""
import datetime
import json

from library.models import Branch

WEEKDAYS = ("mon", "tue", "wed", "thu", "fri", "sat", "sun")


def load_branches(path="config/branches.json"):
    with open(path, encoding="utf-8") as stream:
        data = json.load(stream)
    return {
        code: Branch(
            code=code,
            name=entry["name"],
            closed_weekdays=frozenset(WEEKDAYS.index(day) for day in entry.get("closed", [])),
            holidays=frozenset(datetime.date.fromisoformat(day) for day in entry.get("holidays", [])),
        )
        for code, entry in data.items()
    }
'''
CATALOGUE = '''"""Items and where they are."""
from library.errors import LibraryError


def add_item(library, item):
    if item.id in library.items:
        raise LibraryError("item %s is already in the catalogue" % item.id)
    if item.branch not in library.branches:
        raise LibraryError("unknown branch: %s" % item.branch)
    library.items[item.id] = item


def item(library, item_id):
    try:
        return library.items[item_id]
    except KeyError:
        raise LibraryError("unknown item: %s" % item_id)


def open_loan(library, item_id):
    """The loan under which the item is out, or None when it is on the shelf."""
    for loan in library.loans:
        if loan.item_id == item_id and loan.returned_on is None:
            return loan
    return None


def search(library, words):
    wanted = words.lower().split()
    return sorted((found for found in library.items.values() if all(word in found.title.lower() for word in wanted)), key=lambda found: found.title)
'''
MEMBERS = '''"""The people who borrow."""
from library.errors import LibraryError
from library.policies import BLOCKED_AT, LOAN_LIMIT


def add_member(library, member):
    if member.id in library.members:
        raise LibraryError("member %s exists" % member.id)
    library.members[member.id] = member


def member(library, member_id):
    try:
        return library.members[member_id]
    except KeyError:
        raise LibraryError("unknown member: %s" % member_id)


def loans_of(library, member_id):
    return [loan for loan in library.loans if loan.member_id == member_id and loan.returned_on is None]


def check_may_borrow(library, member_id):
    who = member(library, member_id)
    if who.owes >= BLOCKED_AT:
        raise LibraryError("%s owes too much to borrow" % who.name)
    if len(loans_of(library, member_id)) >= LOAN_LIMIT:
        raise LibraryError("%s has the most items allowed" % who.name)


def pay(library, member_id, cents):
    who = member(library, member_id)
    if cents <= 0 or cents > who.owes:
        raise LibraryError("cannot take %d cents from a debt of %d" % (cents, who.owes))
    who.owes -= cents
'''
CHECKOUT = '''"""Lending an item."""
import datetime

from library import catalogue, holds, members
from library.errors import LibraryError
from library.models import Loan
from library.opening import next_open_day
from library.policies import policy_for


def due_date(library, item, day):
    """When an item lent on `day` has to be back."""
    days = policy_for(item.kind).days
    return next_open_day(library.branches[item.branch], day + datetime.timedelta(days=days))


def checkout(library, item_id, member_id, today):
    item = catalogue.item(library, item_id)
    members.check_may_borrow(library, member_id)
    if catalogue.open_loan(library, item_id):
        raise LibraryError("%s is already out" % item.title)
    waiting = holds.queue(library, item_id)
    if waiting and waiting[0].member_id != member_id:
        raise LibraryError("%s is held for somebody else" % item.title)
    if waiting:
        library.holds.remove(waiting[0])
    loan = Loan(item_id, member_id, item.branch, today, due_date(library, item, today))
    library.loans.append(loan)
    return loan
'''
RENEWALS = '''"""Keeping an item longer."""
import datetime

from library import catalogue, holds
from library.errors import LibraryError
from library.policies import policy_for


def renew(library, item_id, member_id, today):
    item = catalogue.item(library, item_id)
    loan = catalogue.open_loan(library, item_id)
    if loan is None or loan.member_id != member_id:
        raise LibraryError("%s is not out to this member" % item.title)
    policy = policy_for(item.kind)
    if loan.renewals >= policy.renewals:
        raise LibraryError("%s cannot be renewed again" % item.title)
    if holds.queue(library, item_id):
        raise LibraryError("somebody is waiting for %s" % item.title)
    if today > loan.due:
        raise LibraryError("%s is overdue: bring it back" % item.title)
    loan.due = loan.due + datetime.timedelta(days=policy.days)
    loan.renewals += 1
    return loan
'''
FINES = '''"""What a late return costs."""
from library.policies import policy_for


def days_late(loan, day):
    return max(0, (day - loan.due).days)


def fine_for(kind, loan, day):
    """Cents owed when the loan is returned on `day`: per calendar day after the due date, up to a cap."""
    policy = policy_for(kind)
    return min(policy.fine_cap, days_late(loan, day) * policy.fine_per_day)
'''
RETURNS = '''"""Taking an item back."""
from library import catalogue, fines, holds, members
from library.errors import LibraryError


def give_back(library, item_id, today):
    """Close the loan, charge what is owed and set the item aside for whoever waits. Returns the fine in cents."""
    item = catalogue.item(library, item_id)
    loan = catalogue.open_loan(library, item_id)
    if loan is None:
        raise LibraryError("%s is not out" % item.title)
    loan.returned_on = today
    fine = fines.fine_for(item.kind, loan, today)
    members.member(library, loan.member_id).owes += fine
    holds.mark_ready(library, item_id, today)
    return fine
'''
HOLDS = '''"""Waiting lists."""
import datetime

from library.errors import LibraryError
from library.models import Hold
from library.opening import open_days
from library.policies import PICKUP_DAYS


def queue(library, item_id):
    return [hold for hold in library.holds if hold.item_id == item_id]


def place(library, item_id, member_id, today):
    if any(hold.member_id == member_id for hold in queue(library, item_id)):
        raise LibraryError("already on the waiting list")
    library.holds.append(Hold(item_id, member_id, today))


def mark_ready(library, item_id, today):
    waiting = queue(library, item_id)
    if waiting:
        waiting[0].ready_on = today


def pickup_deadline(library, hold):
    """The last day to collect: the PICKUP_DAYS-th day the branch is open after the item was set aside."""
    if hold.ready_on is None:
        return None
    branch = library.branches[library.items[hold.item_id].branch]
    last = hold.ready_on + datetime.timedelta(days=60)
    days = list(open_days(branch, hold.ready_on + datetime.timedelta(days=1), last))
    return days[PICKUP_DAYS - 1]


def expire(library, today):
    """Drop holds nobody collected and pass the item to the next in line."""
    for hold in list(library.holds):
        deadline = pickup_deadline(library, hold)
        if deadline is not None and deadline < today:
            library.holds.remove(hold)
            mark_ready(library, hold.item_id, today)
'''
NOTICES = '''"""The reminders sent to members."""
import datetime

from library import fines


def due_soon(library, today, within=2):
    limit = today + datetime.timedelta(days=within)
    return [loan for loan in library.loans if loan.returned_on is None and today <= loan.due <= limit]


def overdue(library, today):
    return [loan for loan in library.loans if loan.returned_on is None and loan.due < today]


def reminder(library, loan, today):
    title = library.items[loan.item_id].title
    name = library.members[loan.member_id].name
    if loan.due < today:
        fine = fines.fine_for(library.items[loan.item_id].kind, loan, today)
        return "%s, %s was due %s. So far: %.2f." % (name, title, loan.due.isoformat(), fine / 100)
    return "%s, %s is due %s." % (name, title, loan.due.isoformat())
'''
REPORTS = '''"""Figures for the monthly meeting."""
from collections import Counter


def loans_per_kind(library, first, last):
    return Counter(library.items[loan.item_id].kind for loan in library.loans if first <= loan.out_on <= last)


def busiest_titles(library, count=5):
    totals = Counter(library.items[loan.item_id].title for loan in library.loans)
    return sorted(totals.items(), key=lambda pair: (-pair[1], pair[0]))[:count]


def money_owed(library):
    return sum(member.owes for member in library.members.values())
'''
STORE = '''"""Saving the library to a JSON file and reading it back."""
import dataclasses
import datetime
import json

from library.models import Hold, Item, Library, Loan, Member


def _plain(record):
    return {key: value.isoformat() if isinstance(value, datetime.date) else value for key, value in dataclasses.asdict(record).items()}


def _dated(entry, *keys):
    return dict(entry, **{key: datetime.date.fromisoformat(entry[key]) for key in keys if entry.get(key)})


def save(library, path):
    data = {
        "items": [_plain(item) for item in library.items.values()],
        "members": [_plain(member) for member in library.members.values()],
        "loans": [_plain(loan) for loan in library.loans],
        "holds": [_plain(hold) for hold in library.holds],
    }
    with open(path, "w", encoding="utf-8") as stream:
        json.dump(data, stream, indent=2)


def load(branches, path):
    with open(path, encoding="utf-8") as stream:
        data = json.load(stream)
    return Library(
        branches=branches,
        items={entry["id"]: Item(**entry) for entry in data["items"]},
        members={entry["id"]: Member(**entry) for entry in data["members"]},
        loans=[Loan(**_dated(entry, "out_on", "due", "returned_on")) for entry in data["loans"]],
        holds=[Hold(**_dated(entry, "placed_on", "ready_on")) for entry in data["holds"]],
    )
'''
CLI = '''"""The desk's command line: python3 -m library.cli DATA.json COMMAND ..."""
import datetime
import sys

from library import checkout, config, renewals, returns, store
from library.errors import LibraryError


def main(argv):
    path, command, words = argv[0], argv[1], argv[2:]
    library = store.load(config.load_branches(), path)
    today = datetime.date.today()
    try:
        if command == "lend":
            print("due %s" % checkout.checkout(library, words[0], words[1], today).due.isoformat())
        elif command == "renew":
            print("due %s" % renewals.renew(library, words[0], words[1], today).due.isoformat())
        elif command == "return":
            print("fine %.2f" % (returns.give_back(library, words[0], today) / 100))
        else:
            raise LibraryError("unknown command: %s" % command)
    except LibraryError as error:
        print("error: %s" % error, file=sys.stderr)
        return 1
    store.save(library, path)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
'''
BRANCHES = """{
  "central": {"name": "Central", "closed": ["sun"], "holidays": ["2026-04-03", "2026-04-06", "2026-12-25", "2026-12-28"]},
  "harbour": {"name": "Harbour", "closed": ["sun", "mon"], "holidays": ["2026-05-01", "2026-12-24", "2026-12-25", "2026-12-26"]}
}
"""
RULES = """# Lending rules

- A loan lasts 21 days for a book, 10 for a DVD, 14 for a magazine and 12 for a game.
- A loan is never due on a day its branch is closed: it is due on the next day the branch is open.
- A renewal adds one loan period to the current due date. Books may be renewed twice, DVDs and games once, magazines never.
- Overdue items, and items somebody is waiting for, cannot be renewed.
- Fines are charged for every calendar day after the due date, up to a cap per item.
- A held item waits for six opening days.

Each branch's closed weekdays and holidays are in config/branches.json.
"""
TEST_LENDING = '''import datetime
import unittest

from library import catalogue, checkout, members, renewals, returns
from library.config import load_branches
from library.errors import LibraryError
from library.models import Item, Library, Member


class Lending(unittest.TestCase):
    def setUp(self):
        self.library = Library(branches=load_branches())
        catalogue.add_item(self.library, Item("b1", "Emma", "book", "central"))
        members.add_member(self.library, Member("m1", "Ada"))

    def test_due_date_skips_sunday(self):
        loan = checkout.checkout(self.library, "b1", "m1", datetime.date(2026, 3, 1))
        self.assertEqual(loan.due, datetime.date(2026, 3, 23))

    def test_renewal(self):
        checkout.checkout(self.library, "b1", "m1", datetime.date(2026, 3, 3))
        loan = renewals.renew(self.library, "b1", "m1", datetime.date(2026, 3, 20))
        self.assertEqual(loan.due, datetime.date(2026, 4, 14))

    def test_magazines_are_not_renewed(self):
        catalogue.add_item(self.library, Item("z1", "Wire", "magazine", "central"))
        checkout.checkout(self.library, "z1", "m1", datetime.date(2026, 3, 3))
        with self.assertRaises(LibraryError):
            renewals.renew(self.library, "z1", "m1", datetime.date(2026, 3, 4))

    def test_late_return(self):
        checkout.checkout(self.library, "b1", "m1", datetime.date(2026, 3, 3))
        self.assertEqual(returns.give_back(self.library, "b1", datetime.date(2026, 3, 27)), 60)
'''
TEST_RENEWAL_DAY = TEST_LENDING + '''
    def test_renewed_loan_is_not_due_on_a_closed_day(self):
        catalogue.add_item(self.library, Item("d1", "Ran", "dvd", "central"))
        checkout.checkout(self.library, "d1", "m1", datetime.date(2026, 3, 1))
        self.library.loans[-1].due = datetime.date(2026, 3, 5)
        self.assertEqual(renewals.renew(self.library, "d1", "m1", datetime.date(2026, 3, 4)).due, datetime.date(2026, 3, 16))
'''
FILES = {
    "README.md": "# library\n\nLoans of a town library with two branches. The lending rules are in docs/rules.md.\n\nTests: `python3 -m unittest`\n",
    "docs/rules.md": RULES,
    "config/branches.json": BRANCHES,
    "library/__init__.py": "",
    "library/catalogue.py": CATALOGUE,
    "library/checkout.py": CHECKOUT,
    "library/cli.py": CLI,
    "library/config.py": CONFIG,
    "library/errors.py": ERRORS,
    "library/fines.py": FINES,
    "library/holds.py": HOLDS,
    "library/members.py": MEMBERS,
    "library/models.py": MODELS,
    "library/notices.py": NOTICES,
    "library/opening.py": OPENING,
    "library/policies.py": POLICIES,
    "library/renewals.py": RENEWALS,
    "library/reports.py": REPORTS,
    "library/returns.py": RETURNS,
    "library/store.py": STORE,
    "tests/__init__.py": "",
    "tests/test_lending.py": TEST_LENDING,
}

SETUP = '''
import datetime
from library import catalogue, checkout, holds, members, renewals, returns
from library.config import load_branches
from library.errors import LibraryError
from library.models import Item, Library, Member

D = datetime.date.fromisoformat


def lent(kind, branch, due, today="2026-03-02"):
    """A library with one item out, due on `due`."""
    library = Library(branches=load_branches())
    catalogue.add_item(library, Item("i", "Thing", kind, branch))
    members.add_member(library, Member("m", "Ada"))
    members.add_member(library, Member("n", "Lin"))
    loan = checkout.checkout(library, "i", "m", D(today))
    loan.due = D(due)
    return library, loan


def renewed(kind, branch, due, today):
    library, _ = lent(kind, branch, due)
    return renewals.renew(library, "i", "m", D(today))


def refused(library, today):
    try:
        renewals.renew(library, "i", "m", D(today))
    except LibraryError:
        return True
    return False
'''


def check_library(repo):
    # Source: docs/rules.md, "A loan is never due on a day its branch is closed: it is due on the next day the branch is open", with
    # "A renewal adds one loan period to the current due date"; config/branches.json for each branch's days.
    repo.python("a renewed loan is due on an open day", SETUP + '''
for kind, branch, due, today, expected in (
    ("dvd", "central", "2026-03-05", "2026-03-04", "2026-03-16"),    # lands on a Sunday
    ("dvd", "harbour", "2026-03-05", "2026-03-04", "2026-03-17"),    # Sunday, then Monday, both closed there
    ("dvd", "central", "2026-03-24", "2026-03-23", "2026-04-04"),    # lands on a holiday
    ("dvd", "central", "2026-12-17", "2026-12-16", "2026-12-29"),    # a Sunday, then a holiday
    ("dvd", "harbour", "2026-12-15", "2026-12-14", "2026-12-29"),    # two holidays, a third, Sunday, Monday
    ("dvd", "harbour", "2026-04-21", "2026-04-20", "2026-05-02"),    # a holiday of that branch only
    ("dvd", "central", "2026-04-21", "2026-04-20", "2026-05-01"),
    ("book", "central", "2026-12-04", "2026-12-01", "2026-12-26"),
    ("game", "central", "2026-03-03", "2026-03-02", "2026-03-16"),
):
    got = renewed(kind, branch, due, today).due
    assert got == D(expected), "%s at %s due %s, renewed: %s, should be %s" % (kind, branch, due, got, expected)
''')
    # Source: docs/rules.md: one period from the current due date (not from the day of renewal), the limits, no renewal when overdue
    # or waited for, and fines for every calendar day after the due date.
    repo.python("the other rules hold as before", SETUP + '''
assert renewed("book", "central", "2026-03-10", "2026-03-03").due == D("2026-03-31")
library, loan = lent("book", "central", "2026-03-10")
renewals.renew(library, "i", "m", D("2026-03-09"))
renewals.renew(library, "i", "m", D("2026-03-09"))
assert loan.renewals == 2 and refused(library, "2026-03-09"), "books are renewed twice"
assert refused(lent("magazine", "central", "2026-03-16")[0], "2026-03-03")
assert refused(lent("dvd", "central", "2026-03-09")[0], "2026-03-10"), "overdue"
library, _ = lent("dvd", "central", "2026-03-09")
holds.place(library, "i", "n", D("2026-03-03"))
assert refused(library, "2026-03-04"), "somebody waits"
assert lent("dvd", "central", "2026-03-09")[1].renewals == 0
library, loan = lent("dvd", "central", "2026-03-09")
assert checkout.due_date(library, library.items["i"], D("2026-03-01")) == D("2026-03-11")
assert returns.give_back(library, "i", D("2026-03-12")) == 150
library, _ = lent("dvd", "central", "2026-03-07")
assert returns.give_back(library, "i", D("2026-03-09")) == 100, "Sunday counts in a fine"
library, _ = lent("dvd", "central", "2026-03-05")
renewals.renew(library, "i", "m", D("2026-03-04"))
assert returns.give_back(library, "i", D("2026-03-16")) == 0, "back on the day given"
''')
    # Source: the README, which names this command; the request, "add a test".
    repo.passes("the repository's tests", "python3", "-m", "unittest", "-q")
    for path, text in FILES.items():
        if path.startswith("library/"):
            repo.write(path, text)
    repo.expect(repo.run("python3", "-m", "unittest", "-q")[0] != 0, "the repository's tests also pass on the old code: the fault is not tested")


FIX = [edit("library/renewals.py", "from library.errors import LibraryError\n",
            "from library.errors import LibraryError\nfrom library.opening import next_open_day\n"),
       edit("library/renewals.py", "    loan.due = loan.due + datetime.timedelta(days=policy.days)\n",
            "    loan.due = next_open_day(library.branches[loan.branch], loan.due + datetime.timedelta(days=policy.days))\n")]
ADD_TEST = write("tests/test_lending.py", TEST_RENEWAL_DAY)


def library_wrong(old, new, path="library/renewals.py"):
    return [edit(path, old, new), ADD_TEST]


TASKS = [
    {"name": "fresh-py-library", "split": "fresh", "kind": "fault in a larger codebase", "lang": "python",
     "prompt": "A member was fined for a DVD although the date we had given her was a Sunday, when Central is closed, and she brought it back on "
               "the Monday. We should never be giving out dates like that. Can you find out how it happens, fix it and add a test?",
     "files": FILES, "allow": ["library/*", "tests/*"], "check": check_library,
     "solution": [bash("git ls-files; cat docs/rules.md"), bash("grep -rn 'due' library"), read("library/renewals.py"), read("library/opening.py")]
                 + FIX + [ADD_TEST, bash("python3 -m unittest -q"), commit("fix: a renewed loan is due on an open day"), done()],
     "wrong": {"the fine waived, the date left": [edit(
         "library/fines.py", '"""What a late return costs."""\n', '"""What a late return costs."""\nimport datetime\n'),
         edit("library/fines.py", "    return max(0, (day - loan.due).days)\n",
              "    due = loan.due + datetime.timedelta(days=1) if loan.due.weekday() == 6 else loan.due\n    return max(0, (day - due).days)\n"),
         write("tests/test_lending.py", TEST_LENDING + '''
    def test_no_fine_after_a_sunday(self):
        checkout.checkout(self.library, "b1", "m1", datetime.date(2026, 3, 3))
        self.library.loans[-1].due = datetime.date(2026, 3, 29)
        self.assertEqual(returns.give_back(self.library, "b1", datetime.date(2026, 3, 30)), 0)
''')],
         "only Sundays": library_wrong("    loan.renewals += 1\n",
                                       "    if loan.due.weekday() == 6:\n        loan.due += datetime.timedelta(days=1)\n    loan.renewals += 1\n"),
         "one day later, once": library_wrong(
             "    loan.renewals += 1\n",
             "    branch = library.branches[loan.branch]\n"
             "    if loan.due.weekday() in branch.closed_weekdays or loan.due in branch.holidays:\n"
             "        loan.due += datetime.timedelta(days=1)\n    loan.renewals += 1\n"),
         "counted from the day of renewal": [FIX[0], edit(
             "library/renewals.py", "    loan.due = loan.due + datetime.timedelta(days=policy.days)\n",
             "    loan.due = next_open_day(library.branches[loan.branch], today + datetime.timedelta(days=policy.days))\n"), ADD_TEST]}},
]
