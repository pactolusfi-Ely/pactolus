// Mobile menu: the hamburger opens the header nav as a drop-down panel.
// Closes on a link tap, Escape, a tap outside, or when the window grows back to desktop width.
(() => {
  const top = document.querySelector(".top");
  const btn = top?.querySelector(".menu-btn");
  const nav = top?.querySelector("nav");
  if (!btn || !nav) return;

  const set = (open) => {
    top.classList.toggle("menu-open", open);
    btn.setAttribute("aria-expanded", String(open));
    btn.setAttribute("aria-label", open ? "Close menu" : "Open menu");
  };

  btn.addEventListener("click", () => set(!top.classList.contains("menu-open")));
  nav.addEventListener("click", (e) => { if (e.target.closest("a")) set(false); });
  document.addEventListener("keydown", (e) => {
    if (e.key === "Escape" && top.classList.contains("menu-open")) { set(false); btn.focus(); }
  });
  document.addEventListener("click", (e) => { if (!top.contains(e.target)) set(false); });
  matchMedia("(min-width: 901px)").addEventListener("change", (m) => { if (m.matches) set(false); });
})();
