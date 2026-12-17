// The practice drive's pretend consent page (intake/api.py: consent_page, only in --sandbox): Allow answers the job
// the page's address names (?job=), Cancel closes the page.
const $ = (/** @type {string} */ id) => /** @type {HTMLElement} */ (document.getElementById(id));

$("no").onclick = () => window.close();
$("ok").onclick = async () => {
  const job = Number(new URLSearchParams(location.search).get("job")) || 0;
  await fetch(`/api/intake/jobs/${job}/answer`,
    { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ value: "allow" }) });
  $("b").hidden = true;
  $("done").hidden = false;
  setTimeout(() => window.close(), 900);
};
