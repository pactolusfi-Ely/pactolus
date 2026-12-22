// Old links to sections of the home page that became pages of their own.
(function go() {
  const t = { "#agora": "/pools", "#vaults": "/app" }[location.hash];
  if (t) location.replace(t);
  addEventListener("hashchange", go, { once: true });
})();
