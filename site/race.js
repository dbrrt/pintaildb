// Draws the table of the benchmark as bars that grow at the measured speed, slowed down.
const race = document.getElementById("race");
const plot = race.querySelector(".plot");
const rows = [...race.querySelectorAll("tbody tr")];
const still = matchMedia("(prefers-reduced-motion: reduce)");
const LONGEST = 4000; // ms that the slowest query takes on the screen
let running = [], frame = 0, seen = false, now = {};

const add = (parent, tag, name, text = "") => {
  const el = parent.appendChild(document.createElement(tag));
  el.className = name;
  el.textContent = text;
  return el;
};
const pick = (name) => race.querySelector(`input[name=${name}]:checked`).value;

function draw() {
  const suite = pick("suite"), threads = pick("threads"), table = pick("view") === "table";
  const shown = rows.filter((r) => r.dataset.suite === suite && r.dataset.threads === threads);
  for (const r of rows) r.hidden = !shown.includes(r);
  race.querySelector(".chart").hidden = table;
  race.querySelector(".numbers").hidden = !table;
  race.querySelector(".replay").disabled = table;

  const data = shown.filter((r) => r.dataset.kind === "query").map((r) => {
    const [, us, duck, ratio] = [...r.cells].slice(1).map((c) => c.textContent);
    return { name: r.cells[0].textContent.replace(/^TPC-H (Q\d+)$/, "$1"), us, duck, ratio };
  });
  const longest = Math.max(...data.flatMap((d) => [+d.us, +d.duck]));
  const step = [5, 10, 20, 25, 50, 100, 200].find((s) => longest / s <= (race.clientWidth < 600 ? 3 : 6)) ?? 500;
  const raw = LONGEST / longest;
  const slow = raw < 10 ? Math.round(raw) : Math.round(raw / 5) * 5;
  now = { longest, slow };

  plot.replaceChildren();
  plot.dataset.suite = suite;
  const grid = add(plot, "div", "grid");
  for (let ms = 0; ms <= longest; ms += step) add(grid, "span", "", ms).style.left = `${(ms / longest) * 100}%`;
  for (const d of data) {
    const row = add(plot, "div", "row");
    add(row, "span", "name", d.name);
    const lanes = add(row, "div", "lanes");
    for (const who of ["us", "duck"]) {
      const bar = add(lanes, "i", who);
      bar.style.width = `${(d[who] / longest) * 100}%`;
      bar.dataset.ms = d[who];
    }
    add(row, "span", "factor", `${(1 / parseFloat(d.ratio)).toFixed(1)}×`);
    add(row, "em", "", `pintaildb ${d.us} ms, DuckDB ${d.duck} ms. Ratio ${d.ratio}`);
  }
  const sum = (who) => Math.round(data.reduce((s, d) => s + +d[who], 0));
  race.querySelector(".sum").textContent = `All ${data.length} queries added up: pintaildb ${sum("us")} ms, DuckDB ${sum("duck")} ms.`;
  race.querySelector(".speed").textContent = `Milliseconds, shorter is better. Replayed ${slow} times slower than measured. On the right, how many times faster pintaildb was.`;
  if (seen && !still.matches) play(); else stop();
}

function stop() {
  cancelAnimationFrame(frame);
  for (const a of running) a.cancel();
  running = [];
  race.querySelector(".clock").textContent = `${now.longest.toFixed(1)} ms`;
}

function play() {
  stop();
  running = [...plot.querySelectorAll("i")].map((bar) =>
    bar.animate({ width: ["0%", bar.style.width] }, { duration: bar.dataset.ms * now.slow, fill: "backwards" }));
  const start = performance.now(), clock = race.querySelector(".clock");
  const tick = (t) => {
    const ms = Math.min(Math.max(t - start, 0) / now.slow, now.longest);
    clock.textContent = `${ms.toFixed(1)} ms`;
    if (ms < now.longest) frame = requestAnimationFrame(tick);
  };
  frame = requestAnimationFrame(tick);
}

race.querySelector(".controls").hidden = false;
race.addEventListener("change", draw);
race.querySelector(".replay").addEventListener("click", play);
draw();
new IntersectionObserver((entries, observer) => {
  if (!entries.some((e) => e.isIntersecting)) return;
  observer.disconnect();
  seen = true;
  if (!still.matches && pick("view") === "chart") play();
}, { rootMargin: "0px 0px -35% 0px" }).observe(plot);
