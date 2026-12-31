  // Apply saved theme before first paint to avoid a flash.
  (function () {
    try {
      var t = localStorage.getItem("vardek-admin-theme");
      if (t) document.documentElement.setAttribute("data-theme", t);
    } catch (e) {}
  })();
