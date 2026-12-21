"""No screen mixes languages: every Arabic sentence has an English one."""

from __future__ import annotations

import ast
import json
import re
from pathlib import Path
from typing import Iterator, Optional

from fastapi import FastAPI
from fastapi.testclient import TestClient

from app import i18n
from app.power.outage import OutageRecord, PrintSnapshot

APP = Path(i18n.__file__).parent
ARABIC = re.compile("[\u0600-\u06ff]")
#: Search vocabulary, names that carry their own English, and push messages,
#: which are sent to the phone in the language of the household.
NOT_SENTENCES = ("search/", "notify/", "business/", "library/models.py", "library/store.py", "storage.py")


def template(node: ast.AST) -> Optional[str]:
    if isinstance(node, ast.Constant):
        return node.value if isinstance(node.value, str) else None
    if isinstance(node, ast.JoinedStr):
        return "".join(v.value if isinstance(v, ast.Constant) else "{}" for v in node.values)
    return None


def sentences(tree: ast.AST) -> Iterator[str]:
    for child in ast.iter_child_nodes(tree):
        if isinstance(child, ast.Expr) and isinstance(child.value, ast.Constant):
            continue  # a docstring
        text = template(child)
        if text is None:
            yield from sentences(child)
        elif ARABIC.search(text):
            yield text


def test_every_arabic_sentence_has_an_english_one():
    known = json.loads((APP / "locales" / "en.json").read_text("utf-8"))
    missing = [
        f"{path.relative_to(APP)}: {text[:70]}"
        for path in sorted(APP.rglob("*.py"))
        if path.name != "i18n.py" and not str(path.relative_to(APP)).startswith(NOT_SENTENCES)
        for text in sentences(ast.parse(path.read_text("utf-8")))
        if text not in known
    ]
    assert not missing, missing
    assert all(ar.count("{}") == en.count("{}") for ar, en in known.items())
    assert not [en for en in known.values() if ARABIC.search(en)]


def test_config_and_gcode_findings_are_arabic_for_an_arabic_app():
    """Every finding both validators and the pre-print check can produce."""
    left = []
    for path in ("klipper/validator.py", "gcode/validator.py", "preflight.py"):
        for node in ast.walk(ast.parse((APP / path).read_text("utf-8"))):
            if not isinstance(node, ast.Call):
                continue
            name = getattr(node.func, "attr", getattr(node.func, "id", ""))
            if name not in {"add", "GCodeIssue"}:
                continue
            spoken = [k.value for k in node.keywords if k.arg in {"message", "detail", "remedy", "label"}]
            spoken += node.args[{"klipper/validator.py": 3, "gcode/validator.py": 2}.get(path, 1):][:1]
            for text in filter(None, map(template, spoken)):
                said = text.replace("{}", "7")
                if not ARABIC.search(i18n.to_language(said, "ar")):
                    left.append(f"{path}: {text}")
    assert not left, left


def test_a_section_name_and_a_number_survive_in_arabic():
    said = "[stepper_z] position_min (-3) is not below position_max (-5)."
    assert i18n.to_language(said, "ar") == "في [stepper_z] قيمة position_min (-3) مش أقل من position_max (-5)."


def test_values_survive_translation():
    record = OutageRecord(
        id="1", cause="printer_power", detected_at=0, was_printing=True,
        snapshot=PrintSnapshot(filename="a.gcode", current_layer=412, total_layer=900),
    )
    advice = i18n.to_language(record.advice_ar(), "en")
    assert "at layer 412/900" in advice and "G28" in advice and not ARABIC.search(advice)


def test_two_sentences_joined_are_both_translated():
    joined = "كل جزء من البرج اتطبع بحرارة مختلفة، من تحت لفوق: " + "200, 210"
    english = i18n.to_language(joined, "en")
    assert "different temperature" in english and english.endswith("200, 210")


def test_someone_elses_words_are_left_alone():
    payload = {"name_ar": "متوازن", "filename": "متين", "title_ar": "متين", "detail": "كلام مش معروف"}
    assert i18n.translate_payload(payload, "en") == {**payload, "title_ar": "Strong"}


def test_only_an_english_client_gets_english():
    app = FastAPI()
    app.add_middleware(i18n.TranslatedAnswers)

    @app.get("/x")
    def x() -> dict:
        return {"detail_ar": "نوزل", "message": "الطابعة مش متوصلة.", "n": 1}

    client = TestClient(app)
    arabic = client.get("/x", headers={"Accept-Language": "ar"}).json()
    english = client.get("/x", headers={"Accept-Language": "en"}).json()
    assert arabic["message"] == "الطابعة مش متوصلة."
    assert english == {"detail_ar": "نوزل", "message": "The printer is not connected.", "n": 1}
