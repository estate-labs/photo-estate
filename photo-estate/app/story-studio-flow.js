// story-studio-flow.js: pure state & chapter helpers for the Album Story Studio ("Hit Record once & flip
// through the shoebox") and synchronized Narrated Album Playback (Phase C). Zero DOM dependencies.

/** @typedef {{ sha: string, start_sec: number, end_sec: number | null }} Chapter */

/** @param {number} n */
const round1 = n => Math.round(Math.max(0, n) * 10) / 10;

/**
 * Tracks photo chapter timecodes during one continuous album narration, including revisiting earlier photos.
 * Sub-0.25s rapid flip-through hops are collapsed on finish() unless every chapter was short.
 */
export function chapterTracker() {
  /** @type {Chapter[]} */
  let list = [];

  return {
    /** @param {string} sha */
    start(sha) {
      list = sha ? [{ sha, start_sec: 0, end_sec: null }] : [];
    },

    /**
     * Record flipping to `sha` at `elapsedSec` seconds into the recording.
     * @param {string} sha
     * @param {number} elapsedSec
     */
    visit(sha, elapsedSec) {
      if (!sha) return;
      const t = round1(elapsedSec);
      const cur = list[list.length - 1];
      if (!cur) {
        list.push({ sha, start_sec: t, end_sec: null });
        return;
      }
      if (cur.sha === sha) return;
      const clamped = Math.max(cur.start_sec, t);
      cur.end_sec = clamped;
      list.push({ sha, start_sec: clamped, end_sec: null });
    },

    /**
     * Close the final chapter and return normalized `{ chapters, photos }` ready for POST /api/stories.
     * @param {number} totalSec
     * @returns {{ chapters: Chapter[], photos: string[] }}
     */
    finish(totalSec) {
      const end = round1(totalSec);
      if (!list.length) return { chapters: [], photos: [] };
      const raw = list.map(c => ({ ...c }));
      const last = raw[raw.length - 1];
      last.end_sec = Math.max(last.start_sec, end);
      // Drop accidental sub-0.25s pass-through hops (when skipping quickly past photos to reach another),
      // extending the preceding chapter to cover that tiny gap; keep at least one chapter.
      /** @type {Chapter[]} */
      const kept = [];
      for (const c of raw) {
        const dur = (c.end_sec ?? c.start_sec) - c.start_sec;
        if (dur < 0.25 && raw.length > 1) continue;
        const prev = kept[kept.length - 1];
        if (prev && prev.sha === c.sha) {
          prev.end_sec = c.end_sec;
        } else {
          if (prev) prev.end_sec = c.start_sec;
          kept.push(c);
        }
      }
      const finalChapters = kept.length ? kept : [raw[0]];
      finalChapters[0].start_sec = 0;
      finalChapters[finalChapters.length - 1].end_sec = Math.max(finalChapters[finalChapters.length - 1].start_sec, end);
      const photos = [...new Set(finalChapters.map(c => c.sha))];
      return { chapters: finalChapters, photos };
    },

    /** @returns {Chapter[]} */
    chapters() {
      return list.map(c => ({ ...c }));
    },

    /** @returns {Chapter | null} */
    current() {
      return list.length ? { ...list[list.length - 1] } : null;
    },
  };
}

/**
 * Index of the chapter active at playback time `sec`, or -1 if `chapters` is empty.
 * @param {readonly Chapter[]} chapters
 * @param {number} sec
 * @returns {number}
 */
export function activeChapter(chapters, sec) {
  if (!chapters || !chapters.length) return -1;
  const t = Math.max(0, sec || 0);
  let idx = 0;
  for (let i = 0; i < chapters.length; i++) {
    if (chapters[i].start_sec <= t + 0.05) idx = i;
    else break;
  }
  return idx;
}

/**
 * First chapter matching `sha` (for "Play from 0:38" in the photo viewer), or null.
 * @param {readonly Chapter[]} chapters
 * @param {string} sha
 * @returns {Chapter | null}
 */
export function chapterForPhoto(chapters, sha) {
  if (!chapters || !sha) return null;
  return chapters.find(c => c.sha === sha) || null;
}

/**
 * Build the POST /api/stories URL for a spoken album narration (headers carry X-Story-Chapters).
 * @param {{ seconds: number }} clip
 * @param {{ albumId?: number | null, guestName?: string | null, photos?: string[] }} [opts]
 * @returns {string}
 */
export function studioStoryPath(clip, { albumId = null, guestName = null, photos = [] } = {}) {
  const qs = new URLSearchParams();
  qs.set("seconds", Math.max(0, clip.seconds || 0).toFixed(1));
  if (albumId) qs.set("album_id", String(albumId));
  if (guestName && guestName.trim()) qs.set("guest_name", guestName.trim());
  if (photos.length) qs.set("photos", photos.join(","));
  return `/api/stories?${qs.toString()}`;
}
