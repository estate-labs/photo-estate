import { describe, it } from "node:test";
import assert from "node:assert/strict";
import { activeChapter, chapterForPhoto, chapterTracker, studioStoryPath } from "../story-studio-flow.js";
import { storyHtml, toldBy } from "../story-flow.js";

describe("story-studio-flow: chapterTracker", () => {
  it("stamps sequential chapters, handles revisiting a photo, and closes on finish", () => {
    const tr = chapterTracker();
    tr.start("aaa");
    tr.visit("aaa", 3.2);          // same photo: no-op
    tr.visit("bbb", 12.44);
    tr.visit("aaa", 28.0);         // revisit earlier photo
    const { chapters, photos } = tr.finish(42.5);
    assert.deepEqual(photos, ["aaa", "bbb"]);
    assert.deepEqual(chapters, [
      { sha: "aaa", start_sec: 0, end_sec: 12.4 },
      { sha: "bbb", start_sec: 12.4, end_sec: 28 },
      { sha: "aaa", start_sec: 28, end_sec: 42.5 },
    ]);
  });

  it("drops accidental sub-0.25s pass-through hops and merges adjacent same-photo chapters", () => {
    const tr = chapterTracker();
    tr.start("p1");
    tr.visit("p2", 5.0);
    tr.visit("p3", 5.1);           // 0.1s hop over p2 while advancing to p3
    tr.visit("p1", 10.0);
    const { chapters, photos } = tr.finish(15.0);
    assert.deepEqual(photos, ["p1", "p3"]);
    assert.deepEqual(chapters, [
      { sha: "p1", start_sec: 0, end_sec: 5.1 },
      { sha: "p3", start_sec: 5.1, end_sec: 10 },
      { sha: "p1", start_sec: 10, end_sec: 15 },
    ]);
  });
});

describe("story-studio-flow: activeChapter, chapterForPhoto, studioStoryPath", () => {
  const chs = [
    { sha: "p1", start_sec: 0, end_sec: 10 },
    { sha: "p2", start_sec: 10, end_sec: 25 },
    { sha: "p1", start_sec: 25, end_sec: 40 },
  ];

  it("finds active chapter at start, middle, boundary, scrub back, and end", () => {
    assert.equal(activeChapter([], 5), -1);
    assert.equal(activeChapter(chs, 0), 0);
    assert.equal(activeChapter(chs, 9.9), 0);
    assert.equal(activeChapter(chs, 10.0), 1);
    assert.equal(activeChapter(chs, 24.9), 1);
    assert.equal(activeChapter(chs, 25.0), 2);
    assert.equal(activeChapter(chs, 99), 2);
  });

  it("finds first matching chapter for a photo", () => {
    assert.equal(chapterForPhoto(chs, "p2")?.start_sec, 10);
    assert.equal(chapterForPhoto(chs, "p1")?.start_sec, 0);
    assert.equal(chapterForPhoto(chs, "p9"), null);
  });

  it("formats spoken studioStoryPath with album_id and guest_name", () => {
    const url = studioStoryPath({ seconds: 42.54 }, { albumId: 7, guestName: "Grandma Ruth", photos: ["a", "b"] });
    assert.equal(url, "/api/stories?seconds=42.5&album_id=7&guest_name=Grandma+Ruth&photos=a%2Cb");
  });

  it("renders guest attribution and chapter playback buttons in story-flow", () => {
    const s = {
      id: 9, told_by: { id: 1, name: "Ada" }, guest_name: "Grandma Ruth", album_id: 7,
      told_at: "2026-11-23T12:00:00Z", text: null, question: null, photos: ["p1", "p2"], chapters: chs,
      recording: { url: "/api/stories/9/recording", type: "audio/mp4", seconds: 40 },
      transcript: "The red wooden boat", transcript_state: /** @type {"done"} */ ("done"),
    };
    assert.match(toldBy(s), /^Grandma Ruth \(recorded by Ada\) · /);
    const html = storyHtml(s, { photo: "p2" });
    assert.match(html, /data-story-play="9"/);
    assert.match(html, /data-story-seek="9" data-sec="10"/);
  });
});
