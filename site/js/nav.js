// Mobile menu: the hamburger opens the header nav as a drop-down panel.
// Closes on a link tap, Escape, a tap outside, or when the window grows back to desktop width.
(() => {
  const top = document.querySelector(".top");
  const btn = top?.querySelector(".menu-btn");
  const nav = top?.querySelector("nav");
  if (!btn || !nav) return;

  // App page on a phone: the hamburger opens the category drawer (the slim bar on desktop) instead of the site nav
  const side = document.querySelector(".is-app #appSide");
  if (side) {
    const scrim = document.querySelector(".drawer-scrim");
    const small = matchMedia("(max-width: 960px)");
    // the drawer sits just below the header, so the hamburger stays visible as its close button. Phone browsers move
    // the header after opening (address bar showing/hiding, the stats bar scrolling back in): follow it while open.
    const place = () => document.documentElement.style.setProperty("--drawer-top", `${Math.max(0, Math.round(top.getBoundingClientRect().bottom))}px`);
    let raf = 0;
    const follow = () => { place(); raf = document.body.classList.contains("drawer-open") ? requestAnimationFrame(follow) : 0; };
    const setD = (open) => {
      if (open) { place(); side.scrollTop = 0; }
      document.documentElement.classList.toggle("drawer-lock", open);   // stops the page scrolling under the drawer
      document.body.classList.toggle("drawer-open", open);
      if (open && !raf) raf = requestAnimationFrame(follow);
      if (scrim) scrim.hidden = !open;
      btn.setAttribute("aria-expanded", String(open));
      btn.setAttribute("aria-label", open ? "Close menu" : "Open menu");
    };
    btn.setAttribute("aria-controls", "appSide");
    btn.addEventListener("click", (e) => { if (!small.matches) return; e.stopImmediatePropagation(); setD(!document.body.classList.contains("drawer-open")); }, true);
    side.addEventListener("click", (e) => { if (e.target.closest("a")) setD(false); });
    scrim?.addEventListener("click", () => setD(false));
    side.querySelector(".side-close")?.addEventListener("click", () => { setD(false); btn.focus(); });
    document.addEventListener("keydown", (e) => { if (e.key === "Escape" && document.body.classList.contains("drawer-open")) { setD(false); btn.focus(); } });
    small.addEventListener("change", (m) => { if (!m.matches) setD(false); });
  }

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

// height of the sticky header, so sticky elements below it (app tabs) sit right under it
(() => { const t = document.querySelector(".top"); if (!t) return;
  const set = () => document.documentElement.style.setProperty("--hdr-h", `${t.offsetHeight}px`);
  set(); addEventListener("resize", set); new ResizeObserver(set).observe(t); })();
