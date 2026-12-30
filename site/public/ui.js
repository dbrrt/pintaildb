const reduce = matchMedia("(prefers-reduced-motion: reduce)");
const darkMedia = matchMedia("(prefers-color-scheme: dark)");
const headerEl = document.querySelector(".top");
const menu = document.querySelector(".menu");
const announceEl = document.querySelector("#sr-announce");

function announce(message) {
  if (!announceEl) return;
  announceEl.textContent = "";
  requestAnimationFrame(() => {
    announceEl.textContent = message;
  });
}

if (menu && headerEl) {
  const setOpen = (open) => {
    headerEl.classList.toggle("open", open);
    menu.setAttribute("aria-expanded", open ? "true" : "false");
    menu.setAttribute("aria-label", open ? "Close navigation menu" : "Open navigation menu");
  };
  menu.onclick = () => setOpen(!headerEl.classList.contains("open"));
  headerEl.querySelectorAll("nav a").forEach((link) => {
    link.addEventListener("click", () => setOpen(false));
  });
  addEventListener("keydown", (event) => {
    if (event.key === "Escape" && headerEl.classList.contains("open")) {
      setOpen(false);
      menu.focus();
    }
  });
}

function currentTheme() {
  const set = document.documentElement.dataset.theme;
  if (set === "dark" || set === "light") return set;
  return darkMedia.matches ? "dark" : "light";
}

function syncThemeLabels() {
  const next = currentTheme() === "dark" ? "light" : "dark";
  const label = `Switch to ${next} theme`;
  document.querySelectorAll(".theme-btn").forEach((btn) => {
    btn.setAttribute("aria-label", label);
    btn.setAttribute("title", label);
  });
}

syncThemeLabels();
darkMedia.addEventListener("change", syncThemeLabels);

document.querySelectorAll(".theme-btn").forEach((btn) => {
  btn.onclick = () => {
    const next = currentTheme() === "dark" ? "light" : "dark";
    document.documentElement.dataset.theme = next;
    try { localStorage.setItem("scaupdb.theme", next); } catch {}
    syncThemeLabels();
    announce(`${next[0].toUpperCase()}${next.slice(1)} theme active`);
  };
});

const quickstartLink = document.querySelector("#quickstart-link");

document.querySelectorAll("[role='tablist']").forEach((list) => {
  const tabs = [...list.querySelectorAll("[role='tab']")];
  const container = list.parentElement;
  if (!container) return;
  const panels = [...container.querySelectorAll("[role='tabpanel']")];

  function select(name) {
    tabs.forEach((tab) => {
      const on = tab.dataset.tab === name;
      tab.setAttribute("aria-selected", on ? "true" : "false");
      tab.tabIndex = on ? 0 : -1;
    });
    panels.forEach((panel) => {
      const on = panel.dataset.panel === name;
      panel.hidden = !on;
      if (on && quickstartLink && container.classList.contains("code-box")) {
        const sql = panel.dataset.play;
        if (sql) {
          quickstartLink.href = `play/#${encodeURIComponent(sql)}`;
          quickstartLink.textContent = "Run in playground →";
        } else if (panel.dataset.link) {
          quickstartLink.href = panel.dataset.link;
          quickstartLink.textContent = panel.dataset.label || "Read documentation →";
        }
      }
    });
  }

  tabs.forEach((tab, index) => {
    tab.onclick = () => select(tab.dataset.tab);
    tab.onkeydown = (event) => {
      const step = event.key === "ArrowRight" || event.key === "ArrowDown" ? 1
        : event.key === "ArrowLeft" || event.key === "ArrowUp" ? -1
        : event.key === "Home" ? -index
        : event.key === "End" ? tabs.length - 1 - index
        : null;
      if (step === null) return;
      event.preventDefault();
      const target = tabs[(index + step + tabs.length) % tabs.length];
      select(target.dataset.tab);
      target.focus();
    };
  });
});

document.querySelectorAll("[data-copy-from]").forEach((btn) => {
  btn.onclick = async () => {
    const source = document.querySelector(btn.dataset.copyFrom);
    if (!source || !navigator.clipboard) return;
    try {
      await navigator.clipboard.writeText(source.textContent.trim());
      const prev = btn.textContent;
      btn.textContent = "Copied";
      announce("Copied to clipboard");
      setTimeout(() => { btn.textContent = prev; }, 1400);
    } catch {}
  };
});

const replay = document.querySelector(".replay-btn");
if (replay) {
  replay.hidden = reduce.matches;
  replay.onclick = () => {
    const race = document.querySelector(".race");
    if (!race) return;
    race.classList.add("still");
    void race.offsetWidth;
    race.classList.remove("still");
  };
}
