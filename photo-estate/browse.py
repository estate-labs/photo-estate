"""
browse.py — finding photos in the photo app (`embed.py serve`): the search language, the ranked and
browsed lists, and the same searches as an agent's tools (estate_mcp.py) ask them.

  GET /api/search    ?q= (words, names, places, key:value filters) and the facet params -> a page of results
                     (`kind=video|photo` or `is:video` in q: only those; a video found by words carries `at`,
                     the seconds into it where they match best; `is:private`, `is:held`, `is:withdrawn` in q:
                     the member's own private photos, private.py)
  GET /api/similar   ?sha= -> photos that look like it
  GET /api/photos/<sha>  one photo as /api/search gives it (404 if unknown or private to someone else)
  GET /api/facets    counts per facet value under the current filters
  GET /api/periods   the Library's Years and Months: a card each, with its cover
  GET /api/layout    a byte per photo: the shapes of the Library's photos, in /api/search's order
  GET /api/log       ?ev=open|share&sha=&pos= : a photo opened or shared from a result list (query log)

  Browse.handle(method, path, qs, body, headers, member) -> (status, body, content type, Cache-Control[, headers]) or None
  Browse.find / row / faces / overview            what estate_mcp.py's tools are made of (each for a member)

Every answer is worked out from the catalog being served (catalog.Live), read once per request, as the member
the request is for sees it: Live.visible_for(member), the one way to ask (multiplayer: one member's filters
hide nothing for another). A photo private to someone else does not exist for them: a sha of one (similar,
stack, an agent's `like`), an event or trip only it is in, or a person or place only it shows is answered as
one the library does not have. A `limit` or `cursor` that is not a whole number raises http_util.HTTPError (400),
which PhotoApp answers.
"""
from __future__ import annotations

import hashlib
import json
import re
import sqlite3
import threading
import time
from collections import Counter, OrderedDict
from datetime import datetime, timezone
from pathlib import Path

import numpy as np

import ocr
from catalog import COMMON_WORDS, Catalog, Live, View, chunks, is_screenshot
from http_util import int_param

filter_re = re.compile(r'\b(place|camera|album|person|people|year|date|event|trip|is|text):("([^"]*)"|(\S+))', re.I)
quoted_text_re = re.compile(r'"([^"]+)"|\u201c([^\u201d]+)\u201d')
sha_re = re.compile(r"^[0-9a-f]{64}$")
photo_re = re.compile(r"^/api/photos/([0-9a-f]{64})$")

# Life-stage words paired with a single person whose `persons.born` ('YYYY' or 'YYYY-MM') is known:
# narrows the search to (min_months, max_months) of age so "matthew baby" only searches when Matthew was 0-2.
LIFE_STAGES: dict[str, tuple[int, int, str]] = {
    "newborn": (0, 6, "newborn"),
    "baby": (0, 24, "baby"),
    "infant": (0, 18, "infant"),
    "toddler": (12, 48, "toddler"),
    "preschooler": (36, 72, "preschooler"),
    "kid": (36, 156, "kid"),
    "child": (36, 156, "child"),
    "teen": (156, 240, "teen"),
    "teenager": (156, 240, "teen"),
}

# Names and places in a typed search ("ben and matthew on a beach", "ben san diego") are filters, not
# words for the image model: it doesn't know who anyone is, and it can only guess a place from how it
# looks (a sunny Florida street passes for San Diego). A person's full name always counts, and a
# first name when one person has it. A place counts if the library has photos there: a city, region
# or country. A name or place that's also an everyday word ("sunny", "celebration", "golden") counts
# only when capitalized ("Sunny's" too). People: photos with all of them; places: any of them.
joiners = {"\0": {"and", "&", "+", "with", ","}, "\1": {"in", "at", "from", "near", "around", "to", "and", "or", ","}}
filler = {"photo", "photos", "picture", "pictures", "pic", "pics", "of", "the", "all", "show", "me", "find",
          "trip", "trips", "visit", "as", "a", "an"}

# Query-string keys the query log leaves out: paging and view options, not what was asked
unlogged = {"cursor", "limit", "dedupe", "shots", "ev", "sha", "pos"}


def now() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def js(o, code: int = 200):
    return code, json.dumps(o, separators=(",", ":")).encode(), "application/json", "no-store"


def read_words(c: Catalog, text: str, known=None):
    """'ben and matthew in san diego' -> (['Ben Lam', 'Matthew Lam'], ['San Diego'], ''). `known(kind, name)`
    ("who" or "where"): whether the member asking may be shown a photo of that person or place; a name only
    their unshared photos carry is read as a plain word, as one the library does not have."""
    names, places, parts, at = [], [], [], 0
    for m in c.word_re.finditer(text):
        word = m.group("who") or m.group("where")
        key, capital = word.lower(), word[0].isupper() or m.group(3)
        if m.group("who"):
            if key in COMMON_WORDS and not capital:
                continue
            mark, got, val = "\0", names, c.who[key]
        else:
            if key in c.common_place and not capital:
                continue
            mark, got, val = "\1", places, c.where[key]
        if known is not None and not known("who" if mark == "\0" else "where", val):
            continue
        parts += [text[at:m.start()], mark]
        at = m.end()
        if val not in got:
            got.append(val)
    if not names and not places:
        return [], [], text
    toks = re.findall(r"[\0\1]|,|[^\s,\0\1]+", " ".join(parts + [text[at:]]))
    keep = [t for i, t in enumerate(toks) if t not in "\0\1" and not any(
        t.lower() in joiners[mk] for mk in toks[max(0, i - 1):i] + toks[i + 1:i + 2] if mk in joiners)]
    rest = " ".join(keep).strip(" ,")
    everything = filler | joiners["\0"] | joiners["\1"]
    return names, places, "" if all(t.lower() in everything for t in rest.split()) else rest


def parse(view: View, q: str):
    """Split 'beach place:oregon year:2010 text:costco' into free text, typed filter mask, OCR text filters, and typed people."""
    c = view.cat
    mask, applied, scope, text_filters, typed_people = np.ones(c.N, bool), [], None, [], []
    for m in filter_re.finditer(q):
        key, val = m.group(1).lower(), (m.group(3) if m.group(3) is not None else m.group(4))
        v = val.lower().strip()
        if key in ("place", "camera", "album", "person", "people"):
            arr = c.cols["person" if key == "people" else key]
            mask &= np.fromiter((v in x for x in arr), bool, len(arr))
            if key in ("person", "people") and v:
                typed_people.append(val.strip())
        elif key == "year":
            lo, _, hi = v.partition("-")
            if lo.isdigit():
                mask &= (c.year >= int(lo)) & (c.year <= int(hi if hi.isdigit() else lo))
        elif key == "date":
            mask &= np.fromiter((w.startswith(v) for w in c.when), bool, len(c.when))
        elif key in ("event", "trip") and v.lstrip("-").isdigit():
            mask &= (c.event_of if key == "event" else c.trip_of) == int(v)
            scope = scope_for(view, key, int(v)) or scope
            val = (scope or {}).get("title") or val
        elif key == "is" and v in ("fav", "favorite", "favourite"):
            mask &= view.fav
        elif key == "is" and v in ("video", "videos", "photo", "photos"):
            mask &= c.video if v.startswith("video") else ~c.video
        elif key == "is" and v in ("private", "held", "withdrawn"):   # the member's own private photos (private.py)
            mask &= view.private_mask(None if v == "private" else v)
        elif key == "text" and v:
            text_filters.append(val.strip())
        else:
            continue
        applied.append(f"{key}:{val}")
    rem = filter_re.sub(" ", q)
    for m in quoted_text_re.finditer(rem):
        val = (m.group(1) if m.group(1) is not None else m.group(2)).strip()
        if val:
            text_filters.append(val)
            applied.append(f"text:{val}")
    text = re.sub(r"\s+", " ", quoted_text_re.sub(" ", rem)).strip()
    return text, mask, applied, scope, text_filters, typed_people


def _life_stage_range(c: Catalog, born: str, min_m: int, max_m: int) -> tuple[int, int, str] | None:
    """Convert a person's `born` ('YYYY' or 'YYYY-MM') and age span in months into (lo_ym, hi_ym, label)."""
    m = re.fullmatch(r"(\d{4})(?:-(\d{2}))?", born.strip())
    if not m:
        return None
    y = int(m.group(1))
    if m.group(2):
        mo = int(m.group(2))
        if not 1 <= mo <= 12:
            return None
        lo_abs = y * 12 + (mo - 1) + min_m
        hi_abs = y * 12 + (mo - 1) + max_m
    else:
        lo_abs = y * 12 + min_m
        hi_abs = y * 12 + 11 + max_m
    lo_y, hi_y = lo_abs // 12, hi_abs // 12
    span = str(lo_y) if lo_y == hi_y else f"{lo_y}-{hi_y}"
    return lo_abs - c.m0, hi_abs - c.m0, span


def scope_for(v: View, kind: str, ident: int):
    """An event or trip as the member may be told of it: its title and dates, and how many of its photos they
    may be shown (None when they may be shown none: then, for them, there is no such event)."""
    c = v.cat
    got = c.scope_of(kind, ident)
    if not got:
        return None
    of = (c.event_of if kind == "event" else c.trip_of) == ident
    mine = of & v.shared
    if not mine.any():
        return None
    if mine.sum() != of.sum():   # some of its photos are not theirs to see: its count and dates are of the rest
        when = sorted(w for w in c.when[mine] if w)
        got.update(n=int(mine.sum()), start=when[0] if when else None, end=when[-1] if when else None)
    return got


def view_masks(v: View, qs: dict, masks: dict, text: str, similar: bool) -> bool:
    """The view options, for browsing and filtering (no words to rank by, not "More like this"), as the
    iPhone app has them: screenshots out (`shots=0`), and stacks shown as their top photo (`dedupe=1`) by
    the library-wide flag the iPhone uses too, so a count is the count of what shows, and a cursor is a
    position in that list. True when browsing: take() then skips nothing page by page.
    Stacks collapse in every list, a ranked one too, except the list that is one stack's photos."""
    if (qs.get("dedupe") or ["1"])[0] == "1" and "stack" not in masks:
        masks["dup"] = ~v.dup
    if text or similar:
        return False
    # Explicit `text:` OCR searches bypass "Hide screenshots" so receipts & screenshots always appear.
    if "text" not in masks and (qs.get("shots") or ["1"])[0] == "0":
        masks["shots"] = ~v.cat.shot
    return True


class Browse:
    def __init__(self, live: Live, encoder, db: str, model: str, query_log: Path,
                 match_floor: float, match_window: float, best_window: float):
        self.live, self.encoder, self.db, self.model = live, encoder, db, model
        self.match_floor, self.match_window, self.best_window = match_floor, match_window, best_window
        self.lru, self.lru_lock = OrderedDict(), threading.Lock()
        self._born_cache: tuple[float, dict[str, str]] = (0.0, {})
        # Every search, page of results, and photo opened or shared from one, one JSON object per line.
        # This is the raw material for choosing evaluation queries from real use; nothing reads it back.
        self.qlog, self.qlog_lock = query_log, threading.Lock()

    # -- caching --------------------------------------------------------------------------------

    def remember(self, key, make, member: int | None = None):
        """Small cache so paging through one search doesn't redo the text encoding and the ranking. An entry
        is the catalog generation's it was made in (Live.generation): one made while the catalog was
        replaced, what anyone hides changed, or a favourite set is not kept, and none is found again in a
        later generation. One member's entry is never another's: `member` is part of the key."""
        gen = self.live.generation
        key = (gen, member, key)
        with self.lru_lock:
            if key in self.lru:
                self.lru.move_to_end(key)
                return self.lru[key]
        val = make()
        with self.lru_lock:
            if self.live.generation == gen:
                self.lru[key] = val
                while len(self.lru) > 24:
                    self.lru.popitem(last=False)
        return val

    def forget(self) -> None:
        """Drop every cached mask and ranking: the catalog, or a favourite, has changed. (They would not be
        used again anyway, being an earlier generation's; this only frees them.)"""
        with self.lru_lock:
            self.lru.clear()

    def text_vec(self, text: str):
        return self.remember(("text", text), lambda: self.encoder.text(text))

    # -- reading a query ------------------------------------------------------------------------

    def place_mask(self, c: Catalog, place: str):
        def make():
            rx = re.compile(r"(?<!\w)" + re.escape(place.lower()) + r"(?!\w)")
            return np.fromiter((bool(rx.search(x)) for x in c.cols["place"]), bool, c.N)
        return self.remember(("place", place), make)

    def known(self, v: View):
        """read_words' `known`, for this member: a person or a place counts only if they may be shown a photo of
        it. None when they may be shown every photo (nothing to ask)."""
        if v.shared.all():
            return None
        return lambda kind, name: bool((v.shared & (v.cat.person_mask(name) if kind == "who"
                                                    else self.place_mask(v.cat, name))).any())

    def select(self, v: View, qs: dict):
        """Query string -> one mask per kind of filter, the free text, and the event/trip in scope."""
        c, masks = v.cat, {}
        for k, f in c.single.items():
            if qs.get(k):
                masks[k] = np.isin(f["codes"], [f["ix"][x] for x in qs[k] if x in f["ix"]])
        for k, f in c.multi.items():
            if qs.get(k):
                each = []
                for x in qs[k]:
                    m = np.zeros(c.N, bool)
                    if x in f["ix"]:
                        m[f["rows"][f["codes"] == f["ix"][x]]] = True
                    each.append(m)
                masks[k] = (np.logical_and if k == "person" else np.logical_or).reduce(each)
        lo, hi = c.month_index((qs.get("from") or [""])[0]), c.month_index((qs.get("to") or [""])[0], end=True)
        if lo is not None or hi is not None:
            masks["date"] = (c.ym >= (lo if lo is not None else 0)) & (c.ym <= (hi if hi is not None else c.nmonths))
        if (qs.get("fav") or ["0"])[0] == "1":
            masks["fav"] = v.fav
        if (kind := (qs.get("kind") or [""])[0]) in ("video", "photo"):
            masks["kind"] = c.video if kind == "video" else ~c.video
        if (qs.get("hidden") or ["0"])[0] == "1":   # what the member's filters hide (of what they may be shown)
            masks["hidden"] = ~v.visible
        lib_scope = (qs.get("scope") or [""])[0]
        if lib_scope == "everyone":
            masks["scope"] = ~v.only_private_mask()
        elif lib_scope == "mine" and v.member is not None:
            masks["scope"] = v.sharer_mask(v.member)
        elif lib_scope == "private":
            masks["scope"] = v.private_mask()
        if qs.get("sharer"):
            mids = [int(x) for x in qs["sharer"] if x.lstrip("-").isdigit()]
            if mids:
                masks["sharer"] = np.logical_or.reduce([v.sharer_mask(mid) for mid in mids])
        one = c.index.get((qs.get("stack") or [""])[0])
        if one is not None and not v.shared[one]:
            one = None        # a photo they may not be shown: as a sha the library does not have
        if one is not None:   # the photos of one stack, named by any of them
            masks["stack"] = v.stack_of == v.stack_of[one] if v.stack_of[one] >= 0 else np.arange(c.N) == one
        scope = None
        ev = (qs.get("event") or [""])[0]
        if ev.lstrip("-").isdigit():
            masks["event"] = c.event_of == int(ev)
            scope = scope_for(v, "event", int(ev))
        elif len(qs.get("trip") or []) == 1 and qs["trip"][0].lstrip("-").isdigit():
            scope = scope_for(v, "trip", int(qs["trip"][0]))
        text, typed, applied, typed_scope, text_filters, typed_people = parse(v, (qs.get("q") or [""])[0].strip())
        if applied:
            masks["typed"] = typed
        for tf in qs.get("text") or []:
            if tf.strip():
                text_filters.append(tf.strip())
                applied.append(f"text:{tf.strip()}")
        if text_filters:
            masks["text"] = np.logical_and.reduce([self._text_mask(c, tf) for tf in text_filters])
        orig_text = text
        names, places, rest = read_words(c, text, self.known(v))
        if (names or places) and (qs.get("names") or ["1"])[0] != "0":
            if names:
                masks["names"] = np.logical_and.reduce([c.person_mask(n) for n in names])
            if places:
                masks["places"] = np.logical_or.reduce([self.place_mask(c, p) for p in places])
            text = rest
        has_date_filter = "date" in masks or any(f.startswith(("year:", "date:")) for f in applied)
        if text and not has_date_filter:
            target_people: list[str] = list(dict.fromkeys([
                *(qs.get("person") or []),
                *(names if "names" in masks else []),
                *c.resolve_people(typed_people),
            ]))
            if target_people:
                born_map = {p: b for p in target_people if (b := self._born_of(c, p))}
                if born_map:
                    for tok in re.findall(r"[a-z]+", text.lower()):
                        if tok not in LIFE_STAGES:
                            continue
                        min_m, max_m, label = LIFE_STAGES[tok]
                        chosen = self._pick_life_stage_person(c, orig_text, target_people, tok, born_map, masks, min_m, max_m)
                        if chosen and (span := _life_stage_range(c, born_map[chosen], min_m, max_m)) is not None:
                            lo_ym, hi_ym, years = span
                            masks["life_stage"] = (c.ym >= lo_ym) & (c.ym <= hi_ym)
                            applied.append(f"age:{label} ({years})")
                            rem_toks = [t for t in re.split(r"\s+", text) if t and re.sub(r"[^a-z]", "", t.lower()) != tok]
                            rem_text = " ".join(rem_toks).strip(" ,")
                            everything = filler | joiners["\0"] | joiners["\1"]
                            text = "" if not rem_text or all(t.lower() in everything for t in rem_text.split()) else rem_text
                        break
        return masks, text, applied, scope or typed_scope, names, places, typed_people

    def _pick_life_stage_person(
        self,
        c: Catalog,
        orig_text: str,
        target_people: list[str],
        stage_tok: str,
        born_map: dict[str, str],
        masks: dict,
        min_m: int,
        max_m: int,
    ) -> str | None:
        """Choose which person a life-stage word ('baby', 'toddler', 'kid', 'teen', ...) applies to.
        Single person -> that person; multiple people -> prefer the person immediately adjacent to the
        life-stage word (e.g. 'baby Ben and Carolyn'), else the only person with a known birth date,
        else the unique person whose life-stage window overlaps the co-appearing people."""
        if len(target_people) == 1:
            p = target_people[0]
            return p if p in born_map else None
        # 1. Adjacency in the original query ("baby Ben and Carolyn", "Ben baby and Carolyn")
        for m in c.word_re.finditer(orig_text):
            who = m.group("who")
            if not who:
                continue
            val = c.who.get(who.lower())
            if val not in born_map:
                continue
            before = re.findall(r"[a-z]+", orig_text[:m.start()].lower())
            after = re.findall(r"[a-z]+", orig_text[m.end():].lower())
            if (before and before[-1] == stage_tok) or (after and after[0] == stage_tok):
                return val
        # 2. Only one of the mentioned people has a known birth date
        if len(born_map) == 1:
            return next(iter(born_map))
        # 3. Disambiguate by which candidate actually overlaps the combined person mask
        base = masks.get("names")
        if base is not None:
            viable = []
            for p, born in born_map.items():
                if (span := _life_stage_range(c, born, min_m, max_m)) is not None:
                    lo_ym, hi_ym, _ = span
                    if (base & (c.ym >= lo_ym) & (c.ym <= hi_ym)).any():
                        viable.append(p)
            if len(viable) == 1:
                return viable[0]
        return None

    def _born_of(self, c: Catalog, name: str) -> str | None:
        """Look up a person's `born` ('YYYY' or 'YYYY-MM'), refreshing from SQLite every 15s so /people edits take effect immediately."""
        now_t = time.monotonic()
        ts, cached = self._born_cache
        if now_t - ts > 15.0 and self.db:
            fresh = dict(c.person_born)
            try:
                con = sqlite3.connect(self.db, timeout=5)
                try:
                    for nm, b in con.execute("SELECT name, born FROM persons WHERE born IS NOT NULL AND trim(born) != ''"):
                        fresh[str(nm)] = str(b).strip()[:7]
                finally:
                    con.close()
            except sqlite3.OperationalError:
                pass
            self._born_cache = (now_t, fresh)
            cached = fresh
        return cached.get(name) or c.person_born.get(name)

    def _text_mask(self, c: Catalog, query: str) -> np.ndarray:
        """Photos whose OCR text (`c.ocr`) matches `query` (memoized per catalog generation)."""
        def build() -> np.ndarray:
            m = np.zeros(c.N, bool)
            if not c.ocr:
                return m
            fq = ocr.fts_query(query)
            toks = [t.lower() for t in re.findall(r"[\w]+", query) if t]
            if not fq or not toks:
                return m

            def matches(txt: str) -> bool:
                words = [w.lower() for w in re.findall(r"[\w]+", txt)]
                if not words:
                    return False
                wset = set(words)
                return all(t in wset for t in toks[:-1]) and any(w.startswith(toks[-1]) for w in words)

            fts_ready = False
            con = sqlite3.connect(self.db, timeout=30)
            try:
                fts_ready = con.execute("SELECT 1 FROM search LIMIT 1").fetchone() is not None
                if fts_ready:
                    for sha, in con.execute("SELECT sha256 FROM search WHERE search MATCH ?", (fq,)):
                        txt = c.ocr.get(sha)
                        if txt and matches(txt) and (i := c.index.get(sha)) is not None:
                            m[i] = True
            except sqlite3.OperationalError:
                fts_ready = False
            finally:
                con.close()
            if not fts_ready:
                for sha, txt in c.ocr.items():
                    if matches(txt) and (i := c.index.get(sha)) is not None:
                        m[i] = True
            return m

        return self.remember(("text_mask", query.strip().lower()), build)

    # -- the query log --------------------------------------------------------------------------

    def record(self, headers, ev: str, qs: dict, **fields):
        line = {"ts": now(), "ev": ev,
                "params": {k: v if len(v) > 1 else v[0] for k, v in qs.items() if k not in unlogged},
                **{k: v for k, v in fields.items() if v is not None},
                "who": headers.get("Tailscale-User-Login"), "ua": headers.get("User-Agent")}
        try:
            with self.qlog_lock, self.qlog.open("a") as f:
                f.write(json.dumps(line, ensure_ascii=False, separators=(",", ":")) + "\n")
        except OSError as e:  # never fail a search because the log can't be written
            print(f"query log: {e}", flush=True)

    # -- http -----------------------------------------------------------------------------------

    def handle(self, method: str, path: str, qs: dict, body, headers, member: int | None = None):
        """One request for `member` (members.id) -> (status, body bytes, content type, Cache-Control[, headers]),
        or None if it isn't ours."""
        if method != "GET":
            return None
        v = self.live.visible_for(member)
        c = v.cat
        one = lambda k, d="": (qs.get(k) or [d])[0]
        if path in ("/api/search", "/api/similar"):
            return self.search(v, path, qs, headers)
        if path == "/api/moments":
            people = qs.get("person") or []
            moments = {sha: t for sha, t in c.person_moments(people).items()
                       if (idx := c.index.get(sha)) is not None and v.shared[idx]}
            return js({"moments": moments})
        if (pm := photo_re.match(path)) is not None:
            sha = pm[1]
            i = c.index.get(sha)
            if i is None or not v.shared[i]:
                return js({"error": "unknown photo"}, 404)
            row = dict(v.row(sha), **({"stack": int(v.stack_n[i]), "stack_of": c.shas[v.stack_of[i]]} if v.stack_n[i] > 1 else {}))
            if v.stack_n[i] > 1 and (clip := row.get("live") or v.stack_live.get(int(v.stack_of[i]))):
                row["stack_live"] = clip
            if sha in c.ocr:
                row["ocr"] = c.ocr[sha]
            if row.get("kind") == "video":
                if (vm := c.video_moments(sha)):
                    row["moments"] = vm
                if (qp := qs.get("person")) and (at := c.person_moment(sha, qp)) is not None:
                    row["at"] = at
            return js(row)
        if path == "/api/log":  # the page reports photos opened or shared from a result list
            if one("ev") in ("open", "share") and sha_re.match(one("sha")):
                pos = one("pos")
                self.record(headers, one("ev"), qs, sha=one("sha"), pos=int(pos) if pos.isdigit() else None)
            return 204, b"", "text/plain", "no-store"
        if path == "/api/facets":
            masks, text = self.select(v, qs)[:2]
            view_masks(v, qs, masks, text, bool(one("sha")))
            return js(v.facet_counts(masks))
        if path == "/api/periods":   # the Library's Years and Months
            masks, text = self.select(v, qs)[:2]
            view_masks(v, qs, masks, "", False)
            mask, sort = v.combine(masks), one("sort") or "new"
            key = ("periods", sort, tuple(sorted((k, tuple(x)) for k, x in qs.items())))

            def make():
                by_time = c.oldest if sort == "old" else c.newest
                return {**v.periods(by_time[mask[by_time]]), "matching": int(mask.sum()), "total": v.info["total"]}
            return js(self.remember(key, make, member))
        if path == "/api/layout":    # the shapes of the Library's photos, in /api/search's order
            masks, text = self.select(v, qs)[:2]
            view_masks(v, qs, masks, "", False)
            sort = one("sort") or "new"
            if sort in ("best", "best-month") and c.best is None:
                sort = "new"
            key = ("layout", sort, tuple(sorted((k, tuple(x)) for k, x in qs.items())))
            out = self.remember(key, lambda: c.shapes(c.browse_order(v.combine(masks), sort)), member)
            return 200, out, "application/octet-stream", "no-cache", {"ETag": f'"{hashlib.md5(out).hexdigest()}"'}
        return None

    def search(self, v: View, path: str, qs: dict, headers):
        """/api/search and /api/similar: one page of a ranked or browsed list."""
        c = v.cat
        one = lambda k, d="": (qs.get(k) or [d])[0]
        t = time.time()
        limit = int_param(qs, "limit", 120, min=1, max=500)        # http_util.HTTPError 400 when not a number
        start = int_param(qs, "cursor", 0, min=0)
        per_event = int_param(qs, "per_event", 0, min=0, max=100)
        masks, text, applied, scope, names, places, typed_people = self.select(v, qs)
        deduped = view_masks(v, qs, masks, text, path == "/api/similar")
        mask = v.combine(masks)
        sha = one("sha")
        if path == "/api/similar" and (sha not in c.index or not v.shared[c.index[sha]]):   # (one they may not be shown: the same)
            return js({"error": "unknown photo"}, 404)
        by_default = "best" if "stack" in masks else "old" if scope else "new"   # a stack: its top photo first
        sort = one("sort") or by_default
        if sort in ("best", "best-month") and c.best is None:   # a catalog with no scorers: as if nothing was asked
            sort = "old" if scope or "stack" in masks else "new"
        if path == "/api/similar":
            sort = "match"            # by likeness: there is no other order to choose
        elif text and sort != "best":
            sort = "match"            # words to rank by: the closest match first, unless the best was asked for
        key = (path, sha, text, sort, tuple(sorted((k, tuple(v)) for k, v in qs.items()
                                                   if k not in ("cursor", "limit"))))

        def ranked():
            if path == "/api/similar":
                vec = c.M[c.index[sha]]
            elif text:
                vec = self.text_vec(text)
            else:  # nothing to rank by: what the filters select, by time
                return c.browse_order(mask, sort)
            sims = np.where(mask, c.sims(vec), -np.inf)
            if path == "/api/similar":
                sims[c.index[sha]] = -np.inf
            else:  # only what matches the words: near the best match, and above the floor
                finite = sims[np.isfinite(sims)]
                top = float(finite.max()) if len(finite) else -np.inf
                # Unquoted search is visual-first: only fall back to OCR hits when SigLIP finds
                # no visual match above match_floor (e.g. brand names, receipts, serial numbers).
                # For explicit text-in-photo search, quote the phrase ("baby") or use text:baby.
                if text and c.ocr and top < self.match_floor:
                    ocr_hits = self._text_mask(c, text) & mask
                    if ocr_hits.any():
                        boost = self.match_floor + 0.05
                        sims = np.where(ocr_hits, np.maximum(sims, boost), sims)
                sims[sims < max(self.match_floor, sims.max() - self.match_window)] = -np.inf
                if sort == "best":    # the closest matches only (see BEST_WINDOW), the best of them first
                    sims[sims < sims.max() - self.best_window] = -np.inf
                    found = np.flatnonzero(np.isfinite(sims))
                    return found[np.argsort(c.scored()[1][found], kind="stable")]
            return np.argsort(-sims)[: int(np.isfinite(sims).sum())]

        order = self.remember(key, ranked, v.member)
        if per_event > 0 and len(order):
            ev_seen: Counter = Counter()
            ev_arr = c.event_of
            kept_idx = []
            for idx in order.tolist():
                ev_id = ev_arr[idx]
                if ev_id is not None:
                    if ev_seen[ev_id] >= per_event:
                        continue
                    ev_seen[ev_id] += 1
                kept_idx.append(idx)
            order = np.asarray(kept_idx, dtype=order.dtype)
        results, hidden, nxt = v.take(order, start, limit, one("dedupe", "1") == "1" and not deduped)
        if text and path != "/api/similar" and any(r.get("kind") == "video" for r in results):
            vec = self.text_vec(text)     # where in each video the words match best: the viewer starts there
            for r in results:
                if r.get("kind") == "video" and (at := c.moment(str(r["sha"]), vec)) is not None:
                    r["at"] = at
        want_people: list[str] = list(dict.fromkeys([*(qs.get("person") or []), *names, *typed_people]))
        if want_people and path != "/api/similar" and any(r.get("kind") == "video" for r in results):
            resolved = c.resolve_people(want_people)
            for r in results:
                if r.get("kind") == "video" and "at" not in r and (at := c.person_moment(str(r["sha"]), want_people, resolved=resolved)) is not None:
                    r["at"] = at
        self.record(headers, "similar" if path == "/api/similar" else "search", qs, sha=one("sha") or None, text=text,
                    filters=applied, people=names, places=places, cursor=start, matching=int(len(order)),
                    ms=round((time.time() - t) * 1000),
                    top=[r["sha"] for r in results[:20]] if start == 0 else None)
        return js({"results": results, "next": nxt, "hidden": hidden, "total": v.info["total"],
                   "matching": int(len(order)), "text": text, "filters": applied, "people": names, "places": places,
                   "scope": scope, "sort": sort, "ms": round((time.time() - t) * 1000)})

    def ui_search(self, q: str, *, sort: str = "", limit: int = 20, offset: int = 0, dedupe: bool = True,
                  member: int | None = None, per_event: int | None = None, kind: str | None = None,
                  date_from: str | None = None, date_to: str | None = None, screenshots: bool | None = None) -> dict:
        """The web search bar's exact /api/search mechanism for MCP (estate_mcp.py): query parser, view masks,
        OCR boost, best_window, burst dedupe, per_event cap, and in-memory result cache, all through live.visible_for(member)."""
        v = self.live.visible_for(member)
        qs: dict[str, list[str]] = {
            "q": [q],
            "limit": [str(max(1, min(int(limit), 500)))],
            "cursor": [str(max(0, int(offset)))],
            "dedupe": ["1" if dedupe else "0"],
        }
        if sort:
            qs["sort"] = [sort]
        if per_event is not None and int(per_event) > 0:
            qs["per_event"] = [str(int(per_event))]
        if kind in ("photo", "video"):
            qs["kind"] = [kind]
        if date_from:
            qs["from"] = [str(date_from)]
        if date_to:
            qs["to"] = [str(date_to)]
        if screenshots is False:
            qs["shots"] = ["0"]
        code, body, *_ = self.search(v, "/api/search", qs, {})
        data = json.loads(body)
        if code >= 400:
            raise ValueError(data.get("error") or f"search failed ({code})")
        return data

    # -- for an agent (estate_mcp.py) -----------------------------------------------------------
    # An agent says exactly what it wants, so nothing is read out of its words (no names or places
    # taken from the description) and no view option applies: it finds near-identical shots and
    # screenshots too, and every match, not a screenful.

    def find(self, args: dict, member: int | None = None) -> tuple[list[str], list[float] | None]:
        """Photos `member` sees that match the filters, best first: ([ids], [scores]), or ([ids], None) newest
        first when there is nothing to rank by. Ranks by `query` (words) or `like` (a photo's id).
        `hidden_only`: the photos the member's filters hide instead (of those they may be shown)."""
        view = self.live.visible_for(member)
        c = view.cat
        N, M, index, shas = c.N, c.M, c.index, c.shas
        mask = view.shared & ~view.visible if args.get("hidden_only") else view.visible.copy()
        for key in ("place", "album", "camera"):
            if args.get(key):
                v = str(args[key]).lower()
                mask &= np.fromiter((v in x for x in c.cols[key]), bool, N)
        known = self.known(view)
        for name in args.get("people") or []:
            if name not in c.people_ix or known and not known("who", name):
                raise ValueError(f"nobody in the library is named {name!r}; library_overview lists the names")
            mask &= c.person_mask(name)
        if args.get("named_people") in ("none", "some"):
            has = np.fromiter((bool(x) for x in c.cols["person"]), bool, N)
            mask &= has if args["named_people"] == "some" else ~has
        lo, hi = c.month_index(str(args.get("date_from") or "")), c.month_index(str(args.get("date_to") or ""), end=True)
        if lo is not None or hi is not None:
            mask &= (c.ym >= max(lo or 0, 0)) & (c.ym <= (hi if hi is not None else c.nmonths))
        if args.get("event") is not None:
            mask &= c.event_of == int(args["event"])
        if args.get("trip") is not None:
            mask &= c.trip_of == int(args["trip"])
        if args.get("favorite"):
            mask &= view.fav
        if args.get("screenshots") is False:
            mask &= ~c.shot
        if args.get("kind") in ("video", "photo"):
            mask &= c.video if args["kind"] == "video" else ~c.video
        if args.get("distinct"):         # the top photo of each stack of near-identical shots, not the others
            mask &= ~view.dup
        if args.get("text"):
            mask &= self._text_mask(c, str(args["text"]))
        by_best = args.get("order") == "best"
        if by_best and c.rank is None:
            raise ValueError("this library has no quality scores, so nothing can be ordered best first")
        quality = lambda ids: [round(float(x), 3) for x in c.scored()[2][ids]]
        like, text = args.get("like"), str(args.get("query") or "").strip()
        if like:
            if like not in index or not view.shared[index[like]]:   # (one they may not be shown: the same)
                raise ValueError("no photo has that id")
            sims = c.sims(M[index[like]])
            mask[index[like]] = False
        elif text:
            sims = c.sims(self.text_vec(text))
        elif by_best:
            best = c.scored()[0]
            ids = best[mask[best]]
            return [shas[i] for i in ids], quality(ids)
        else:
            return [shas[i] for i in c.newest[mask[c.newest]]], None
        sims = np.where(mask, sims, -np.inf)
        if args.get("min_score") is not None:
            sims[sims < float(args["min_score"])] = -np.inf
        elif not like and mask.any():   # as a typed search in the app: near the best match, above the floor
            sims[sims < max(self.match_floor, sims.max() - self.match_window)] = -np.inf
        if by_best:                      # what matches, the best of it first
            found = np.flatnonzero(np.isfinite(sims))
            ids = found[np.argsort(c.scored()[1][found], kind="stable")]
            return [shas[i] for i in ids], quality(ids)
        order = np.argsort(-sims)[: int(np.isfinite(sims).sum())]
        return [shas[i] for i in order], [round(float(sims[i]), 4) for i in order]

    def row(self, sha: str, member: int | None = None) -> dict | None:
        """What an agent is told of one photo, as `member` sees it; None for no such photo, or one they may not
        be shown (shared_for)."""
        v = self.live.visible_for(member)
        c = v.cat
        m = c.meta.get(sha)
        if m is None or not v.shared[c.index[sha]]:
            return None
        i = c.index[sha]
        row = {"id": sha, "date": m.get("local") or m["taken"], "place": m.get("place"), "people": m["people"],
               "albums": m["albums"], "event": m.get("event_title"), "event_id": m.get("event"), "trip": m.get("trip_title"),
               "camera": m.get("camera"), "favorite": bool(v.fav[i]) or None, "screenshot": is_screenshot(m) or None,
               "source_path": m["path"], "hidden": (not v.visible[i]) or None,
               "kind": m.get("kind"), "seconds": m.get("dur"), "live_photo": bool(m.get("live")) or None,
               "quality": round(float(c.score[i]), 3) if c.score is not None else None,
               "shots_alike": int(v.stack_n[i]) if v.stack_n[i] > 1 else None,
               "private": v.mine[sha]["why"] if sha in v.mine else None,
               "ocr": c.ocr.get(sha)}
        return {k: v for k, v in row.items() if v not in (None, [], "")}

    def faces(self, ids: list[str]) -> dict[str, tuple[int, int]]:
        """{id: (faces found, faces named)} for the photos in which faces were looked for and found."""
        if not self.live.cat.has_faces or not ids:
            return {}
        con = sqlite3.connect(self.db, timeout=30)
        try:
            return {sha: (n, named or 0) for c in chunks(ids) for sha, n, named in con.execute(
                "SELECT sha256, count(*), sum(person_id > 0) FROM faces WHERE sha256 IN (%s) GROUP BY 1" % ",".join("?" * len(c)), c)}
        finally:
            con.close()

    def overview(self, member: int | None = None) -> dict:
        v = self.live.visible_for(member)
        c = v.cat
        top = lambda pairs, n=40: [{"name": k, "photos": x} for k, x in pairs[:n]]
        f = v.info["facets"]
        month = lambda i: f"{(c.m0 + i) // 12}-{(c.m0 + i) % 12 + 1:02d}"
        dated = [i for i, n in enumerate(v.info["months"]) if n]
        return {"photos": v.info["total"], "hidden": int((v.shared & ~v.visible).sum()),
                "first_month": month(dated[0]) if dated else None, "last_month": month(dated[-1]) if dated else None,
                "by_year": dict(sorted(Counter(str(y) if y else "undated" for y in c.year[v.visible].tolist()).items())),
                "people": top(f["person"], 200), "countries": top(f["country"]), "cities": top(f["city"]),
                "albums": top(f["album"]), "cameras": top(f["camera"]), "trips": len(v.trip_list),
                "faces_found": c.has_faces,
                "search": {"model": self.model, "match_floor": self.match_floor, "match_window": self.match_window}}
