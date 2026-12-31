/* Vardek knowledge base viewer: sidebar from /api/docs, raw
   markdown from /docs-src/<name>.md rendered with marked, [[wikilinks]]
   resolved in-viewer, naive client-side full-text search (docs are tiny). */
(function () {
  "use strict";

  var navEl = document.getElementById("nav");
  var docEl = document.getElementById("doc");
  var resultsEl = document.getElementById("results");
  var searchEl = document.getElementById("search");

  var docs = [];          // doc names (no .md), may include "Widgets/<name>"
  var bodies = null;      // name -> raw markdown, fetched lazily for search
  var current = null;

  function stripFrontmatter(md) {
    return md.replace(/^---\n[\s\S]*?\n---\n/, "");
  }

  /* [[Name]] / [[Name|label]] → in-viewer link when Name is a known doc. */
  function linkWikis(html) {
    return html.replace(/\[\[([^\]|]+)(?:\|([^\]]+))?\]\]/g, function (m, target, label) {
      var text = label || target;
      var match = docs.find(function (d) {
        return d === target || d.split("/").pop() === target;
      });
      if (!match) return '<span class="wikilink-dead">' + text + "</span>";
      return '<a href="#' + encodeURIComponent(match) + '">' + text + "</a>";
    });
  }

  function show(name) {
    current = name;
    resultsEl.hidden = true;
    docEl.hidden = false;
    searchEl.value = "";
    Array.prototype.forEach.call(navEl.children, function (el) {
      el.classList.toggle("active", el.dataset.doc === name);
    });
    fetch("/docs-src/" + encodeURI(name) + ".md")
      .then(function (r) { if (!r.ok) throw new Error(r.status); return r.text(); })
      .then(function (md) {
        docEl.innerHTML = linkWikis(marked.parse(stripFrontmatter(md)));
        window.scrollTo(0, 0);
      })
      .catch(function (e) { docEl.textContent = "Failed to load " + name + ": " + e; });
  }

  function buildNav() {
    navEl.innerHTML = "";
    var groups = [
      { title: "Guides", match: function (d) { return d.indexOf("Vardek - ") === 0; } },
      { title: "Widgets", match: function (d) { return d.indexOf("Widgets/") === 0; } },
      { title: "Phase history", match: function () { return true; } },
    ];
    var used = {};
    groups.forEach(function (g) {
      var members = docs.filter(function (d) { return !used[d] && g.match(d); });
      if (!members.length) return;
      // Welcome pinned to the top of its group.
      var welcome = members.indexOf("Vardek - Welcome");
      if (welcome > 0) members.unshift(members.splice(welcome, 1)[0]);
      members.forEach(function (d) { used[d] = true; });
      var head = document.createElement("div");
      head.className = "nav-group";
      head.textContent = g.title;
      navEl.appendChild(head);
      members.forEach(function (d) {
        var a = document.createElement("a");
        a.className = "nav-item";
        a.dataset.doc = d;
        a.href = "#" + encodeURIComponent(d);
        a.textContent = d.split("/").pop().replace(/^Vardek( -)? /, "");
        navEl.appendChild(a);
      });
    });
  }

  // ---- search ---------------------------------------------------------------

  function fetchAll() {
    if (bodies) return Promise.resolve(bodies);
    return Promise.all(docs.map(function (d) {
      return fetch("/docs-src/" + encodeURI(d) + ".md")
        .then(function (r) { return r.text(); })
        .then(function (t) { return [d, stripFrontmatter(t)]; });
    })).then(function (pairs) {
      bodies = {};
      pairs.forEach(function (p) { bodies[p[0]] = p[1]; });
      return bodies;
    });
  }

  function escapeHTML(s) {
    return s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
  }

  function runSearch(query) {
    fetchAll().then(function (all) {
      var q = query.toLowerCase();
      resultsEl.innerHTML = "";
      var hits = 0;
      docs.forEach(function (d) {
        var body = all[d];
        var idx = body.toLowerCase().indexOf(q);
        var inTitle = d.toLowerCase().indexOf(q) !== -1;
        if (idx === -1 && !inTitle) return;
        hits++;
        var a = document.createElement("a");
        a.className = "hit";
        a.href = "#" + encodeURIComponent(d);
        var title = document.createElement("div");
        title.className = "hit-title";
        title.textContent = d;
        a.appendChild(title);
        if (idx !== -1) {
          var start = Math.max(0, idx - 60);
          var end = Math.min(body.length, idx + q.length + 60);
          var ctx = document.createElement("div");
          ctx.className = "hit-context";
          ctx.innerHTML = "…" + escapeHTML(body.slice(start, idx)) +
            "<mark>" + escapeHTML(body.slice(idx, idx + q.length)) + "</mark>" +
            escapeHTML(body.slice(idx + q.length, end)) + "…";
          a.appendChild(ctx);
        }
        resultsEl.appendChild(a);
      });
      if (!hits) resultsEl.innerHTML = '<div class="empty">No matches.</div>';
      resultsEl.hidden = false;
      docEl.hidden = true;
    });
  }

  var searchTimer = null;
  searchEl.addEventListener("input", function () {
    if (searchTimer) clearTimeout(searchTimer);
    var q = searchEl.value.trim();
    if (!q) { resultsEl.hidden = true; docEl.hidden = false; return; }
    searchTimer = setTimeout(function () { runSearch(q); }, 150);
  });

  // ---- boot -----------------------------------------------------------------

  function fromHash() {
    var name = decodeURIComponent(location.hash.slice(1));
    if (name && docs.indexOf(name) !== -1) { show(name); return; }
    var home = ["Vardek - Welcome", "Vardek - Overview"].find(function (d) {
      return docs.indexOf(d) !== -1;
    });
    if (docs.length) show(home || docs[0]);
  }

  window.addEventListener("hashchange", fromHash);

  fetch("/api/docs")
    .then(function (r) { return r.json(); })
    .then(function (data) {
      docs = data.docs;
      buildNav();
      fromHash();
    })
    .catch(function (e) { docEl.textContent = "Failed to load doc list: " + e; });
})();
