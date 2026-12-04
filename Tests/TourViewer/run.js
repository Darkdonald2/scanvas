// Checks App/Resources/TourViewer.html in Chromium (Playwright), from file:// and from a local web server, and a
// two-floor tour (plan B4: mini-map one floor at a time, floor buttons, stairs, UP / DOWN arrows).
//   node Tests/TourViewer/run.js [screenshot folder]
// It makes three synthetic panoramas with coloured direction blocks (N red at session heading 0, E green at 90°,
// S blue at 180°, W yellow at -90°; each stop its own background colour), writes an export folder the way
// Scanvas does (index.html with the tour JSON put in place of the marker, stops/NN.jpg), then drives the page.
// Exit code 1 when any check fails. Needs Node, Playwright with Chromium, and python3 (for the web server).
"use strict";
const fs = require("fs"), path = require("path"), os = require("os"), { spawn } = require("child_process");
const { chromium } = require("playwright");

const ROOT = path.resolve(__dirname, "../..");
const TEMPLATE = path.join(ROOT, "App/Resources/TourViewer.html");
const MARKER = "/*TOUR_DATA*/null";
const SHOTS = process.argv[2] || null;
const W = 1000, H = 600;

const MARKS = { N: [230, 30, 30], E: [30, 200, 30], S: [40, 80, 240], W: [240, 220, 20] };
const BACK = [[110, 70, 30], [20, 90, 100], [100, 30, 90]];
const CLASSES = Object.assign({}, MARKS, { bg0: BACK[0], bg1: BACK[1], bg2: BACK[2] });

// An L-shaped walk: stop 0 → 1 straight ahead (-z), then 1 → 2 to the right (+x).
const ROT = [0, Math.PI / 2, 3 * Math.PI / 4];
const tour = {
  name: "Test tour </script> & \"quotes\"",
  eyeHeight: 1.45,
  stops: [
    { id: 0, image: "stops/00.jpg", position: [0, 0, 0], rotation: ROT[0], links: [1] },
    { id: 1, image: "stops/01.jpg", position: [0, 0, -4], rotation: ROT[1], links: [0, 2] },
    { id: 2, image: "stops/02.jpg", position: [4, 0.05, -4], rotation: ROT[2], links: [1] },
  ],
  paths: [[[0, 0], [0.2, -1], [0.1, -2], [0, -3], [0, -4]], [[0, -4], [1, -4.2], [2, -4.1], [3, -4], [4, -4]]],
  pathFloors: [[0, 0], [0, 0]],
};
tour.stops.forEach((s) => { s.floor = 0; });

// Two floors 3 m apart, the way TourWebExport writes them: stops 0, 1 downstairs, 2, 3 upstairs (ids 0, 1, 4, 5,
// as after a deleted stop). Walked 0 → 1, up the stairs 1 → 2 (the leg joins the floors), then 2 → 3.
const tour2 = {
  name: "Two floors",
  eyeHeight: 1.45,
  stops: [
    { id: 0, image: "stops/00.jpg", position: [0, 1.4, 0], rotation: 0, links: [1], floor: 0 },
    { id: 1, image: "stops/01.jpg", position: [0, 1.4, -4], rotation: 0, links: [0, 2], floor: 0 },
    { id: 4, image: "stops/04.jpg", position: [4, 4.4, -4], rotation: 0, links: [1, 3], floor: 1 },
    { id: 5, image: "stops/05.jpg", position: [4, 4.4, 0], rotation: 0, links: [2], floor: 1 },
  ],
  paths: [[[0, 0], [0, -2], [0, -4]], [[0, -4], [2, -4.6], [4, -4]], [[4, -4], [4.2, -2], [4, 0]]],
  pathFloors: [[0, 0], [0, 1], [1, 1]],
};

let failures = 0;
function check(ok, what, detail) {
  console.log((ok ? "  ok   " : "  FAIL ") + what + (detail ? "  (" + detail + ")" : ""));
  if (!ok) failures++;
}

// Draws one equirectangular test panorama in the browser and returns JPEG bytes.
async function makePanorama(page, k, label) {
  const url = await page.evaluate(({ k, MARKS, BACK, label }) => {
    const w = 2048, h = 1024, c = document.createElement("canvas");
    c.width = w; c.height = h;
    const g = c.getContext("2d");
    g.fillStyle = `rgb(${BACK[k]})`; g.fillRect(0, 0, w, h);
    const x = (deg) => (deg / 360 + 0.5) * w, y = (lat) => (0.5 - lat / 180) * h;
    g.strokeStyle = "rgba(255,255,255,.25)"; g.lineWidth = 2;
    for (let d = -180; d <= 180; d += 30) { g.beginPath(); g.moveTo(x(d), 0); g.lineTo(x(d), h); g.stroke(); }
    const blocks = { N: [0], E: [90], S: [180, -180], W: [-90] };
    for (const name in blocks) for (const d of blocks[name]) {
      g.fillStyle = `rgb(${MARKS[name]})`;
      g.fillRect(x(d - 12), y(26), x(d + 12) - x(d - 12), y(-14) - y(26));
      g.fillStyle = "#000"; g.font = "bold 70px sans-serif"; g.textAlign = "center";
      g.fillText(name, x(d), y(9));
    }
    g.fillStyle = "#fff"; g.font = "bold 60px sans-serif"; g.textAlign = "center";
    g.fillText(label, x(-135), y(5));
    g.fillStyle = "#fff"; g.fillRect(0, y(0) - 2, w, 4);          // horizon
    return c.toDataURL("image/jpeg", 0.9);
  }, { k: k % 3, MARKS, BACK, label: label || "STOP " + (k + 1) });
  return Buffer.from(url.split(",")[1], "base64");
}

// The export folder, the same way Scanvas writes it (TourWebExport.swift): Foundation's JSONEncoder escapes "/"
// as "\/", so "</script>" in a name cannot end the script.
function writeExport(dir, images, data) {
  data = data || tour;
  fs.rmSync(dir, { recursive: true, force: true });
  fs.mkdirSync(path.join(dir, "stops"), { recursive: true });
  images.forEach((b, k) => fs.writeFileSync(path.join(dir, data.stops[k].image), b));
  const json = JSON.stringify(data).replace(/\//g, "\\/");
  const html = fs.readFileSync(TEMPLATE, "utf8");
  if (html.split(MARKER).length !== 2) throw new Error("the template must contain the marker exactly once");
  fs.writeFileSync(path.join(dir, "index.html"), html.replace(MARKER, () => json));
  fs.writeFileSync(path.join(dir, "tour.json"), json);
}

// Colour classes in a screen rectangle of a screenshot (decoded in a separate blank page).
async function classify(helper, png, rect) {
  return helper.evaluate(async ({ b64, rect, CLASSES }) => {
    const img = new Image();
    img.src = "data:image/png;base64," + b64;
    await img.decode();
    const c = document.createElement("canvas"); c.width = img.width; c.height = img.height;
    const g = c.getContext("2d"); g.drawImage(img, 0, 0);
    const d = g.getImageData(rect[0], rect[1], rect[2], rect[3]).data, counts = { dark: 0, other: 0 };
    for (let i = 0; i < d.length; i += 4) {
      const r = d[i], gg = d[i + 1], b = d[i + 2];
      if (r + gg + b < 45) { counts.dark++; continue; }
      let best = "other", bestD = 70 * 70;
      for (const k in CLASSES) {
        const q = CLASSES[k], e = (r - q[0]) ** 2 + (gg - q[1]) ** 2 + (b - q[2]) ** 2;
        if (e < bestD) { bestD = e; best = k; }
      }
      counts[best] = (counts[best] || 0) + 1;
    }
    counts.total = d.length / 4;
    return counts;
  }, { b64: png.toString("base64"), rect, CLASSES });
}
function dominant(counts) {
  let best = null;
  for (const k in counts) if (k !== "total" && (!best || counts[k] > counts[best])) best = k;
  return best;
}

const centre = [W / 2 - 30, H / 2 - 30, 60, 60];
const st = (page) => page.evaluate(() => Object.assign({}, window.tourViewer));
const deg = (r) => (r * 180 / Math.PI).toFixed(1);
const arrowBox = (page, to) => page.evaluate((to) => {
  const g = document.querySelector(`.arrow[data-to="${to}"]`);
  if (!g || g.style.display === "none") return null;
  const r = g.querySelector(".hit").getBoundingClientRect();
  return { x: r.x + r.width / 2, y: r.y + r.height / 2, w: r.width };
}, to);
async function settle(page) {
  await page.waitForFunction(() => window.tourViewer && window.tourViewer.mix >= 1 && window.tourViewer.cur >= 0);
  await page.waitForTimeout(150);
}
async function drag(page, x0, x1) {
  await page.mouse.move(x0, H / 2);
  await page.mouse.down();
  await page.mouse.move(x1, H / 2, { steps: 24 });
  await page.waitForTimeout(150);          // stand still before letting go, so no flick
  await page.mouse.up();
  await page.waitForTimeout(100);
}
// The screen box of the app's arrow (a 0.8 m square on the floor, eye height below, `near` metres toward a stop at
// tour heading `toward`), seen looking along heading `look` with pitch 0. Written independently of the page:
// camera right = (cos look, 0, sin look), forward = (sin look, 0, -cos look), up = +y; vertical fov.
function expectedArrowBox(look, toward, near, eye, fovDeg) {
  const F = (H / 2) / Math.tan(fovDeg * Math.PI / 360), xs = [], ys = [];
  const cx = Math.sin(toward) * near, cz = -Math.cos(toward) * near;
  for (const [r, f] of [[-0.4, -0.4], [0.4, -0.4], [0.4, 0.4], [-0.4, 0.4]]) {
    const x = cx + r * Math.cos(toward) + f * Math.sin(toward), z = cz + r * Math.sin(toward) - f * Math.cos(toward);
    const right = x * Math.cos(look) + z * Math.sin(look), depth = x * Math.sin(look) - z * Math.cos(look);
    xs.push(W / 2 + right / depth * F); ys.push(H / 2 + eye / depth * F);
  }
  const x0 = Math.min(...xs), x1 = Math.max(...xs), y0 = Math.min(...ys), y1 = Math.max(...ys);
  return { x: (x0 + x1) / 2, y: (y0 + y1) / 2, w: x1 - x0 };
}
const near = (a, e) => a && Math.abs(a.x - e.x) < 3 && Math.abs(a.y - e.y) < 3 && Math.abs(a.w - e.w) < 3;
const fmt = (a, e) => a ? `box ${a.x.toFixed(0)},${a.y.toFixed(0)} w ${a.w.toFixed(0)}; expected ${e.x.toFixed(0)},${e.y.toFixed(0)} w ${e.w.toFixed(0)}` : "hidden";

async function scenario(browser, helper, url, label, shots) {
  console.log(`\n${label}: ${url}`);
  const page = await browser.newPage({ viewport: { width: W, height: H } });
  const errors = [], requests = [];
  page.on("pageerror", (e) => errors.push(e.message));
  page.on("request", (r) => requests.push(r.url()));
  await page.goto(url);
  await settle(page);
  let s = await st(page);
  console.log(`  renderer: ${s.renderer}` + (s.fallback ? ` (WebGL refused: ${s.fallback})` : ""));
  check(await page.title() === tour.name, "page title is the tour name (escaped JSON survived)", await page.title());

  // 1, 2: stop 1 renders, its middle (heading 0, rotation 0) shows N.
  let png = await page.screenshot();
  if (shots) fs.writeFileSync(path.join(shots, `${label}-1-stop1.png`), png);
  let all = await classify(helper, png, [0, 0, W, H]);
  check(all.dark / all.total < 0.2 && all.bg0 / all.total > 0.3, "stop 1 renders (not blank, its own background)", `bg0 ${(all.bg0 / all.total * 100).toFixed(0)}%, dark ${(all.dark / all.total * 100).toFixed(0)}%`);
  let c = await classify(helper, png, centre);
  check(dominant(c) === "N", "stop 1 (rotation 0) faces N at heading 0", JSON.stringify(c));
  check(/Stop 1 of 3/.test(await page.textContent("#count")), "counter shows Stop 1 of 3");
  let a = await arrowBox(page, 1);
  let ex = expectedArrowBox(0, 0, 2.6, 1.45, 75);
  check(near(a, ex) && a.y > H / 2, "arrow to stop 2 straight ahead on the floor, where the app puts it", fmt(a, ex));

  // 3: dragging left by 720 px (= 90° at fov 75 on a 600 px high view) turns right: E in the middle.
  await drag(page, 900, 180);
  s = await st(page);
  png = await page.screenshot();
  c = await classify(helper, png, centre);
  check(Math.abs(deg(s.h) - 90) < 1.5, "drag left turns right by 90°", `heading ${deg(s.h)}°`);
  check(dominant(c) === "E", "after turning right, E is in the middle", JSON.stringify(c));
  check(!(await arrowBox(page, 1)), "the arrow ahead has left the view (now 90° to the left)");
  await drag(page, 180, 900);
  s = await st(page);
  check(Math.abs(deg(s.h)) < 1.5, "dragging back returns to heading 0", `heading ${deg(s.h)}°`);

  // 4: click the arrow → stop 2 (rotation 90°): the middle shows session heading 90°, E.
  await page.click('.arrow[data-to="1"] .hit');
  await page.waitForFunction(() => window.tourViewer.cur === 1);
  await settle(page);
  png = await page.screenshot();
  c = await classify(helper, png, centre);
  all = await classify(helper, png, [0, 0, W, H]);
  check(/Stop 2 of 3/.test(await page.textContent("#count")), "clicking the arrow moves to stop 2");
  check(all.bg1 / all.total > 0.3, "stop 2's panorama is showing", `bg1 ${(all.bg1 / all.total * 100).toFixed(0)}%`);
  check(dominant(c) === "E", "stop 2 (rotation +90°) shows E at heading 0", JSON.stringify(c));
  check(!(await arrowBox(page, 0)) && !(await arrowBox(page, 2)), "no arrows in view at heading 0 (links are behind and 90° right)");

  // Turn right 45° (drag left 360 px): the arrow to stop 3 (heading 90°) appears on the right.
  await drag(page, 700, 340);
  a = await arrowBox(page, 2);
  ex = expectedArrowBox(Math.PI / 4, Math.PI / 2, 2.6, 1.45, 75);
  check(near(a, ex) && a.x > W / 2 + 200, "arrow to stop 3 is on the right, where the app puts it", fmt(a, ex));
  check(!(await arrowBox(page, 0)), "arrow back to stop 1 (behind) is hidden");
  png = await page.screenshot();
  if (shots) fs.writeFileSync(path.join(shots, `${label}-2-stop2-arrow-right.png`), png);
  await page.click('.arrow[data-to="2"] .hit');
  await page.waitForFunction(() => window.tourViewer.cur === 2);
  await settle(page);
  png = await page.screenshot();
  if (shots) fs.writeFileSync(path.join(shots, `${label}-3-stop3.png`), png);
  c = await classify(helper, png, centre);
  s = await st(page);
  check(dominant(c) === "S", "stop 3 (rotation 135°) at heading 45° shows S", `heading ${deg(s.h)}°, ${JSON.stringify(c)}`);

  // 5: the mini-map has 3 dots; clicking the first jumps to stop 1.
  check(await page.locator("#map .dot").count() === 3, "mini-map shows 3 dots");
  check(await page.locator("#map .path").count() === 2, "mini-map shows the 2 walked paths");
  check(!(await page.isVisible("#floors")) && await page.locator("#map .faint, #map .faint-path, #map .stairs").count() === 0,
    "one floor: no floor buttons, nothing faint, no stairs marks");
  check(await page.locator(".stairs-label").count() === 0, "one floor: no UP / DOWN on the arrows");
  const fill = await page.getAttribute('#map .dot[data-i="2"]', "fill");
  check(fill === "#ffd60a", "the current stop is highlighted on the map", fill);
  await page.click('#map .dot[data-i="0"]');
  await page.waitForFunction(() => window.tourViewer.cur === 0);
  await settle(page);
  png = await page.screenshot();
  all = await classify(helper, png, [0, 0, W, H]);
  check(all.bg0 / all.total > 0.3, "map click jumped to stop 1", `bg0 ${(all.bg0 / all.total * 100).toFixed(0)}%`);
  if (shots) fs.writeFileSync(path.join(shots, `${label}-4-map-jump.png`), png);

  // Keyboard: Enter walks to the linked stop nearest the view (stop 2 lies 45° left of heading 45°).
  await page.keyboard.press("Enter");
  await page.waitForFunction(() => window.tourViewer.cur === 1);
  await settle(page);
  check(true, "Enter steps to the linked stop nearest the view direction");
  const h0 = (await st(page)).h;
  await page.keyboard.down("ArrowRight"); await page.waitForTimeout(400); await page.keyboard.up("ArrowRight");
  const h1 = (await st(page)).h;
  check(h1 > h0 + 0.2, "Right arrow key turns right", `${deg(h0)}° → ${deg(h1)}°`);
  await page.mouse.move(W / 2, H / 2);
  await page.mouse.wheel(0, 3000); await page.waitForTimeout(100);
  check((await st(page)).fov === 100, "wheel zooms out to the 100° limit");
  await page.mouse.wheel(0, -3000); await page.waitForTimeout(100);
  check((await st(page)).fov === 30, "wheel zooms in to the 30° limit");

  const outside = requests.filter((u) => !u.startsWith(url.replace(/[^/]*$/, "")) && !u.startsWith("data:"));
  check(outside.length === 0, "no requests outside the export folder", outside.join(" "));
  check(errors.length === 0, "no script errors", errors.join(" | "));
  await page.close();
  return s.renderer;
}

// Plan B4: a tour on two floors.
async function floorsScenario(browser, helper, url, shots) {
  console.log(`\ntwo floors: ${url}`);
  const page = await browser.newPage({ viewport: { width: W, height: H } });
  const errors = [];
  page.on("pageerror", (e) => errors.push(e.message));
  await page.goto(url);
  await settle(page);
  const dotIs = () => page.$$eval("#map .dot", (l) => l.map((d) => +d.getAttribute("data-i")).sort());
  const faintIs = () => page.$$eval("#map .faint", (l) => l.map((d) => +d.getAttribute("data-i")).sort());
  const onButton = () => page.$$eval("#floors button.on", (l) => l.map((b) => b.textContent));
  const label = (to) => page.evaluate((to) => {
    const t = document.querySelector(`.arrow[data-to="${to}"] .stairs-label`);
    return t ? t.textContent : null;
  }, to);

  check(await page.isVisible("#floors") && await page.locator("#floors button").count() === 2, "two floors: buttons Floor 1 and Floor 2 show");
  check(JSON.stringify(await onButton()) === '["Floor 1"]', "starting downstairs: Floor 1 is on", JSON.stringify(await onButton()));
  check(JSON.stringify(await dotIs()) === "[0,1]" && JSON.stringify(await faintIs()) === "[2,3]",
    "the map shows the downstairs stops; upstairs ones are faint", `${JSON.stringify(await dotIs())} / ${JSON.stringify(await faintIs())}`);
  check(await page.locator("#map .path").count() === 2 && await page.locator("#map .faint-path").count() === 1,
    "downstairs path and the stairs are drawn; the upstairs path is faint");
  // The stairs mark sits at the stairs leg's upstairs end, where stop 3 is.
  const markAt = async () => page.$$eval("#map .stairs", (l) => l.map((g) => g.getAttribute("transform")));
  const dotAt = (i) => page.$eval(`#map [data-i="${i}"]`, (d) => `translate(${d.getAttribute("cx")},${d.getAttribute("cy")})`);
  let marks = await markAt();
  check(marks.length === 1 && marks[0] === await dotAt(2), "one stairs mark, at the far (upstairs) end of the stairs", JSON.stringify(marks));
  check(await page.$eval("#map .dot[data-i='0']", (d) => d.getAttribute("fill")) === "#ffd60a", "stop 1 is the current one on the map");

  // Stop 2: its arrow to stop 3 (upstairs) says UP, the one back to stop 1 says nothing.
  await page.click('#map .dot[data-i="1"]');
  await page.waitForFunction(() => window.tourViewer.cur === 1);
  await settle(page);
  check(await label(2) === "UP" && await label(0) === null, "at stop 2, the arrow to the upstairs stop says UP", `${await label(2)} / ${await label(0)}`);
  await drag(page, 900, 180);                                   // turn right 90°: stop 3 lies to the right (+x)
  const box = await arrowBox(page, 2);
  check(!!box && box.y > H / 2 && box.y < H && Math.abs(box.x - W / 2) < 3, "the UP arrow is on the floor ahead after turning toward it", box ? `${box.x.toFixed(0)},${box.y.toFixed(0)}` : "hidden");
  const wordVisible = await page.evaluate(() => {
    const t = document.querySelector('.arrow[data-to="2"] .stairs-label');
    if (!t) return false;
    const r = t.getBoundingClientRect();
    return r.width > 10 && r.height > 5 && r.x > 0 && r.x + r.width < innerWidth;
  });
  check(wordVisible, "the word UP is drawn on the arrow");
  let png = await page.screenshot();
  if (shots) fs.writeFileSync(path.join(shots, "floors-1-stop2-up-arrow.png"), png);

  // Up the stairs: the map switches to Floor 2 on its own.
  await page.click('.arrow[data-to="2"] .hit');
  await page.waitForFunction(() => window.tourViewer.cur === 2);
  await settle(page);
  check(JSON.stringify(await onButton()) === '["Floor 2"]', "after walking up, Floor 2 is on", JSON.stringify(await onButton()));
  check(JSON.stringify(await dotIs()) === "[2,3]" && JSON.stringify(await faintIs()) === "[0,1]", "the map now shows the upstairs stops",
    `${JSON.stringify(await dotIs())} / ${JSON.stringify(await faintIs())}`);
  marks = await markAt();
  check(marks.length === 1 && marks[0] === await dotAt(1), "upstairs, the stairs mark is at the stairs' downstairs end (stop 2)", JSON.stringify(marks));
  check(await label(1) === "DOWN" && await label(3) === null, "at stop 3, the arrow back down says DOWN", `${await label(1)} / ${await label(3)}`);
  check(await page.$eval("#map path", (w) => w.getAttribute("d")) !== "", "the view wedge shows at the current stop");
  png = await page.screenshot();
  if (shots) fs.writeFileSync(path.join(shots, "floors-2-upstairs.png"), png);

  // Look at Floor 1 while standing upstairs, then jump there from the map.
  await page.click('#floors button[data-floor="0"]');
  check(JSON.stringify(await dotIs()) === "[0,1]" && (await st(page)).cur === 2, "Floor 1 button shows downstairs without moving");
  check(await page.$eval("#map path", (w) => w.getAttribute("d")) === "", "no view wedge while the current stop's floor is not shown");
  png = await page.screenshot();
  if (shots) fs.writeFileSync(path.join(shots, "floors-3-looking-at-floor1.png"), png);
  await page.click('#map .dot[data-i="0"]');
  await page.waitForFunction(() => window.tourViewer.cur === 0);
  await settle(page);
  check(JSON.stringify(await onButton()) === '["Floor 1"]' && (await st(page)).floor === 0, "map click jumps to stop 1, downstairs");
  check(await page.locator("#map .faint").count() === 2, "faint stops are not clickable dots");
  check(errors.length === 0, "no script errors", errors.join(" | "));
  await page.close();
}

(async () => {
  const work = fs.mkdtempSync(path.join(os.tmpdir(), "tourviewer-"));
  const dir = path.join(work, "Test tour");
  if (SHOTS) fs.mkdirSync(SHOTS, { recursive: true });
  const browser = await chromium.launch();
  const helper = await browser.newPage();
  const images = [];
  for (let k = 0; k < 3; k++) images.push(await makePanorama(helper, k));
  writeExport(dir, images);
  console.log("export folder: " + dir);

  const fileRenderer = await scenario(browser, helper, "file://" + encodeURI(path.join(dir, "index.html")), "file", SHOTS);

  const dir2 = path.join(work, "Two floors");
  const images2 = [];
  for (let k = 0; k < 4; k++) images2.push(await makePanorama(helper, k, (k < 2 ? "DOWN " : "UP ") + (k + 1)));
  writeExport(dir2, images2, tour2);
  await floorsScenario(browser, helper, "file://" + encodeURI(path.join(dir2, "index.html")), SHOTS);
  const port = 8700 + Math.floor(Math.random() * 200);
  const server = spawn("python3", ["-m", "http.server", String(port), "--bind", "127.0.0.1"], { cwd: work, stdio: "ignore" });
  try {
    for (let i = 0; i < 50; i++) {
      try { const r = await fetch(`http://127.0.0.1:${port}/`); if (r.ok) break; } catch (e) { /* not up yet */ }
      await new Promise((r) => setTimeout(r, 100));
    }
    const base = `http://127.0.0.1:${port}/${encodeURIComponent("Test tour")}/index.html`;
    const httpRenderer = await scenario(browser, helper, base, "http", SHOTS);
    // The 2D fallback over http too, forced, so both renderers are checked whatever the browser picks.
    await scenario(browser, helper, base + "#canvas2d", "http-canvas2d", null);
    console.log(`\nrenderers: file:// → ${fileRenderer}, http → ${httpRenderer}`);
  } finally {
    server.kill();
  }
  await browser.close();
  console.log(failures ? `\n${failures} check(s) failed` : "\nall checks passed");
  process.exit(failures ? 1 : 0);
})().catch((e) => { console.error(e); process.exit(1); });
