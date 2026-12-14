# Photo Estate

A family's photo library: a web app and server in `photo-estate/` (Python scripts run with `uv`, inline dependencies, a plain HTTP server and SQLite), and an iPhone app in `ios/` (needs Xcode on a Mac).

## Working on the Web App & Server

- The main web page is `photo-estate/search.html`; the server entrypoint is `photo-estate/embed.py`. Each module's docstring lists its API.
- Run locally on the demo library only, never a real library:
  `cd photo-estate && HF_HUB_OFFLINE=1 uv run embed.py serve --demo --port 8767`
- Shared browser modules live in `photo-estate/app/*.js`: native ES modules with JSDoc types (`dom.js`, `api.js`, `fsm.js`, `toast.js`, `format.js`, `query.js`, `layout.js`, `*-flow.js`, `favourite.js`), imported by path (`/app/dom.js`), no bundler. Strict state machines (`flow()` in `fsm.js`) live in a module with a unit test, not inline in HTML. Page scripts are modules (nothing on `window`, no `onclick="..."`).
- **Python tests & lint:** `uv run pytest` from `photo-estate/` (`-m "not slow"` is the fast CI tier); `uv run ruff check .` lints. Never modify the checked-in demo library (`photo-estate/demo/`).
- **JS module checks:** From `photo-estate/app/` with Node 22: `npm ci` once, then `npm run typecheck` and `npm test`.
- **Pre-PR gate:** Before opening a pull request, run `bash photo-estate/tools/check.sh` and open the PR only on `CHECKS PASSED`. `main` requires CI's `ci` check. Do not enable auto-merge unless asked.
- **UI verification:** For any change to a web page, verify with Playwright in light and dark mode (and across Duo Portrait, Duo Landscape, and Desktop via `estate-verify-ui`) and visually inspect screenshots.

## State Machines & TLA+ Models

- State that more than one thing writes (two requests, a request and a background job, the app and a script) and that decides what someone is shown or allowed has a TLA+ model in `photo-estate/specs/`, checked by TLC (`uv run pytest tests/test_specs.py`).
- See `photo-estate/specs/README.md` for workflow: model as-is, run TLC (never claim checked without running it), replay traces as failing tests, fix, then model the fix. Changes adding a writer or state to a modelled machine must update its model in the same PR.
- `photo-estate/specs/machines.toml` registers every such state (`photo-estate/tests/test_machines.py` enforces it). Never renew a model's `stamp` without reading its actions, and never add a new machine as `unmodelled`.

## Docs

- `docs/README.md` maps every document. The book is `docs/book/` (`02-code-tour.md` is the code map, `appendix-b-http-api.md` is the HTTP API); plans and measurements live in `docs/notes/`.
- Any change adding a file, endpoint, MCP parameter, or feature must update the relevant book chapter, `docs/book/appendix-b-http-api.md`, and `docs/book/02-code-tour.md` as appropriate.

## Branching & Deployment Policy

- **Always work on a feature branch and open a pull request.** Never touch `main`, merge, or deploy to a live host unless explicitly asked.
- **Production host (`home-compute`):** Since 2026-11-24 the real app runs on `home-compute` (`~/src/photo-estate`, catalog `~/estate/estate.db`, store `/mnt/estate/store`, exposed via `estate-proxy` at `https://photos.home.iunknown.com/`, systemd unit `photo-search.service`, log `~/.local/state/photo-search.log`). Follow `photo-estate/deploy/HOME-COMPUTE.md` when asked to deploy (back up `estate.db` before schema changes, check `/api/info` and logs).
- **Legacy Mac mini / iOS / Cloud sessions:** Historical Mac mini deploy notes (now used only for demo `:8767` and cloud preview `:8768`) live in `photo-estate/deploy/MAC-MINI.md`. Cloud-session rules and preview publishing (`photo-estate/tools/cloud-preview.sh`) live in `photo-estate/deploy/CLOUD-SESSIONS.md`. iOS device builds use `ios/deploy.sh` from a Mac with Xcode.
