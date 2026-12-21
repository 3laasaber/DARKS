"""The key an English sentence from the Pi is translated under.

Mirrors `ServerText.signature` in the app: the words, lower-cased, with every
number taken out. The two must agree, or a translation is silently not found.
"""

from __future__ import annotations

import re

NUMBER = re.compile(r"[0-9][0-9.]*")


def signature(text: str) -> str:
    text = re.sub(r"\{\d+\}", "0", text).lower()
    text = NUMBER.sub("_", text)
    text = re.sub(r"[^a-z]+", "_", text).lstrip("_")
    return text.rstrip("_")[:60]
