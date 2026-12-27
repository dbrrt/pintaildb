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
  };
  menu.onclick = () => {
    const open = headerEl.classList.toggle("open");
    menu.setAttribute("aria-expanded", open ? "true" : "false");
  };
  headerEl.querySelectorAll("nav a").forEach((link) => link.addEventListener("click", close));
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
