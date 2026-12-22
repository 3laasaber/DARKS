"""The Pi's sentences, in the language the app is set to.

Advice, findings and refusals are written in Arabic where they are decided,
often with a measurement in the middle. Rather than writing each of them twice,
they are translated once, here, on the way out: `locales/en.json` maps every
sentence (with `{}` where a value goes) to its English, and an answer to a
request that says `Accept-Language: en` goes through it.

The findings that quote printer.cfg and G-code are the other way round: they are
written in English and `locales/ar.json` holds their Arabic.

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
_SENTENCES = re.compile(rb'"(message|detail|remedy|recommendation|reason|cause)":"[A-Za-z\[{]')
#: Written by people, not by this program.
_OWN_WORDS = {
    "name", "name_ar", "name_en", "filename", "aliases", "tags", "notes", "note", "customer", "address",
}
MAX_BODY = 4 * 1024 * 1024


@lru_cache(maxsize=2)
def _catalogue(language: str) -> Tuple[Dict[str, str], List[Tuple[Pattern[str], str]]]:
    pairs = json.loads((Path(__file__).parent / "locales" / f"{language}.json").read_text("utf-8"))
    fixed = {said: meant for said, meant in pairs.items() if "{}" not in said}
    # Longest first, so a sentence is never taken for a shorter one it contains.
    templates = [
        (re.compile("(.+?)".join(re.escape(part) for part in said.split("{}")), re.S), meant)
        for said, meant in sorted(pairs.items(), key=lambda pair: -len(pair[0]))
        if "{}" in said
    ]
    return fixed, templates


def _fill(template: str, values: Tuple[str, ...], language: str) -> str:
    parts = template.split("{}")
    filled = parts[0]
    for value, rest in zip(values, parts[1:]):
        filled += (_translate(value, language) or value) + rest
    return filled


@lru_cache(maxsize=4096)
def _translate(text: str, language: str) -> Optional[str]:
    """`text` in `language`, or None when it is not one of this program's."""
    if bool(_ARABIC.search(text)) == (language == "ar"):
        return text
    fixed, templates = _catalogue(language)
    if text in fixed:
        return fixed[text]
    for pattern, meant in templates:
        found = pattern.fullmatch(text)
        if found:
            return _fill(meant, found.groups(), language)
    if language == "ar":
        return None
    # Two sentences joined, or a sentence and the list that follows it.
    for said, meant in fixed.items():
        if len(said) > 3 and text.startswith(said):
            rest = _translate(text[len(said):], language)
            if rest is not None:
                return meant + rest
    for pattern, meant in templates:
        found = pattern.match(text)
        if found and found.end() < len(text) and not pattern.pattern.endswith("(.+?)"):
            rest = _translate(text[found.end():], language)
            if rest is not None:
                return _fill(meant, found.groups(), language) + rest
    return None


def to_language(text: str, language: str) -> str:
    return _translate(text, language) or text


def translate_payload(value: Any, language: str) -> Any:
    if isinstance(value, str):
        return to_language(value, language)
    if isinstance(value, list):
        return [translate_payload(item, language) for item in value]
    if isinstance(value, dict):
        return {k: v if k in _OWN_WORDS else translate_payload(v, language) for k, v in value.items()}
    return value


def _needs_work(body: bytes, language: str) -> bool:
    if language == "en":
        return bool(_HAS_ARABIC.search(body))
    # Only the answers that carry a sentence; the rest are numbers.
    return len(body) < 512 * 1024 and bool(_SENTENCES.search(body))


class TranslatedAnswers:
    """Translates JSON answers into the language the client asked for."""

    def __init__(self, app: Any) -> None:
        self.app = app

    async def __call__(self, scope: Any, receive: Any, send: Any) -> None:
        wanted = b""
        if scope["type"] == "http":
            wanted = dict(scope.get("headers") or []).get(b"accept-language", b"")
        language = wanted[:2].lower().decode("latin-1")
        if language not in {"ar", "en"}:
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
            if _needs_work(body, language):
                body = json.dumps(
                    translate_payload(json.loads(body), language), ensure_ascii=False, separators=(",", ":")
                ).encode("utf-8")
            headers = [(k, v) for k, v in start["headers"] if k.lower() != b"content-length"]
            headers.append((b"content-length", str(len(body)).encode()))
            await send({**start, "headers": headers})
            await send({"type": "http.response.body", "body": body})

        await self.app(scope, receive, translated)
