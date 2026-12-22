// Pages that moved into the app: old links (posts, bookmarks) keep working.
//   data-hash="keep"  carries the view in the hash along (/vaults#mine -> /app#mine)
//   data-hash="pool"  the Depth page became the pool page (/depth#0xabc... -> /pool?id=0xabc...)
(() => {
  const h = location.hash, how = document.currentScript.dataset.hash;
  location.replace(how === "pool" && h.startsWith("#0x") ? "/pool?id=" + encodeURIComponent(h.slice(1)) : "/app" + (how === "keep" ? h : ""));
})();
