// query.js: the question the Search tab asks, as a value, and as the query string that is both the page's
// address (?q=kitten&person=Ada) and what /api/search is sent. search.html holds the question being
// asked (S); everything here is a pure function of one.
//
//   KEYS                 the facets a question can be narrowed by, in the order they are written
//   blank()              the empty question
//   copy(s)              a question that can be changed without changing `s`
//   toParams(s)          -> URLSearchParams
//   fromParams(p)        <- URLSearchParams (what toParams wrote, or an address typed by hand)
//   filtered(s)          whether it is narrowed by anything but its words
//   isEmpty(s)           whether it asks nothing at all
//   growsFrom(s)         the question as a series grows from it (search_photos' arguments), or null if it can't
//   FIELD_STEPS          the field the words are typed in: resting or typing

/** @typedef {"country" | "region" | "city" | "person" | "album" | "camera" | "lens" | "trip"} Facet */

/**
 * @typedef {object} Query
 * @property {string} q        the words: a description of the photo
 * @property {boolean} plain   names in the words are words, not people (names=0)
 * @property {string} sha      photos like this one (/api/similar)
 * @property {string} event    the photos of one event
 * @property {string} stack    the shots of one stack
 * @property {boolean} fav     favourites only
 * @property {boolean} video   videos only (kind=video)
 * @property {boolean} photo   photos only (kind=photo); never with `video`: the scope control sets one, the other or neither
 * @property {boolean} hidden  only what the member's filters hide (hidden=1): "show hidden"
 * @property {string} scope    "" | "everyone" | "mine" | "private" (multiplayer library/search scope)
 * @property {string[]} sharer contributor member ids (sharer=1&sharer=2)
 * @property {string} from     the first month, "YYYY-MM"
 * @property {string} to       the last month
 * @property {string} sort     "" (the server's choice), or an order by name
 * @property {Record<Facet, string[]>} f   the values chosen for each facet
 */

/** @type {readonly Facet[]} */
export const KEYS = ["country", "region", "city", "person", "album", "camera", "lens", "trip"];

/** The parts of a question that are one string in the address when set. */
const TEXT = /** @type {const} */ (["event", "stack", "from", "to", "sort"]);

/** Valid library/search scope values. */
const SCOPES = new Set(["everyone", "mine", "private"]);

/**
 * @param {(k: Facet) => string[]} of
 * @returns {Record<Facet, string[]>}
 */
function facets(of) {
  const f = /** @type {Record<Facet, string[]>} */ ({});
  for (const k of KEYS) f[k] = of(k);
  return f;
}

/** @returns {Query} */
export const blank = () => ({ q: "", plain: false, sha: "", event: "", stack: "", fav: false, from: "", to: "", sort: "", video: false, photo: false, hidden: false, scope: "", sharer: [], f: facets(() => []) });

/**
 * @param {Query} s
 * @returns {Query}
 */
export const copy = s => ({ ...s, sharer: [...s.sharer], f: facets(k => [...s.f[k]]) });

/**
 * @param {Query} s
 * @returns {URLSearchParams}
 */
export function toParams(s) {
  const p = new URLSearchParams();
  if (s.q) p.set("q", s.q);
  if (s.q && s.plain) p.set("names", "0");        // names typed in the search are words, not people
  if (s.sha) p.set("sha", s.sha);
  for (const k of KEYS) for (const v of s.f[k]) p.append(k, v);
  for (const k of TEXT) if (s[k]) p.set(k, s[k]);
  if (s.fav) p.set("fav", "1");
  if (s.hidden) p.set("hidden", "1");
  if (s.scope && SCOPES.has(s.scope)) p.set("scope", s.scope);
  for (const m of s.sharer) if (m) p.append("sharer", m);
  if (s.video) p.set("kind", "video");
  else if (s.photo) p.set("kind", "photo");
  return p;
}

/**
 * @param {URLSearchParams} p
 * @returns {Query}
 */
export function fromParams(p) {
  const s = blank();
  s.q = p.get("q") || "";
  s.sha = p.get("sha") || "";
  for (const k of TEXT) s[k] = p.get(k) || "";
  for (const k of KEYS) s.f[k] = p.getAll(k);
  s.fav = p.get("fav") === "1";
  s.hidden = p.get("hidden") === "1";
  const sc = p.get("scope") || "";
  s.scope = SCOPES.has(sc) ? sc : "";
  s.sharer = p.getAll("sharer").filter(Boolean);
  s.video = p.get("kind") === "video";
  s.photo = p.get("kind") === "photo";
  s.plain = p.get("names") === "0";
  return s;
}

/**
 * Whether the question is narrowed by anything but its words: a facet, an event, a stack, favourites,
 * videos, dates, what the member's filters hide, scope, or contributors.
 * @param {Query} s
 * @returns {boolean}
 */
export const filtered = s => KEYS.some(k => s.f[k].length > 0) || !!(s.event || s.stack || s.fav || s.video || s.photo || s.from || s.to || s.hidden || s.scope || s.sharer.length);

/**
 * Whether the question asks nothing: no words, no photo to be like, no filter.
 * @param {Query} s
 * @returns {boolean}
 */
export const isEmpty = s => !s.q && !s.sha && !filtered(s);

/**
 * The question as a series (an album that grows from a search: POST /api/albums {grows_from}) is given it: the
 * arguments search_photos takes (browse.find). null for a question a series cannot grow from: nothing asked, a
 * photo to be like, a stack, what the member's filters hide, a lens, an order, or more than one value where
 * search_photos takes one (two places, two albums...). The words are taken as words (names in them are not read
 * as people, as the search box does).
 * @param {Query} s
 * @returns {Record<string, any> | null}
 */
export function growsFrom(s) {
  if (isEmpty(s) || s.sha || s.stack || s.hidden || s.scope || s.sharer.length || s.sort || s.f.lens.length) return null;
  const places = [...s.f.city, ...s.f.region, ...s.f.country];
  if (places.length > 1 || s.f.album.length > 1 || s.f.camera.length > 1 || s.f.trip.length > 1) return null;
  /** @type {Record<string, any>} */ const g = {};
  if (s.q) g.query = s.q;
  if (s.f.person.length) g.people = [...s.f.person];
  if (places.length) g.place = places[0];
  if (s.f.album.length) g.album = s.f.album[0];
  if (s.f.camera.length) g.camera = s.f.camera[0];
  if (s.f.trip.length) g.trip = +s.f.trip[0];
  if (s.event) g.event = +s.event;
  if (s.from) g.date_from = s.from;
  if (s.to) g.date_to = s.to;
  if (s.fav) g.favorite = true;
  if (s.video) g.kind = "video";
  else if (s.photo) g.kind = "photo";
  return g;
}

/** @typedef {"resting" | "typing"} FieldState */

// The field the question's words are typed in is resting or being typed in. Typing starts with a tap in it
// and ends however it ends (a search, Cancel, a tap elsewhere): search.html's FIELD, a strict machine.
export const FIELD_STEPS = /** @type {Record<FieldState, readonly FieldState[]>} */ ({
  resting: ["typing"],
  typing: ["resting"],
});
