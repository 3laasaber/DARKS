"""The Pi's Arabic sentences, in English, for an app that is set to English.

Advice, findings and refusals are written in Arabic where they are decided,
often with a measurement in the middle. Rather than writing each of them twice,
they are translated once, here, on the way out: `locales/en.json` maps every
sentence (with `{}` where a value goes) to its English, and an answer to a
request that says `Accept-Language: en` goes through it.

A sentence with no translation is sent as it is. Names people typed - files,
models, customers - are never touched.
"""

from __future__ import annotations

import json
import re
from functools import lru_cache
from pathlib import Path
from typing import Any, Dict, List, Optional, Pattern, Tuple

_ARABIC = re.compile("[\u0600-\u06ff]")
_HAS_ARABIC = re.compile(rb"[\xd8-\xdb][\x80-\xbf]")
#: Written by people, not by this program.
_OWN_WORDS = {
    "name", "name_ar", "name_en", "filename", "aliases", "tags", "notes", "note", "customer", "address",
}
MAX_BODY = 4 * 1024 * 1024


@lru_cache(maxsize=1)
def _catalogue() -> Tuple[Dict[str, str], List[Tuple[Pattern[str], str]]]:
    pairs = json.loads((Path(__file__).parent / "locales" / "en.json").read_text("utf-8"))
    fixed = {ar: en for ar, en in pairs.items() if "{}" not in ar}
    # Longest first, so a sentence is never taken for a shorter one it contains.
    templates = [
        (re.compile("(.+?)".join(re.escape(part) for part in ar.split("{}")), re.S), en)
        for ar, en in sorted(pairs.items(), key=lambda pair: -len(pair[0]))
        if "{}" in ar
    ]
    return fixed, templates


def _fill(english: str, values: Tuple[str, ...]) -> str:
    parts = english.split("{}")
    filled = parts[0]
    for value, rest in zip(values, parts[1:]):
        filled += (_translate(value) or value) + rest
    return filled


@lru_cache(maxsize=2048)
def _translate(text: str) -> Optional[str]:
    """English for `text`, or None when it is not one of this program's."""
    if not _ARABIC.search(text):
        return text
    fixed, templates = _catalogue()
    if text in fixed:
        return fixed[text]
    for pattern, english in templates:
        found = pattern.fullmatch(text)
        if found:
            return _fill(english, found.groups())
    # Two sentences joined, or a sentence and the list that follows it.
    for arabic, english in fixed.items():
        if len(arabic) > 3 and text.startswith(arabic):
            rest = _translate(text[len(arabic):])
            if rest is not None:
                return english + rest
    for pattern, english in templates:
        found = pattern.match(text)
        if found and found.end() < len(text) and not pattern.pattern.endswith("(.+?)"):
            rest = _translate(text[found.end():])
            if rest is not None:
                return _fill(english, found.groups()) + rest
    return None


def to_english(text: str) -> str:
    return _translate(text) or text


def translate_payload(value: Any) -> Any:
    if isinstance(value, str):
        return to_english(value)
    if isinstance(value, list):
        return [translate_payload(item) for item in value]
    if isinstance(value, dict):
        return {k: v if k in _OWN_WORDS else translate_payload(v) for k, v in value.items()}
    return value


class EnglishAnswers:
    """Translates JSON answers for a client that asks for English."""

    def __init__(self, app: Any) -> None:
        self.app = app

    async def __call__(self, scope: Any, receive: Any, send: Any) -> None:
        wanted = b""
        if scope["type"] == "http":
            wanted = dict(scope.get("headers") or []).get(b"accept-language", b"")
        if not wanted.lower().startswith(b"en"):
            await self.app(scope, receive, send)
            return

        start: Dict[str, Any] = {}
        held: List[bytes] = []

        async def translated(message: Any) -> None:
            if message["type"] == "http.response.start":
                headers = {k.lower(): v for k, v in message.get("headers") or []}
                length = int(headers.get(b"content-length") or 0)
                if headers.get(b"content-type", b"").startswith(b"application/json") and 0 < length <= MAX_BODY:
                    start.update(message)
                    return
                await send(message)
                return
            if not start or message["type"] != "http.response.body":
                await send(message)
                return
            held.append(message.get("body", b""))
            if message.get("more_body"):
                return
            body = b"".join(held)
            if _HAS_ARABIC.search(body):
                body = json.dumps(
                    translate_payload(json.loads(body)), ensure_ascii=False, separators=(",", ":")
                ).encode("utf-8")
            headers = [(k, v) for k, v in start["headers"] if k.lower() != b"content-length"]
            headers.append((b"content-length", str(len(body)).encode()))
            await send({**start, "headers": headers})
            await send({"type": "http.response.body", "body": body})

        await self.app(scope, receive, translated)
