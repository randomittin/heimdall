"""The benchmark tasks: dev (to tune on), held-out (to report) and fresh (written blind to any result, to report)."""
from .dev import TASKS as DEV
from .fresh_bugs import TASKS as FRESH_BUGS
from .fresh_changes import TASKS as FRESH_CHANGES
from .fresh_features import TASKS as FRESH_FEATURES
from .fresh_large import TASKS as FRESH_LARGE
from .held_large import TASKS as LARGE
from .held_small import TASKS as SMALL

TASKS = DEV + SMALL + LARGE + FRESH_BUGS + FRESH_FEATURES + FRESH_CHANGES + FRESH_LARGE
