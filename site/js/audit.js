// /audit: show only the findings with one status
(() => {
  const box = document.querySelector(".au-f"), items = [...document.querySelectorAll(".au-list li")];
  if (!box) return;
  box.hidden = false;
  box.addEventListener("click", (e) => {
    const b = e.target.closest("button");
    if (!b) return;
    box.querySelectorAll("button").forEach((x) => x.setAttribute("aria-pressed", String(x === b)));
    items.forEach((li) => { li.hidden = !!b.dataset.f && li.dataset.k !== b.dataset.f; });
  });
})();
