const reduce = matchMedia("(prefers-reduced-motion: reduce)");
const headerEl = document.querySelector(".top");
const menu = document.querySelector(".menu");

if (headerEl) {
  const sync = () => headerEl.classList.toggle("solid", window.scrollY > 18);
  sync();
  addEventListener("scroll", sync, { passive: true });
}

if (menu && headerEl) {
  const close = () => {
    headerEl.classList.remove("open");
    menu.setAttribute("aria-expanded", "false");
    menu.textContent = "Menu";
  };
  menu.onclick = () => {
    const open = headerEl.classList.toggle("open");
    menu.setAttribute("aria-expanded", open ? "true" : "false");
    menu.textContent = open ? "Close" : "Menu";
  };
  headerEl.querySelectorAll("nav a").forEach((link) => link.addEventListener("click", close));
  addEventListener("keydown", (event) => {
    if (event.key === "Escape") close();
  });
}

const button = document.querySelector(".bench button");
if (button) {
  button.hidden = reduce.matches;
  button.onclick = () => {
    const race = document.querySelector(".race");
    race.classList.add("still");
    void race.offsetWidth;
    race.classList.remove("still");
  };
}

const formats = {
  csv: { file: "sales.csv", path: "sales.csv" },
  tsv: { file: "sales.tsv", path: "sales.tsv" },
  parquet: { file: "sales.parquet", path: "sales.parquet" },
  s3: { file: "s3://acme-lake/sales.parquet", path: "s3://acme-lake/sales.parquet" },
  r2: { file: "r2://acme-lake/sales.parquet", path: "r2://acme-lake/sales.parquet" },
};
const formatTabs = [...document.querySelectorAll(".format-tabs [role='tab']")];
const heroFile = document.querySelector("#hero-file");
const heroPath = document.querySelector("#hero-path");
const heroQuery = document.querySelector("#hero-query");

function showFormat(name) {
  const format = formats[name];
  if (!format || !heroFile || !heroPath || !heroQuery) return;
  heroFile.textContent = `scaupdb · ${format.file}`;
  heroPath.textContent = `'${format.path}'`;
  formatTabs.forEach((tab) => {
    const on = tab.dataset.format === name;
    tab.setAttribute("aria-selected", on ? "true" : "false");
    tab.tabIndex = on ? 0 : -1;
    if (on) heroQuery.setAttribute("aria-labelledby", tab.id);
  });
}

formatTabs.forEach((tab, index) => {
  tab.onclick = () => showFormat(tab.dataset.format);
  tab.onkeydown = (event) => {
    const next = event.key === "ArrowRight" || event.key === "ArrowDown" ? 1
      : event.key === "ArrowLeft" || event.key === "ArrowUp" ? -1
      : event.key === "Home" ? -index
      : event.key === "End" ? formatTabs.length - 1 - index
      : 0;
    if (!next && event.key !== "Home" && event.key !== "End") return;
    event.preventDefault();
    const target = formatTabs[(index + next + formatTabs.length) % formatTabs.length];
    showFormat(target.dataset.format);
    target.focus();
  };
});

const cards = document.querySelectorAll("[data-animate]");
if (reduce.matches) {
  cards.forEach((card) => card.classList.add("in"));
} else {
  const watch = new IntersectionObserver((entries) => {
    for (const entry of entries) {
      if (entry.isIntersecting) {
        entry.target.classList.add("in");
        watch.unobserve(entry.target);
      }
    }
  }, { threshold: 0.35 });
  cards.forEach((card) => watch.observe(card));
}
