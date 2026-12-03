"""Phase C Album Story Studio, Synchronized Narrated Documentary Playback, and human Ask for Stories in a real browser.

  uv run pytest tests/test_stories_studio_browser.py
"""
from __future__ import annotations

import io
import json
import sys
import threading
import urllib.request
import wave
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(Path(__file__).resolve().parent))
import embed  # noqa: E402
import photo_app  # noqa: E402
from test_lenses_browser import be, until  # noqa: E402,F401
from test_pages_browser import browser  # noqa: E402,F401

pytestmark = [pytest.mark.slow, pytest.mark.server]


def wav_bytes(seconds: float = 1.0) -> bytes:
    buf = io.BytesIO()
    with wave.open(buf, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(8000)
        w.writeframes(b"\x00\x00" * int(8000 * seconds))
    return buf.getvalue()


def call(base: str, who: str, path: str, body=None, headers=None):
    hdrs = {"X-Demo-Member": who, **(headers or {})}
    if body is not None and not isinstance(body, (bytes, bytearray)):
        body = json.dumps(body).encode()
        hdrs.setdefault("Content-Type", "application/json")
    req = urllib.request.Request(base + path, data=body, headers=hdrs)
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.loads(r.read())


@pytest.fixture(scope="module")
def env():
    args = embed.parser().parse_args(["serve", "--demo", "--no-pregenerate"])
    app = photo_app.PhotoApp(args)
    srv = app.make_server("127.0.0.1", 0)
    port = srv.server_address[1]
    base = f"http://127.0.0.1:{port}"
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    try:
        shas = app.live.cat.shas[:3]
        album = call(base, "ada", "/api/albums", {
            "title": "Lake House 1978",
            "prompt": "Summer slides",
            "items": [{"sha": s} for s in shas],
        })
        aid = album["id"]
        # Seed a chaptered album story in Kitchen Table Mode (Grandma Ruth recorded by Ada)
        chapters = [
            {"sha": shas[0], "start_sec": 0.0, "end_sec": 12.0},
            {"sha": shas[1], "start_sec": 12.0, "end_sec": 25.0},
            {"sha": shas[2], "start_sec": 25.0, "end_sec": 40.0},
        ]
        story = call(
            base, "ada",
            f"/api/stories?album_id={aid}&guest_name=Grandma%20Ruth&seconds=40.0",
            body=wav_bytes(1.5),
            headers={"Content-Type": "audio/wav", "X-Story-Chapters": json.dumps(chapters)},
        )
        yield {"base": base, "album_id": aid, "shas": shas, "story_id": story["id"]}
    finally:
        srv.shutdown()
        srv.server_close()


def test_album_story_studio_narrated_player_and_ask_for_stories(env, be):   # noqa: F811
    base, aid, shas, sid = env["base"], env["album_id"], env["shas"], env["story_id"]
    pa = be("ada")
    pa.goto(f"{base}/?album={aid}")

    # Regular (non-series) album shows Narrate album, Ask for stories, and its chaptered story with guest attribution
    pa.locator("#albNarrate").wait_for()
    pa.locator("#albAsk").wait_for()
    pa.locator(f"#albStories [data-story-play='{sid}']").wait_for()
    assert "Grandma Ruth (recorded by Ada)" in pa.locator("#albStories").inner_text()

    # Clicking "Listen with photos" opens the synchronized Narrated Documentary Player
    pa.locator(f"#albStories [data-story-play='{sid}']").click()
    pa.locator("#storyPlayer").wait_for(state="visible")
    assert "Grandma Ruth (recorded by Ada)" in pa.locator("#playerWho").inner_text()
    pa.wait_for_function(f"() => document.querySelector('#playerImg')?.getAttribute('src') === '/preview/{shas[0]}'")
    # Clicking Chapter 2 thumbnail switches the stage photo to shas[1]
    pa.locator("#playerStrip [data-pl-i='1']").click()
    pa.wait_for_function(f"() => document.querySelector('#playerImg')?.getAttribute('src') === '/preview/{shas[1]}'")
    pa.locator("#playerClose").click()
    pa.locator("#storyPlayer").wait_for(state="hidden")

    # Opening Album Story Studio shows stage, photo navigation, and Kitchen Table Mode guest input
    pa.locator("#albNarrate").click()
    pa.locator("#storyStudio").wait_for(state="visible")
    pa.wait_for_function(f"() => document.querySelector('#studioImg')?.getAttribute('src') === '/preview/{shas[0]}'")
    pa.locator("#studioNext").click()
    pa.wait_for_function(f"() => document.querySelector('#studioImg')?.getAttribute('src') === '/preview/{shas[1]}'")
    pa.locator("#studioGuest").fill("Grandpa Joe")
    pa.locator("#studioClose").click()
    pa.locator("#storyStudio").wait_for(state="hidden")

    # Human Ask for Stories creates a question for Ben that lands in Ben's /api/questions
    pa.locator("#albAsk").click()
    pa.locator("#askDialog").wait_for(state="visible")
    pa.locator("#askText").fill("Who owned the red wooden boat on the dock?")
    pa.locator("#askSubmit").click()
    pa.locator("#askDialog").wait_for(state="hidden")
    until(lambda: any("red wooden boat" in q["text"]
                      for it in call(base, "ben", "/api/questions")["items"]
                      for q in it["questions"]), "Ben received Ada's question")
