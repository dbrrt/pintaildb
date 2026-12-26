const reduce = matchMedia("(prefers-reduced-motion: reduce)");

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

const race = document.querySelector(".race");
const mini = document.querySelector(".race-mini");
if (race && mini) {
  const rows = [...race.children];
  mini.querySelectorAll(".lane").forEach((lane, i) => {
    const row = rows[i];
    if (!row) return;
    lane.querySelector("b").textContent = row.querySelector("dd").textContent;
    const size = row.querySelector(".bar").style.getPropertyValue("--size");
    if (size) lane.querySelector("i").style.setProperty("--w", size);
  });
}

const cells = document.querySelectorAll("[data-animate]");
if (reduce.matches) {
  cells.forEach((cell) => cell.classList.add("in"));
} else {
  const watch = new IntersectionObserver((entries) => {
    for (const entry of entries) {
      if (entry.isIntersecting) {
        entry.target.classList.add("in");
        watch.unobserve(entry.target);
      }
    }
  }, { threshold: 0.35 });
  cells.forEach((cell) => watch.observe(cell));
}
