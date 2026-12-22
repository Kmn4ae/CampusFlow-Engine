"""Shared multipart helpers used by both the receipt and bank routes.

Keeping read_form here (rather than in bank.py, which is a domain router) avoids a dependency
from api/routes.py onto api/bank.py and makes the data-flow easier to follow.
"""

from __future__ import annotations

from api.bank import _read_form as read_form  # re-export from bank until the implementation moves here

__all__ = ["read_form"]
