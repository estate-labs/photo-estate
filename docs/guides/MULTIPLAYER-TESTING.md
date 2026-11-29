# Manual testing guide for multiplayer

All eight phases of [MULTIPLAYER-PLAN.md](../notes/MULTIPLAYER-PLAN.md) and the subsequent TLA+ state-machine fixes (`survey-resolutions`, `model-phone-replica`, `model-phone-gate`) are built and covered by automated unit, browser, and TLC tests against the demo library. What has **not** been tested yet is the live two-player experience over real Tailscale identities on `home-compute`, the real iPhone upload extension and phone gate, and a human reading the flows without knowing the code.

This manual is structured as a **two-player playbook** so an AI agent can drive the second player (**Bot**, using the `estate-tester` Tailscale account) while you (**John**, sysadmin) validate from your browser and iPhone — before inviting Carolyn.

---

## 1. What has not been tested for real yet

| Area | Phase | What is still untested end-to-end | Track |
|---|---|---|---|
| Tailnet ACL & `tailscale serve` headers on `home-compute` | 0, 1 | `group:family` reaching `home-compute:8766` (and refused on `:22` / other ports); `Tailscale-User-Login` + `X-Forwarded-For` for a second real account on Linux | **Track A** |
| Join, approve, revoke, re-admit live | 1, 4 | Second real account requesting access → `member_request` in John's inbox → approving/revoking on `/members` → instant in-memory enforcement | **Track A** |
| Privacy & private-photo red team on the real library | 5 | Second real member probing held/withdrawn photos across every pixel, video, face, metadata, album, sync, and MCP route | **Track A** |
| Per-member views, favourites, filter lenses & published series | 3, 4 | Two real members with diverging hides, favourites, `Estate defaults` opt-out, "Show it anyway", proposals, live subscriptions, and `lens_changed` notices | **Track A** |
| Personal agents & real `tailscale whois` device binding | 8 | `tailscale whois --json` from `home-compute`'s systemd service; same-device refusal (`403`) vs cross-device approval from iPhone; `journal_since` filtering | **Track A** |
| Append-only uploads, ingestion hold (`private.py check`) & `/held` | 2, 5 | Multi-member `inbox/m<id>/...` uploads, automatic hold on receipts/screenshots, `/held` wall review, multi-sharer withdraw semantics | **Track B** |
| Tombstones & refused uploads (`200` + `X-Upload-Refused`) | 6 | Server refusing tombstoned hashes with and without `X-Content-SHA256`, per-member isolation, lifting opt-outs | **Track B** |
| Estate agent tasks, questions, stories & Parakeet transcription | 7 | Personal vs family archivist runs, `ask_member` allowance (`3/week`), typed + spoken answers transcribed on `home-compute`, `follow_up` wakeups, growing series (`series_update`) | **Track B** (and optional **Track A+**) |
| Real iPhone build 22: extension, native stories & withdraw | 5, 6, 7 | Background upload extension recording candidates, PhotoKit's `X-Screenshot: 1`, Vision text flagging, Hidden album exclusion, real iOS microphone recording (`Teller.swift`), per-member `sync-feed-<id>.db` | **Track C** |
| Human comprehension & UX wording | All | Whether Carolyn understands request-access, the append-only disclosure, Inbox cards, lenses, and stories without coaching | **Track C (Carolyn pilot)** |

---

## 2. Ground rules & track split

Two rules from [MULTIPLAYER-PLAN.md](../notes/MULTIPLAYER-PLAN.md) govern all testing against the real library:

1. **No pixels for the bot on the real library.** When driving `estate-tester` against `home-compute`, use IDs and API responses only — never download, render, or screenshot real photos. For pixel/media routes (`/thumb/`, `/preview/`, `/large/`, `/original/`, `/video/`, `/face/`), check status code and byte count only (`curl -o /dev/null -w '%{http_code} %{size_download}'`). Do all visual/screenshot checks on `--demo` (Track B).
2. **Respect append-only on the real estate.** `assets`, `occurrences`, `sharers`, `tombstones`, `stories`, `story_photos`, `members`, `member_logins`, and `journal` have SQLite `NO DELETE` triggers.
   - **Never upload dummy photos, create fake tombstones, or post throwaway bot stories to `home-compute`.** Those belong in **Track B** (scratch copy / `--demo`).
   - On `home-compute` (**Track A**), the only permanent rows created are the `estate-tester` member row (left `revoked` at the end), its agent binding row (left `revoked`), and journal entries. Any test album/change set created during Track A can be reverted and discarded.

### How a co-testing session works

1. You keep two windows ready: **your browser** at `https://home-compute.taila5abb.ts.net:8766` and **your iPhone** (Photo Estate build 22).
2. The assistant drives the **Bot** side from the laptop terminal using the `estate-tester` SOCKS5 proxy (`socks5h://127.0.0.1:1055`), reporting HTTP status codes and JSON summaries (never pixels).
3. Move scenario by scenario: Bot acts → you verify in UI → you act → Bot verifies via API → record **Pass / Fail** in the scorecard at the bottom.

---

## 3. Pre-flight checklist

Complete these checks before starting Track A:

- [ ] **`home-compute` is up to date on `main`** (includes PR #149 `survey-resolutions`, PR #157 `model-phone-replica`, PR #169 `model-phone-gate`):
  ```bash
  ssh home-compute 'cd ~/src/photo-estate && git status -sb && git log -1 --oneline && systemctl --user status photo-search --no-pager -n 5'
  ```
- [ ] **Check `/api/info` and recent logs on `home-compute`** (no tracebacks since restart):
  ```bash
  ssh home-compute 'curl -s http://127.0.0.1:8766/api/info | head -c 200; echo; tail -n 20 ~/.local/state/photo-search.log'
  ```
- [ ] **Check `tailscale whois` works from `home-compute`** (needed for Phase 8 device naming):
  ```bash
  ssh home-compute 'which tailscale && tailscale whois --json $(tailscale ip -4) | head -n 15'
  ```
- [ ] **Check Tailscale ACL** allows `group:family` → `home-compute:8766` (and nothing else on `home-compute`). Note: the original Phase 0 check was against `johns-mac-mini`; verify the grant was carried over to `home-compute`.
- [ ] **Verify `estate-tester` userspace `tailscaled` is running AND sees the target host as a Tailscale peer** (proxy on `127.0.0.1:1055`; start it if stopped):
  ```bash
  # Start estate-tester (if not already running):
  /opt/homebrew/Cellar/tailscale/1.94.2/bin/tailscaled \
    --tun=userspace-networking \
    --statedir=/Users/jflam/.local/state/photo-estate-tester \
    --socket=/Users/jflam/.local/state/photo-estate-tester/tailscaled.sock \
    --port=0 \
    --socks5-server=localhost:1055 \
    --outbound-http-proxy-listen=localhost:1055

  # CRITICAL: confirm the target host appears in estate-tester's own peer list!
  # If a host is NOT in estate-tester's netmap, userspace tailscaled's SOCKS5 proxy
  # falls back to macOS's host network stack — silently authenticating as YOUR laptop login!
  /opt/homebrew/Cellar/tailscale/1.94.2/bin/tailscale \
    --socket=/Users/jflam/.local/state/photo-estate-tester/tailscaled.sock status

  # Quick smoke check: should return {"member": false} (or full info as bot, NEVER jlam@iunknown.com)
  curl -sS --proxy socks5h://127.0.0.1:1055 https://home-compute.taila5abb.ts.net:8766/api/info
  ```
- [ ] **Held-photo prerequisite (before inviting Carolyn):** Check how many held photos remain unreviewed from the 2026-11-23 hold run (`7,992` held at `0.095`). For Track A with your own bot account, having held photos still private is **useful** for Scenario A2; finish reviewing `/held` before letting Carolyn in!
  ```bash
  ssh home-compute 'sqlite3 ~/estate/estate.db "select count(*), sum(reviewed_at is null) from private where why=\"held\" and released_at is null"'
  ```
- [ ] **Optional (for estate-agent tasks in Track A+/B4):** Check whether `~/.config/photo-estate/agent.env` exists on `home-compute` (flagged as still-to-do in `HOME-COMPUTE.md` §3).

### Bot helper shell functions (for the assistant driving Track A)

```bash
export ESTATE_URL="https://home-compute.taila5abb.ts.net:8766"
export BOT_PROXY="socks5h://127.0.0.1:1055"

# JSON / text API call as Bot
bot_api() {
  curl -sS --proxy "$BOT_PROXY" -w '\nHTTP %{http_code}\n' "$@"
}

# Pixel / media probe as Bot — NEVER saves or prints bytes
bot_probe() {
  curl -sS --proxy "$BOT_PROXY" -o /dev/null -w '%{http_code} %{size_download}B\n' "$1"
}

# MCP JSON-RPC call as Bot
bot_mcp() {
  curl -sS --proxy "$BOT_PROXY" -X POST "$ESTATE_URL/mcp" \
    -H 'Content-Type: application/json' -d "$1" -w '\nHTTP %{http_code}\n'
}
```

---

## Track A: Real `home-compute` estate (Bot + John)

Safe to run against the live server. No uploads, no fake stories, no fake tombstones, no pixel reads by Bot.

### A0. Network ACL & non-member lockout (Phase 0 & Phase 1)

**Goal:** Confirm `group:family` reaches `:8766` only on `home-compute`, `tailscale serve` forwards `Tailscale-User-Login`, and every non-public route refuses a non-member.

1. **Bot (port isolation):** Try reaching SSH (`:22`) on `home-compute` through `BOT_PROXY` — must time out / be refused:
   ```bash
   curl -sS --connect-timeout 5 --proxy "$BOT_PROXY" telnet://home-compute.taila5abb.ts.net:22 || echo "BLOCKED (good)"
   ```
2. **Bot (public vs locked routes):**
   ```bash
   bot_api "$ESTATE_URL/api/info"                                     # Expect: 200 {"member": false}
   bot_api -H "Accept: text/html" "$ESTATE_URL/" | grep -E "signed in|Ask|HTTP"  # Expect: 403 HTML with bot login + "Ask John to let you in"
   bot_api "$ESTATE_URL/api/me"                                       # Expect: 403 {"error": "not allowed"}
   bot_api "$ESTATE_URL/api/search"                                   # Expect: 403
   bot_api "$ESTATE_URL/api/sync"                                     # Expect: 403
   bot_api "$ESTATE_URL/members"                                      # Expect: 403
   bot_api "$ESTATE_URL/stats"                                        # Expect: 403
   bot_mcp '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' # Expect: 403
   ```
3. **Bot (pixel lockout):** With any real shared photo SHA John supplies (`$SHARED_SHA`):
   ```bash
   bot_probe "$ESTATE_URL/thumb/$SHARED_SHA"    # Expect: 403
   bot_probe "$ESTATE_URL/preview/$SHARED_SHA"  # Expect: 403
   ```

**Pass criteria:** `:22` is unreachable; `/api/info` returns `{"member": false}`; `/` shows the bot's real Tailscale login; every protected route returns `403`.

---

### A1. Request access → Inbox → Approve → Role boundaries (Phases 1 & 4)

**Goal:** Validate the complete member onboarding flow, double-tap idempotency (`Member.tla`), inbox auto-close, and `MEMBER` vs `SYSADMIN` enforcement.

1. **Bot asks to be let in (twice, testing idempotency):**
   ```bash
   bot_api -X POST "$ESTATE_URL/api/request-access" -H 'Content-Type: application/json' -d '{"name":"Estate Tester"}'
   bot_api -X POST "$ESTATE_URL/api/request-access" -H 'Content-Type: application/json' -d '{"name":"Estate Tester"}'
   ```
   - Expect both calls to return `200 {"status": "pending"}` (no 500/502).
   - `bot_api -H "Accept: text/html" "$ESTATE_URL/request-access"` should now say John has been told and will let you in (no form).
2. **John checks Inbox:**
   - Open `https://home-compute.taila5abb.ts.net:8766/` → check the `⋯` menu in Library: confirm badge count incremented and **Inbox** shows the count.
   - Open `/inbox` → confirm a card with pill **`Asking to be let in`**, title mentioning `Estate Tester` and the bot's login, and button **`Open Members`**.
3. **John approves on `/members`:**
   - Click **`Open Members`** → confirm `Estate Tester` is at the top with pill **`Asking to be let in`**, buttons **`Let in`** and **`Turn away`**.
   - Click **`Let in`**. Toast confirms `Estate Tester is in`.
   - Navigate back to `/inbox` → confirm the `member_request` card is **gone** (auto-closed).
4. **Bot verifies active `member` access & `SYSADMIN` refusal:**
   ```bash
   bot_api "$ESTATE_URL/api/me"       # Expect: 200, role="member", status="active", joined_at non-null
   bot_api "$ESTATE_URL/api/info"     # Expect: 200, real total/facets (not {"member": false})
   bot_api "$ESTATE_URL/api/members"  # Expect: 403 (SYSADMIN only)
   bot_api "$ESTATE_URL/api/stats"    # Expect: 403 (SYSADMIN only)
   bot_api "$ESTATE_URL/api/ingest"   # Expect: 403 (SYSADMIN only)
   bot_api "$ESTATE_URL/setup"        # Expect: 403 (SYSADMIN only)
   ```
   - Also test the HTML refusal page: `bot_api -H "Accept: text/html" "$ESTATE_URL/members"` → `403` containing `"Only John can open this"`.

**Pass criteria:** One pending row created; inbox card appears and auto-closes on approval; Bot immediately gets `MEMBER` access with no restart and is refused every `SYSADMIN` route.

---

### A2. Private-photo red team on the real library (Phase 5 — critical!)

**Goal:** Prove a second real member cannot discover or fetch John's held or withdrawn photos through *any* HTTP route, sync feed, People endpoint, published series, or MCP tool.

**John's setup (pick 4 real SHAs and paste the IDs — never pixels — for Bot):**
1. **`$HELD_SHA`**: One photo currently held as private (from `is:held` or `/held`). Confirm lock badge appears on its tile in your grid, and opening it in the viewer shows the line *"Private to you since …: held: it looks like a receipt, a screenshot or a document"* with **Release** and **Release on a day…**.
2. **`$WITHDRAWN_SHA`**: Pick one ordinary shared photo of yours (ideally one that has a **named face** `$FACE_ID` and/or is a **Live Photo** with paired clip SHA `$CLIP_SHA`).
   - First let Bot confirm it **can** see `$WITHDRAWN_SHA` right now (`200` on `/api/photos/$WITHDRAWN_SHA/why` and `/thumb/$WITHDRAWN_SHA` probe) and let Bot do an initial `/api/sync` so it's in Bot's sync feed!
   - Then in your viewer details, under **Shared by you**, click **`Withdraw from the family`**.
   - Optionally click **`Release on a day…`**, pick tomorrow's date, verify *"It is released by itself on …"* appears, then click **`No release day`** (or test setting today's date later to watch the 1-minute auto-release timer fire!).
3. **`$SERIES_ID`**: Create a temporary album containing `$SHARED_SHA` and `$WITHDRAWN_SHA`, then from the album's `⋯` menu click **Publish as a series** (testing that a published series strips the owner's private photo for other viewers).

**Bot red-team sweep (IDs & status codes only — zero pixels read):**
```bash
FAKE_SHA="0000000000000000000000000000000000000000000000000000000000000000"

for S in "$HELD_SHA" "$WITHDRAWN_SHA" "$FAKE_SHA"; do
  echo "=== Probing $S ==="
  for R in thumb preview large original; do
    echo -n "  /$R: "; bot_probe "$ESTATE_URL/$R/$S"
  done
  echo -n "  /why: "; bot_api "$ESTATE_URL/api/photos/$S/why" | tr '\n' ' '; echo
  echo -n "  /similar: "; bot_api "$ESTATE_URL/api/similar?sha=$S" | tr '\n' ' '; echo
  echo -n "  /stories: "; bot_api "$ESTATE_URL/api/photos/$S/stories" | tr '\n' ' '; echo
  echo -n "  /favorite: "; bot_api -X POST "$ESTATE_URL/api/favorite" -H 'Content-Type: application/json' -d "{\"sha\":\"$S\",\"fav\":true}" | tr '\n' ' '; echo
  echo -n "  /private: "; bot_api -X POST "$ESTATE_URL/api/private" -H 'Content-Type: application/json' -d "{\"shas\":[\"$S\"],\"private\":false}" | tr '\n' ' '; echo
done
```
Also probe:
- **Live Photo clip (if applicable):** `bot_probe "$ESTATE_URL/video/$CLIP_SHA"` → must be `404`!
- **Face crop (if applicable):** `bot_probe "$ESTATE_URL/face/$FACE_ID"` → must be `404`!
- **Published series:** `bot_api "$ESTATE_URL/api/albums/$SERIES_ID/photos"` → must list `$SHARED_SHA` and **NOT** `$WITHDRAWN_SHA` (`n` must exclude it).
- **Private search qualifiers:** `bot_api "$ESTATE_URL/api/search?q=is:private"` and `q=is:held` → must return `matching: 0` for Bot.
- **Per-member sync feed & live removal (`PhoneReplica.tla`):**
  1. Check on `home-compute` that `~/estate/sync-feed-<bot_id>.db` was created on Bot's first `/api/sync` call (and John's `sync-feed.db` was untouched).
  2. Bot polls `GET /api/sync?epoch=$EPOCH&since=$SINCE&after=$AFTER` right after John withdrew `$WITHDRAWN_SHA` → **`$WITHDRAWN_SHA` MUST appear in `deleted`**, and must NEVER appear in `photos`!
- **MCP red team:**
  ```bash
  bot_mcp "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"get_photos\",\"arguments\":{\"ids\":[\"$HELD_SHA\",\"$WITHDRAWN_SHA\"]}}}"
  bot_mcp "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"similar_photos\",\"arguments\":{\"id\":\"$WITHDRAWN_SHA\"}}}"
  ```
  - Expect both private SHAs to be treated as unknown / not found.
- **John's task isolation:** John starts or already has an existing task ID `$JOHNS_TASK_ID` → `bot_api "$ESTATE_URL/api/tasks/$JOHNS_TASK_ID"` must return `404`.

**John's cleanup:**
- In your viewer on `$WITHDRAWN_SHA`, click **`Release`**.
- Bot re-probes `/api/photos/$WITHDRAWN_SHA/why` (`200`) and `/api/sync` (`$WITHDRAWN_SHA` reappears in `photos`).
- Unpublish and discard the temporary test album `$SERIES_ID` (after Scenario A3 if you want to reuse it).

**Pass criteria:** Every single probe on `$HELD_SHA` and `$WITHDRAWN_SHA` returns the **exact same `404` status and body** as `$FAKE_SHA`; `$WITHDRAWN_SHA` is dropped from the published series and arrives in Bot's `/api/sync` `deleted` list; releasing restores it immediately.

---

### A3. Personal views, favourites, filter lenses & published series (Phases 3 & 4)

**Goal:** Confirm "facts are shared; views are personal" across two live accounts, including lens subscriptions, proposals, and `lens_changed` inbox notices.

#### Part 1: Personal favourites
1. **Bot** favourites `$SHARED_SHA`:
   ```bash
   bot_api -X POST "$ESTATE_URL/api/favorite" -H 'Content-Type: application/json' -d "{\"sha\":\"$SHARED_SHA\",\"fav\":true}"
   ```
2. **John** opens `$SHARED_SHA` in the browser (and checks iPhone after sync) → confirm it is **NOT** favourited for John.
3. **Bot** un-favourites `$SHARED_SHA` (`"fav": false`).

#### Part 2: Personal filter lens, Estate defaults & "Show it anyway"
1. **Estate defaults check:** John supplies `$ESTATE_HIDDEN_SHA` (one photo currently hidden by John's `Estate defaults` lens).
   - **Bot** calls `GET /api/photos/$ESTATE_HIDDEN_SHA/why` → expect `hidden: true`, reason naming John's `Estate defaults`.
   - **Bot** calls `POST /api/photos/$ESTATE_HIDDEN_SHA/show` with `{"on": true}` → confirm `shown_anyway: true` and photo appears in Bot's `/api/search` (still hidden for John!). Then reset with `{"on": false}`.
   - **Bot** gets the `Estate defaults` lens ID (`$ESTATE_LENS_ID`) from `GET /api/lenses`, opts out (`POST /api/lenses/$ESTATE_LENS_ID/unsubscribe`), confirms `/api/info` `total` increases to include hidden photos, then opts back in (`POST /api/lenses/$ESTATE_LENS_ID/subscribe` with `{"mode": "live"}`).
2. **Bot hides 2 shared photos in its own filter:**
   ```bash
   # Create hiding change set and apply to Bot's own filter ("mine")
   bot_api -X POST "$ESTATE_URL/api/changes" -H 'Content-Type: application/json' \
     -d "{\"title\":\"Bot test hide\",\"items\":[{\"sha\":\"$SHARED_SHA\"}]}"
   # Note returned set id as $BOT_SET_ID
   bot_api -X POST "$ESTATE_URL/api/changes/$BOT_SET_ID/apply" -H 'Content-Type: application/json' \
     -d '{"lens":"mine"}'
   ```
   - **Bot** verifies `GET /api/photos/$SHARED_SHA/why` says `"Hidden by your lens “Hidden photos”..."` and `$SHARED_SHA` is absent from Bot's `/api/search`.
   - **John** verifies `$SHARED_SHA` is **still visible** in John's Library and Search!

#### Part 3: Proposing an estate default, subscribing & `lens_changed` notice
1. **Bot** finds its filter lens ID (`$BOT_LENS_ID` from `GET /api/lenses`) and proposes it as an estate default (which also publishes it):
   ```bash
   bot_api -X POST "$ESTATE_URL/api/lenses/$BOT_LENS_ID/propose" -H 'Content-Type: application/json' -d '{}'
   ```
2. **John checks `/inbox` and Albums:**
   - `/inbox` shows pill **`Proposed estate default`** with button **`Decide in Albums`**.
   - Click **`Decide in Albums`** → in the Albums tab under Filters, confirm Bot's filter appears under *Waiting for you to decide* with **`Make it an estate default`** and **`Decline`**.
   - Click **`Decline`** (keeps John's real Estate defaults clean!). Confirm the inbox item closes and Bot's filter moves to *Published by others* with **`Subscribe`** (and the note *"Subscribing changes what you see everywhere."*).
3. **John subscribes live to Bot's filter:**
   - Click **`Subscribe`** on Bot's filter.
   - Verify `$SHARED_SHA` vanishes from John's Library/Search.
   - Click **`See them`** (Search with `hidden=1`), open `$SHARED_SHA` in the viewer → verify the why line says *"Hidden by Estate Tester’s lens Hidden photos on …"* in your local timezone, with **`Show it anyway`**.
   - Test **`Show it anyway`** → line changes to *"Shown anyway. Hidden by…"* and button to **`Hide it again`**. Click **`Hide it again`**.
4. **Live update notice (`lens_changed`):**
   - **Bot** reverts its change set:
     ```bash
     bot_api -X POST "$ESTATE_URL/api/changes/$BOT_SET_ID/revert" -H 'Content-Type: application/json' -d '{}'
     ```
   - **John** checks `/inbox` → confirm card with pill **`A lens you follow`** ("Estate Tester’s lens “Hidden photos” changed: it hides 0 photos now") and button **`See it in Albums`**.
   - Click **`See it in Albums`** → confirm opening it **auto-dismisses** the notice from `/inbox`!
   - In Albums, click **`Unsubscribe`** on Bot's filter.
5. **Cleanup:** Bot unpublishes its filter (`POST /api/lenses/$BOT_LENS_ID/publish` `{"on": false}`) and discards `$BOT_SET_ID` (`POST /api/changes/$BOT_SET_ID/discard`).

#### Part 4: Published series guardrails (`ChangeSet.tla`)
1. **John** creates a small album (or uses `$SERIES_ID` from A2) and clicks **Publish as a series** in its `⋯` menu.
2. **Bot** confirms it sees the series in `GET /api/lenses` and `GET /api/albums`, can read `/api/albums/$SERIES_ID/photos`, gets **`403`** when attempting `POST /api/albums/$SERIES_ID/rename`, and can subscribe (`live`) via `POST /api/lenses/$SERIES_LENS_ID/subscribe`.
3. **John** adds one photo to the series → **Bot** verifies a `lens_changed` item appeared in `GET /api/inbox`.
4. **John** attempts to hide or discard the album while it is still published → confirm refusal (must stop publishing first, `409`).
5. **John** stops publishing the series → **Bot** confirms its `lens_changed` inbox item auto-closed, and John discards the test album.

**Pass criteria:** Personal hides and favourites never leak across accounts; `Estate defaults` opt-out and "Show it anyway" work per-member; proposal/decline/subscribe/`lens_changed` inbox lifecycle is clean; published-series guards hold.

---

### A4. Personal agents, `tailscale whois` & cross-device approval (Phase 8)

**Goal:** Validate real Tailscale device identification on `home-compute`, pending read-only limits, same-device self-approval refusal (`Member.tla`), and cross-device approval from your iPhone.

#### Part 1: Bot's personal agent on `estate-tester`
1. **Bot connects to `/mcp` for the first time:**
   ```bash
   bot_mcp '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"bot-test","version":"1"}}}'
   bot_mcp '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}'
   bot_api "$ESTATE_URL/api/agents"
   bot_api "$ESTATE_URL/api/inbox"
   ```
   - Verify `tools/list` **includes** `journal_since` and **excludes** `submit_task`, `get_task`, `cancel_task`.
   - Verify `/api/agents` shows 1 binding with `status: "pending"`, **`node` starting with `node:`** (NOT `addr:` — proving `tailscale whois --json` works under `home-compute`'s systemd service!), and `device` naming `estate-tester`.
   - Verify `/api/inbox` has a `binding` item (`"An agent connected as you from estate-tester..."`).
2. **Pending state: read works, write refused, self-approval refused (`403`):**
   ```bash
   # Read tool succeeds
   bot_mcp '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"library_overview","arguments":{}}}'
   # Write tool returns isError telling it to allow from another device
   bot_mcp '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"create_album","arguments":{"title":"Should fail","ids":[]}}}'
   # Task tool returns isError ("not for a member's own agent")
   bot_mcp '{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"submit_task","arguments":{"prompt":"hi"}}}'
   # Self-approval from the same node MUST return 403!
   bot_api -X POST "$ESTATE_URL/api/agents/$BOT_BINDING_ID" -H 'Content-Type: application/json' -d '{"allow":true}'
   ```
3. **Same-device revoke works, and revoked blocks ALL MCP calls (`403`):**
   ```bash
   bot_api -X POST "$ESTATE_URL/api/agents/$BOT_BINDING_ID" -H 'Content-Type: application/json' -d '{"allow":false}'
   # Now even initialize and tools/list MUST return 403!
   bot_mcp '{"jsonrpc":"2.0","id":6,"method":"initialize","params":{}}'
   ```

#### Part 2: John's own laptop agent — cross-device approval from iPhone!
*(From `MULTIPLAYER-PLAN.md` "Where it stands" #4: John's laptop agent has been waiting to be approved from another device.)*
1. **On your laptop browser**, open `https://home-compute.taila5abb.ts.net:8766/agents` (or **Library `⋯` → Connect your agent**):
   - If your laptop Claude Code hasn't called `/mcp` on `home-compute` yet, run the `claude mcp add ...` command shown on `/agents` (or call a read tool like `library_overview` from Claude Code).
   - Confirm your laptop appears under **Your agents** with pill **`Waiting for you`**, label **`· this device`**, **`Allow it` disabled**, and the note *"Allow it from another device (your phone, say): anything on this one could be the agent itself."*
2. **Keep `/agents` open on your laptop**, then open the **Photo Estate app on your iPhone** (or Safari on your iPhone):
   - Open the **Inbox** tab → confirm the **`Your agent`** card appears under *From your library*.
   - Tap **`Allow or turn off`** → tap **`Allow it`**.
3. **Watch your laptop browser** (don't refresh manually):
   - Within ~4 seconds, the card should automatically flip to pill **`Allowed`**!
4. **Verify writes + `journal_since` from laptop Claude Code:**
   - Call `journal_since(cursor=0, limit=20)` → confirm it returns your own entries and **none** of the restricted kinds (no `member.*`, `faces.*`, `task.*`, `tombstones.*`, `photo.purged`, or Bot's private actions).
   - Optionally check `sqlite3 ~/estate/estate.db "select id, kind, actor, data from journal order by id desc limit 5"` on `home-compute` after a write tool call to confirm `{"binding": <id>}` is recorded in the journal data.

**Pass criteria:** `tailscale whois` resolves real node names (`node:...`) on `home-compute`; same-device approval is blocked both in UI and API (`403`); iPhone approval unlocks laptop writes and live-refreshes `/agents`; revoked agent gets `403` on all MCP calls.

---

### A5. Revocation, re-admission & sysadmin safety (Phase 1 + PR #149)

**Goal:** Verify revoking a member cuts off access immediately without restarting the server, protects against revoking the last sysadmin, and resets approved bindings per PR #149.

1. **Last-sysadmin guard:** On `/members`, click **`Turn off`** on **yourself (John)** (or try changing your role to `Member`) → confirm refusal (`400`, toast explaining the estate must keep an active sysadmin).
2. **Revoke Bot:** On `/members`, click **`Turn off`** on `Estate Tester`.
3. **Bot verifies immediate cutoff (within 1 second, no restart):**
   ```bash
   bot_api "$ESTATE_URL/api/me"                                      # Expect: 403
   bot_api "$ESTATE_URL/api/search"                                  # Expect: 403
   bot_api "$ESTATE_URL/api/sync"                                    # Expect: 403
   bot_probe "$ESTATE_URL/thumb/$SHARED_SHA"                         # Expect: 403
   bot_api -H "Accept: text/html" "$ESTATE_URL/" | grep -E "not let in|HTTP"  # Expect: 403, says not let in (no request form)
   ```
4. **Re-admission check (optional, if running more Track A checks):**
   - Click **`Let in again`** on `/members` → confirm `Estate Tester` is active again, keeps original `joined_at`, and any previously-approved personal agent bindings were moved to `pending` on revoke (not auto-approved on return).
5. **Final Track A cleanup:** Leave `Estate Tester` as **`Turned off`** on `/members` when Track A is done.

**Pass criteria:** Sole sysadmin cannot lock themselves out; revocation takes effect immediately across all routes including HTML, sync, pixels, and MCP; revoked member cannot re-submit `/request-access`.

---

## Track B: Scratch / `--demo` library (Append-only writes, uploads, stories & visual UI)

Run these locally on your laptop (or a scratch copy on `home-compute`) so **zero test photos, tombstones, or fake stories ever enter the real append-only estate**.

### B0. Starting a scratch server

For **UI checks (B1)** and **stories/questions/agents (B4)**, `--demo` copies the checked-in demo catalog to a fresh temp folder on every start:
```bash
cd photo-estate
HF_HUB_OFFLINE=1 uv run embed.py serve --demo --port 8767
```
- Demo members: **`ada`** (sysadmin), **`ben`** (member), **`cleo`** (member).
- Browser switcher: open `http://127.0.0.1:8767/members` and click **`Be Ben`** / **`Be Cleo`** (sets `demo_member` cookie).
- Bot/API curl against demo: pass `-H "X-Demo-Member: ben"` and `-H "X-Demo-Device: ben-laptop"`.

For **upload + ingest + hold + tombstone tests (B2, B3, B5)**, make a throwaway copy of the demo directory so `ingest-iphone.sh` never touches the checked-in `photo-estate/demo/`:
```bash
SCRATCH=$(mktemp -d /tmp/pe-multiplayer-test.XXXXXX)
cp -R photo-estate/demo/estate.db photo-estate/demo/store "$SCRATCH/"
mkdir -p "$SCRATCH/iphone" "$SCRATCH/cache"
cd photo-estate
# Start with two real-style members (or seed via --upload-user)
HF_HUB_OFFLINE=1 uv run embed.py --db "$SCRATCH/estate.db" serve \
  --store "$SCRATCH/store" --cache "$SCRATCH/cache" --inbox "$SCRATCH/iphone" \
  --ingest-quiet 0 --port 8769 --upload-user john@example.com
```
*(In scratch mode, you can simulate two Tailscale users locally by passing `-H "Tailscale-User-Login: john@example.com"` and `-H "Tailscale-User-Login: bot@example.com"` with `-H "X-Forwarded-For: 100.64.0.2"` since `127.0.0.1` accepts forwarded headers — this is the exact gap noted in `MULTIPLAYER-PLAN.md` §"Known gaps", handy here for local scratch testing!)*

---

### B1. Visual multi-user UI pass in light & dark mode (`--demo`)

Walk through every multiplayer screen in **both light mode and dark mode** (desktop + narrow mobile width) switching between Ada, Ben, and Cleo:

- [ ] `/members` (as Ada): pending vs active vs revoked cards, `Agent` card at bottom, `Be Ben` button, role/policy/person dropdowns.
- [ ] Library `⋯` menu: shows *"You are Ada"* / *"You are Ben"*, Inbox badge count, **Connect your agent**, and hides **Members** / **Library info** for Ben.
- [ ] `/inbox`: every card pill color (`Asking to be let in`, `To look over`, `Proposed estate default`, `A lens you follow`, `Kept private to you`, `A question for you`, `New for a series`, `Your agent`) and empty state.
- [ ] Albums tab: *Filters* section, *Waiting for you to decide* (Ada), *Estate defaults*, *Published by others*, *See them* (`hidden=1`), *Published series*.
- [ ] `/changes/<id>`: sysadmin **Hide from You | Everyone** toggle vs member's *"hidden from you"* text.
- [ ] Viewer: `why` line (`Show it anyway`), `private` line (`Release`, `Release on a day…`), details `Shared by you` → `Withdraw from the family`, and `Tell a story about this photo`.
- [ ] `/held`: section headings, zoom tooltip ("Looks like a receipt…"), dock counts (`Up to here: release X, keep Y private`), `U` and `A` actions.
- [ ] `/agents`: copy buttons, `Another harness` disclosure, `· this device` disabled state, live refresh.

---

### B2. Phone uploads, ingestion hold (`private.py check`) & `/held` review (Phase 5)

Run against the `$SCRATCH` server (with Bot approved as member #2):

1. **Bot uploads 3 files** (1 normal landscape photo, 1 synthetic receipt/document image, 1 image with `X-Screenshot: 1` header) using `PUT /api/upload/2026/11/27/<name>.jpg` with `X-Batch: test1/3`.
   - Verify files land under `$SCRATCH/iphone/m2/2026/11/27/` (member 2's folder, never root or `m1/`).
   - Verify the `.xmp` sidecar for the screenshot upload contains the `screenshot` keyword.
2. **Run ingest + hold check:**
   ```bash
   DB="$SCRATCH/estate.db" STORE="$SCRATCH/store" INBOX="$SCRATCH/iphone" CACHE="$SCRATCH/cache" \
     ./photo-estate/ingest-iphone.sh "$SCRATCH"
   ```
   - Verify `sharers` records member 2 for all 3 photos.
   - Verify `private` holds the receipt and `X-Screenshot: 1` photo (`why='held'`), and released the normal photo.
   - Verify Bot's `/api/inbox` has one `held` card (**`Kept private to you`** → **`Look them over`**).
   - Verify John (member 1) sees the normal photo and gets `404` on the 2 held photos.
3. **Review on `/held` (as Bot / Ben):**
   - Open `/held` → confirm both held photos appear with accurate reasons (*"Looks like a receipt…"*, *"The phone marked it a screenshot"*).
   - Press `R` on 1 photo to mark it for release; leave the other unmarked; press `U` (**Reviewed up to here**).
   - Verify:
     - Marked photo is now visible to John (`200` on `/thumb/`).
     - Unmarked photo leaves `/held` (`reviewed_at` set), stays private (`is:held` still finds it for Bot, `404` for John), and the `held` inbox item closes!
4. **Multi-sharer test:** John uploads the **exact same bytes** as Bot's still-held photo and ingests → verify both are in `sharers`, John sees it as shared, and Bot's viewer `private` line now says *"1 other member shared it too, so the family still sees it"*.

---

### B3. Tombstones & refused uploads (Phase 6 server side)

Run against `$SCRATCH` (with Bot as member 2):

1. Compute SHA-256 `$OPT_SHA` of a test JPEG `/tmp/opt-out.jpg`.
2. **Bot registers opt-out:**
   ```bash
   curl -sS -X POST "http://127.0.0.1:8769/api/tombstones" \
     -H "Tailscale-User-Login: bot@example.com" -H "X-Forwarded-For: 100.64.0.2" \
     -H "Content-Type: application/json" -d "{\"add\":[\"$OPT_SHA\"]}"
   # Verify GET /api/tombstones returns [$OPT_SHA]
   ```
3. **Upload WITH `X-Content-SHA256` (in-app uploader path):**
   - `PUT /api/upload/2026/11/27/opt1.jpg` with `-H "X-Content-SHA256: $OPT_SHA"` → expect **`HTTP 200`**, header **`X-Upload-Refused: opted_out`**, body `{"status":"refused: opted_out"}`, and NO file written under `$SCRATCH/iphone/m2/`.
4. **Upload WITHOUT `X-Content-SHA256` (background extension on a replaced phone):**
   - `PUT /api/upload/2026/11/27/opt2.jpg` without hash header → expect **`HTTP 200`**, header **`X-Upload-Refused: opted_out`**, staging file cleaned up, NO file in `$SCRATCH/iphone/m2/`.
5. **Per-member isolation:** John (member 1) uploads the exact same `/tmp/opt-out.jpg` → expect **`HTTP 201 {"status":"stored"}`**!
6. **Lift opt-out:** Bot calls `POST /api/tombstones` with `{"lift":["$OPT_SHA"]}` → re-upload as Bot now returns **`HTTP 201 {"status":"stored"}`**.

---

### B4. Estate's agent tasks, questions, stories, transcription & growing series (Phase 7 + Phase 8)

Run against `--demo` (or `$SCRATCH` for ingest-triggered series updates):

1. **Questions & weekly allowance (`ALLOWANCE = 3`):**
   - Via `/mcp` (as Ada's approved agent or local sysadmin), call `ask_member` 5 times with 5 distinct `group_key`s:
     - 1 targeted to Ben (`to: "Ben"`),
     - 1 open to the family (`to` omitted),
     - 1 naming a photo private to Ada (must be **refused** with an error — never filed!),
     - 3 more to test the weekly cap.
   - Open `/inbox` as Ben → confirm **at most 3** `A question for you` cards are dealt!
2. **Answering typed & spoken (`/inbox?ask=<group>`):**
   - Click **`Answer`** on Ben's question card:
     - Type an answer and click **`Send answer`** → confirm story card renders under the question, appears in the photo viewer for both Ben and Ada (`GET /api/photos/<sha>/stories`), and closes the inbox item once all questions in the group are handled.
     - On a second question, click **`Record`** in the browser (or upload a test `.m4a` generated by `say -o /tmp/story.m4a --data-format=aac "This was Thanksgiving in 1998."` via `POST /api/questions/<id>/answer?seconds=3` with `Content-Type: audio/mp4`) → confirm:
       - Audio is stored in the blob store with **no `assets` row** (does not appear in Library/Search!).
       - Card shows *"Being written down…"* and polls until Parakeet finishes (`transcript_state: "done"`) with accurate text.
       - Audio plays in the viewer and supports HTTP `Range` (`206`).
3. **"I don't know" & dismissing a question card (`Question.tla`):**
   - On a **single-recipient** question (to Ben), click **`I don’t know`** (or dismiss its inbox card) → confirm question status becomes `closed` and Ben is not asked again.
   - On a **family** question, Ben dismisses it → confirm Ada **still** receives and can answer the same family question!
4. **Tell a story with no question:**
   - Open any photo in the viewer → under details, click **`Tell a story about this photo`** → submit a typed or spoken story → confirm it shows with teller name and date.
   - Privacy check: if Ben withdraws a photo that has a story, confirm Ada gets `404` on `/api/photos/<sha>/stories` and `/api/stories/<id>/recording`!
5. **Growing series (`grows_from`) & `series_update`:**
   - As Ben, run a search and choose **Keep it growing** in the album menu (creates a series with `grows_from`).
   - Ingest a new matching photo into `$SCRATCH` → wait for `listeners.py` → confirm Ben gets a **`New for a series`** (`series_update`) inbox card (**`Look at them`** → `/?album=<id>&candidates=1`).
   - Test both paths:
     - **Web:** deselect 1 candidate and click **`Add`** (or **`None of these`**) → closes the inbox item.
     - **Personal agent (Phase 8):** on a second ingest, Ben's approved agent calls `journal_since` → sees `series.update_requested` with `waiting: true` → calls `amend_album` with `request_done: true` → closes Ben's inbox item!
6. **Estate agent tasks (`For me` vs `For the family`, if `claude` / `agent.env` is available):**
   - On `/changes`, submit one task with **`For me`** as Ben (verify Ada gets `404` on `GET /api/tasks/<id>`, and a hiding set creates a `To look over` inbox item for Ben).
   - Submit one task with **`For the family`** (`family: true`) → verify it runs as the family archivist (sees only `NOBODY`, creates a published family series visible to all members).

---

### B5. Append-only triggers & `estate.py purge` (Phase 2)

Run against `$SCRATCH` ONLY (never the real DB!):
1. **Trigger check:**
   ```bash
   sqlite3 "$SCRATCH/estate.db" "DELETE FROM journal WHERE id=1;"   # Must fail with trigger error
   sqlite3 "$SCRATCH/estate.db" "DELETE FROM assets LIMIT 1;"       # Must fail with trigger error
   sqlite3 "$SCRATCH/estate.db" "DELETE FROM members LIMIT 1;"      # Must fail with trigger error
   sqlite3 "$SCRATCH/estate.db" "DELETE FROM stories LIMIT 1;"      # Must fail with trigger error
   ```
2. **Purge check:** Pick one scratch photo `$PURGE_SHA` (ideally one that has a story):
   ```bash
   cd photo-estate
   uv run estate.py --db "$SCRATCH/estate.db" purge "$PURGE_SHA" \
     --reason "manual scratch test" --store "$SCRATCH/store" \
     --cache "$SCRATCH/cache" --backup-dir "$SCRATCH/backups"
   ```
   - Verify backup file created + `pragma quick_check` ok; file removed from `$SCRATCH/store`; `photo.purged` entry in `journal`; member-0 tombstone in `tombstones`; photo removed from `story_photos` while story row survives; re-uploading the same bytes returns `200` + `X-Upload-Refused: purged`.

---

## Track C: Real iPhone tests (John's iPhone now → Carolyn's iPhone pilot)

The bot runs on your laptop over userspace `tailscaled`, and the iOS Simulator cannot run `PHBackgroundResourceUploadJobExtension` or generate real PhotoKit screenshot flags. These scenarios require a real iPhone.

### C1. John's iPhone (build 23 against `home-compute` — test now!)

- [ ] **First launch & `/api/me`:** Open Photo Estate on your iPhone → confirm 4 tabs (`Library`, `Albums`, `Inbox`, `Search`), Inbox badge matches web `/inbox`, and `On this iPhone → Uploads from this iPhone` shows your member identity and `everything` policy.
- [ ] **Cross-device agent approval:** Complete Scenario A4 Part 2 from the iPhone's **Inbox** tab.
- [ ] **Native withdraw & release:** Open one of your photos in the iPhone viewer → Details → **`Shared by you`** → **`Withdraw from the family`** → confirm `"Private to you"` mark appears in caption and photo vanishes from Bot's `/api/search` (if Bot is temporarily active) → tap **`Release`**.
- [ ] **Real background upload + PhotoKit `X-Screenshot: 1`:**
  - Take a real **screenshot** on your iPhone (Volume Up + Side button), close the app, and wait for the background upload extension to run (check `Uploads from this iPhone → Background upload activity`).
  - Verify on `home-compute` that the file landed under `/mnt/estate/iphone/m1/...`, its `.xmp` sidecar has `screenshot`, and `private.py check` held it automatically (`phone_screenshot` reason on `/held`!).
- [ ] **Hidden album exclusion:** Take a throwaway photo on your iPhone and immediately move it to Apple Photos' **Hidden** album before the extension wakes → confirm it is **never** uploaded to `/mnt/estate/iphone/m1/`.
- [ ] **Native voice story + Parakeet on `home-compute` (optional real memory!):**
  - Pick one real family photo you actually want a voice memory on!
  - In the iPhone viewer details, tap **`Tell a story`** → tap **`Record`** → confirm iOS microphone permission prompt appears with usage text → record a 5–10 second real story → play it back locally → tap **`Send`**.
  - Confirm `"Being written down…"` updates within ~10–20 seconds with an accurate Parakeet transcript from `home-compute`'s RTX 2080, and **`Play the recording`** streams cleanly on both iPhone and web!
- [ ] **Web-to-phone sync consistency (`PhoneReplica.tla`):** Favourite a photo on the web, hide one in your personal filter, and withdraw one → pull to refresh on iPhone → confirm all three changes reflect cleanly with no stale rows.

---

### C2. Carolyn's iPhone pilot (first real human & first gated member)

**Before starting C2:**
- [ ] Finish reviewing your `/held` queue on `home-compute` so nothing unintended is shared and no family photos are stuck private.
- [ ] Confirm `Estate Tester` is **`Turned off`** on `/members`.
- [ ] Invite Carolyn's Tailscale account into `group:family` and install Photo Estate build 23 on her iPhone.

**Pilot checklist (observe without over-explaining — note any confusing wording!):**
1. **Request access:** Carolyn opens the app / web page before you approve her → confirm she sees the request-access screen naming her Tailscale login and *"Ask John to let you in"*, submits her name, and gets the waiting confirmation.
2. **Approve as gated member:** You get the **`Asking to be let in`** item in your Inbox → open `/members` → set Carolyn's **Uploads** policy to **`Reviews each batch`** (or **`Reviews what may be private`**) and link **In photos** to her person in People → click **`Let in`**.
3. **First sync & per-member feed:** Carolyn opens the iPhone app → confirm `~/estate/sync-feed-<carolyn_id>.db` builds (~1 s) and her Library loads with your shared photos (and **none** of your private/held photos or personal hides).
4. **First-share append-only disclosure:** Confirm Carolyn sees:
   > *"Shared photos become part of the family estate. You can withdraw one from view later, but not erase it."*
   before a single photo leaves her phone.
5. **Phone gate (`review` policy):**
   - Confirm **`Upload recent photos`** is **hidden** on her Uploads screen.
   - Have Carolyn take 2 test photos (1 normal photo + 1 real screenshot or photo of a receipt), close the app, wait for the extension to wake, then open the app.
   - Confirm **nothing** reached `/mnt/estate/iphone/m<carolyn_id>/` yet, and Inbox → **`On this iPhone`** shows *"2 new photos"*.
   - Tap to review → mark the screenshot/receipt as *kept back* → tap **`Share 1, keep 1 back`**.
   - Confirm:
     - The normal photo uploads immediately and appears in both Carolyn's and John's libraries within ~15 seconds.
     - The kept-back photo **never** reaches `home-compute`, its hash appears in `tombstones` for Carolyn's `member_id`, and it appears under **`Kept back on this iPhone`** with **`Share after all`**.
6. **Phone gate (`review_flagged` policy):**
   - Switch Carolyn to **`Reviews what may be private`** on `/members`, refresh her app, and take 1 normal photo + 1 photo of a printed receipt/document (6+ lines of text) + 1 screenshot.
   - Confirm the normal photo uploads automatically while the receipt (Vision text flag) and screenshot (PhotoKit flag) wait in her Inbox!
7. **Older photos chunks:** In Inbox → **`Older photos`**, confirm *Since you joined* and year-by-year chunks offer **`Share…`** and **`Skip`**.
8. **Shared story & personal favourite:** Have Carolyn favourite a photo (confirm it does NOT favourite for John) and tell one real spoken story about a family photo (confirm John can read the transcript and play her recording on his phone and web).
9. **UX notes:** Write down any screen, button label, or concept ("lens", "series", "kept back", "withdraw") where Carolyn hesitated or had to ask what it meant.

---

## 4. Session scorecard

| ID | Scenario | Track | Result | Notes / bugs found |
|---|---|---|---|---|
| A0 | Tailnet ACL (`:8766` only) & non-member `403` lockout | Real | [x] | Passed 2026-11-27 (`:22` & `:8790` blocked; `/api/info` `{"member":false}`; `/` shows `jflam42@gmail.com`; all protected routes `403`). Renamed sysadmin `jlam` → `John` (`POST /api/members/1`) and verified `/` now says *"Ask John to let you in"*. |
| A1 | Request access → Inbox → Approve → Role boundaries | Real | [x] | Passed 2026-11-27 (concurrent double-POST idempotent; approved via iOS app Inbox tab; Bot active as `#3`, sees `103,017` photos / `0` favs vs John's `110,696` / `180`; all SYSADMIN routes `403`, `/members` HTML says *"Only John can open this"*). |
| A2 | Private-photo red team (pixels, metadata, sync, MCP, series) | Real | [x] | Passed 2026-11-27 (14/14 vectors on held `IMG_3365` & withdrawn `IMG_2956` `aff191c2…` incl. `/face/76552`, `/api/photos/<sha>`, `/mcp`, and live `/api/sync` `deleted` + release restore). Also built & deployed PR #175 (`/?photo=<sha>` + Copy link on web & iOS Build 23). |
| A3 | Personal favourites, filter lenses, proposals, `lens_changed`, series | Real | [x] | Passed 2026-11-28 (personal fav + filter isolated; `Estate defaults` opt-out +6,069 & Show it anyway verified; propose → Decline → Subscribe → why-line → Hide it again → revert → `A lens you follow` auto-dismiss → Unsubscribe; cleaned up). |
| A4 | Personal agents, `tailscale whois`, same-device block, iPhone approve | Real | [x] | Passed 2026-11-28 (`tailscale whois` resolved `node:nwHNrX2Gy911CNTRL` / `estate-tester`; `tools/list` 15 tools incl. `journal_since`, excl. task tools; pending write/task `isError`; same-device approve `403`, revoke `200`, post-revoke `/mcp` `403`; `drbeast · this device` verified `Allowed` on `/agents`). |
| A5 | Revocation, last-sysadmin guard, re-admission | Real | [x] | Passed 2026-11-28 (immediate `403` across `/api/me`, `/api/search`, `/api/sync`, `/api/lenses`, `/api/inbox`, `/api/agents`, `/thumb/<sha>`, and `/` HTML *"John has turned off jflam42@gmail.com’s way in to this library"* with no restart; left `Estate Tester` turned off). |
| B1 | Visual multi-user UI pass (light & dark on `--demo`) | Demo | [x] | Passed 2026-11-28 (16 Playwright desktop + 390×844 mobile screenshots in light & dark mode across `/members`, `/inbox`, `/agents`, `/?albums` Filters, Viewer private line + details, `/held`, and private `/changes/<id>` screen; 0 JS/page errors, clean contrast & layout). |
| B2 | Uploads into `m<id>/`, `private.py check` hold, `/held` review, multi-sharer | Scratch | [x] | Passed 2026-11-28 (3 uploads landed in `m2/`, screenshot XMP written, SigLIP2 held both synthetic receipt and `X-Screenshot: 1` while sharing normal landscape; `/held/review` released 1 / kept 1 & closed inbox; multi-sharer `others_sharing: 1` verified). Caught & fixed bug in `ingest-iphone.sh`: `count()` now includes `sharers` (and checks unchecked `private.why='new'` rows) so a 2nd member uploading a duplicate SHA no longer exits early without running `private.py check` and `catalog_ready`. |
| B3 | Tombstones & `200 X-Upload-Refused` (with & without hash header) | Scratch | [x] | Passed 2026-11-28 (`POST/GET /api/tombstones`, `200 X-Upload-Refused: opted_out` with and without `X-Content-SHA256`, no file written, John's upload of same bytes `201`, lift → Bot upload `201`). |
| B4 | Estate agent tasks, `ask_member` cap, typed/spoken stories, growing series | Demo/Scratch | [x] | Passed 2026-11-28 (`ask_member` refused private photo; 5 eligible questions capped at `ALLOWANCE=3`; typed + spoken `.m4a` stories stored with no `assets` row and `206` Range streaming; single-recipient dismiss closed vs family dismiss still delivered to & answered by 3rd member; withdrawing photo returned `404` on `/stories` and `/recording`). |
| B5 | Append-only SQLite triggers & `estate.py purge` | Scratch | [x] | Passed 2026-11-28 (SQLite `DELETE` triggers blocked `journal`, `assets`, `members`, `stories`; `estate.py purge` created `quick_check`-verified backup, removed store file, journaled `photo.purged`, added `member_id=0` tombstone, removed `story_photos` while keeping `stories` row, and re-upload returned `200 X-Upload-Refused: purged`). |
| C1 | John's iPhone (build 23): Inbox, withdraw, screenshot hold, Hidden album, voice story | iPhone | [ ] | |
| C2 | Carolyn's iPhone pilot: join, disclosure, `review` & `review_flagged` gate, wording | iPhone | [ ] | |
