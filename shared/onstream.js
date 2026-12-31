// "On stream" bar along the bottom of the page: shows the match on the mainstage
// station (from the station board's start.gg feed). Always visible: a purple LIVE badge
// when a match is on the mainstage, a gray STREAM badge when not. Tapping it opens the stream.
// If this device picked a team (Log in > I'm on a team), the bar switches to "YOUR MATCH" with the
// station and opponent as soon as start.gg gives that team's set a station.
// Add to a page with:  <script src="/shared/onstream.js"></script>
(function () {
  if (document.documentElement.dataset.hubnav === "off") return;
  var H = window.HUB || {}, stream = (H.links || {}).stream || "";
  var css = document.createElement("style");
  css.textContent =
    ".onstream{position:fixed;left:0;right:0;bottom:0;z-index:45;display:flex;align-items:center;gap:10px;" +
    "padding:8px 12px calc(8px + env(safe-area-inset-bottom,0px));background:var(--t-bg-deep,#0c0c0c);border-top:1px solid var(--t-line,#333);" +
    "font:600 14px/1.3 var(--t-font,Arial,sans-serif);color:var(--t-ink-2,#ddd);text-decoration:none}" +
    "@media print{.onstream{display:none}}" +
    ".onstream .badge{flex:none;background:#9146ff;color:#fff;font-weight:800;font-size:12px;letter-spacing:.06em;padding:3px 8px;border-radius:var(--t-radius-sm,6px)}" +
    ".onstream .badge.off{background:#5b6270}" +
    ".onstream.mine{background:var(--t-accent,#e8602e);color:var(--t-accent-ink,#000);border-top-color:transparent}" +
    ".onstream.mine .badge{background:var(--t-accent-ink,#000);color:var(--t-accent,#e8602e)}" +
    ".onstream.mine .txt b,.onstream.mine .go{color:inherit}" +
    ".onstream.mine.new{animation:os-new .7s ease-in-out 6 alternate}" +
    "@keyframes os-new{to{filter:brightness(1.45)}}" +
    "@media (prefers-reduced-motion:reduce){.onstream.mine.new{animation:none}}" +
    ".onstream .txt{flex:1;min-width:0;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}" +
    // Ticker: only when the text doesn't fit, it slides left to show the rest, pauses, and slides back.
    ".onstream .txt.scroll{text-overflow:clip;mask-image:linear-gradient(90deg,#000 92%,transparent);-webkit-mask-image:linear-gradient(90deg,#000 92%,transparent)}" +
    ".onstream .txt .in{display:inline-block}" +
    ".onstream .txt.scroll .in{animation:os-tick var(--os-dur,8s) ease-in-out infinite alternate}" +
    "@keyframes os-tick{0%,15%{transform:translateX(0)}85%,100%{transform:translateX(var(--os-dx,0))}}" +
    "@media (prefers-reduced-motion:reduce){.onstream .txt.scroll{text-overflow:ellipsis;mask-image:none;-webkit-mask-image:none}.onstream .txt.scroll .in{animation:none}}" +
    ".onstream .txt b{color:var(--t-ink,#fff)}" +
    ".onstream .go{flex:none;color:#b18cff;font-weight:700}" +
    "body.has-onstream{padding-bottom:calc(48px + env(safe-area-inset-bottom,0px))}" +
    "body.has-onstream .toast,body.has-onstream #ops-conn{bottom:calc(58px + env(safe-area-inset-bottom,0px)) !important}";
  document.head.appendChild(css);
  var bar = document.createElement("a");
  bar.className = "onstream"; bar.setAttribute("aria-live", "polite");
  bar.innerHTML = '<span class="badge off">STREAM</span><span class="txt"><span class="in"></span></span>' + '<span class="go"></span>';
  document.body.appendChild(bar);
  var txt = bar.querySelector(".txt"), inner = bar.querySelector(".in"), badge = bar.querySelector(".badge"), go = bar.querySelector(".go"), lastHtml = "";
  function fit() {
    txt.classList.remove("scroll");
    var over = inner.scrollWidth - txt.clientWidth;
    if (over > 4) {
      var dx = over + 24;                                   // a little extra so the end isn't under the fade
      txt.style.setProperty("--os-dx", -dx + "px");
      txt.style.setProperty("--os-dur", Math.max(4, dx / 35 + 2).toFixed(1) + "s");   // ~35px per second
      txt.classList.add("scroll");
    }
  }
  var rt = null;
  window.addEventListener("resize", function () { clearTimeout(rt); rt = setTimeout(fit, 150); });
  function esc(x) { return String(x == null ? "" : x).replace(/[&<>"']/g, function (c) { return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]; }); }
  // ---------- this device's team ----------
  function get(k) { try { return localStorage.getItem(k); } catch (e) { return null; } }
  function norm(s) { s = String(s || "").toLowerCase(); return s.replace(/[^\p{L}\p{N}]/gu, "") || s.trim(); }
  // My team's set that has a station. Exact name first; then a near match ("Squids" / "Team Squids"),
  // but never one that is really another team on the list.
  function mySet(sets) {
    var me = norm(get("my-team")); if (!me) return null;
    var on = sets.filter(function (x) { return x.station != null; }), known = [];
    try { known = JSON.parse(get("team-list") || "[]").map(norm); } catch (e) {}
    function find(test) {
      var hits = [];
      on.forEach(function (x) { [["team1", "team2"], ["team2", "team1"]].forEach(function (p) { if (test(norm(x[p[0]].name))) hits.push({ set: x, me: x[p[0]], them: x[p[1]] }); }); });
      return hits.sort(function (a, b) { return (b.set.state === "in_progress") - (a.set.state === "in_progress"); });
    }
    var exact = find(function (n) { return n === me; });
    if (exact.length) return exact[0];
    var near = find(function (n) { return Math.min(n.length, me.length) >= 5 && (n.indexOf(me) >= 0 || me.indexOf(n) >= 0) && known.indexOf(n) < 0; });
    return near.length && near.every(function (h) { return norm(h.me.name) === norm(near[0].me.name); }) ? near[0] : null;
  }
  function link(href, label, out) {
    if (href) bar.href = href; else bar.removeAttribute("href");
    if (out) { bar.target = "_blank"; bar.rel = "noopener"; } else { bar.removeAttribute("target"); bar.removeAttribute("rel"); }
    go.textContent = href ? label : "";
  }
  // state: "mine" (your match has a station), "live" (a match is on the mainstage), "off" (nothing on stream), "unknown" (start.gg can't be reached)
  function show(state, html) {
    var mine = state === "mine";
    badge.textContent = mine ? "YOUR MATCH" : state === "live" ? "LIVE" : "STREAM";
    badge.classList.toggle("off", !mine && state !== "live");
    bar.classList.toggle("mine", mine);
    if (!mine) bar.classList.remove("new");
    document.body.classList.toggle("has-mine", mine);
    if (mine) link("/stations/", "Stations ›"); else link(stream, "Watch ›", true);
    if (html !== lastHtml) { lastHtml = html; inner.innerHTML = html; fit(); }   // don't restart the ticker if nothing changed
  }
  var OFF = "No match currently on stream", UNKNOWN = stream ? "Watch the stream" : "Stream info isn’t available right now";
  var lastGood = 0;
  async function tick() {
    if (document.hidden || (getComputedStyle(bar).display === "none" && !get("my-team"))) return;
    try {
      var r = await fetch("/api/bracket");
      if (!r.ok) throw 0;
      var sets = await r.json();
      if (!Array.isArray(sets)) throw 0;
      lastGood = Date.now();
      var m = mySet(sets);
      if (m) {
        show("mine", (m.set.station === "M" ? "Mainstage" : "Station " + esc(m.set.station)) + " · <b>" + esc(m.me.name) + " vs " + esc(m.them.name) + "</b>" +
          (m.me.score || m.them.score ? " · " + esc(m.me.score) + "–" + esc(m.them.score) : "") + " · " + esc(m.set.round));
        announce(m.set.id + "@" + m.set.station);
        return;
      }
      var main = sets.filter(function (x) { return x.station === "M"; });
      var s = main.find(function (x) { return x.state === "in_progress"; }) || main[0];
      if (!s) { show("off", OFF); return; }
      show("live", "<b>" + esc(s.team1.name) + " vs " + esc(s.team2.name) + "</b> · " + esc(s.round) +
        (s.team1.score || s.team2.score ? " · " + esc(s.team1.score) + "–" + esc(s.team2.score) : ""));
    } catch (e) {
      if (Date.now() - lastGood > 120000) show("unknown", UNKNOWN);   // a short hiccup keeps what's showing
    }
  }
  // Flash (and buzz, on phones that allow it) once per match, not on every page.
  function announce(key) {
    if (get("my-match-seen") === key) return;
    try { localStorage.setItem("my-match-seen", key); } catch (e) {}
    bar.classList.remove("new"); void bar.offsetWidth; bar.classList.add("new");
    try { if (navigator.vibrate) navigator.vibrate([200, 100, 200]); } catch (e) {}
  }
  window.addEventListener("my-team-change", tick);
  window.addEventListener("storage", function (e) { if (e.key === "my-team") tick(); });
  document.body.classList.add("has-onstream");
  show("unknown", UNKNOWN);
  window.addEventListener("resize", function () { if (!lastGood) tick(); });   // stations page: the bar only exists on phones
  tick();
  setInterval(tick, 20000);
  document.addEventListener("visibilitychange", function () { if (!document.hidden) tick(); });
})();
