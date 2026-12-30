"""The benchmark tasks: dev (to tune on) and held-out (to report)."""
from .dev import TASKS as DEV
from .held_small import TASKS as SMALL

TASKS = DEV + SMALL
