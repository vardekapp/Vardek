const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const { every, warning } = require("./mac-access.js");

test("the interval is said in the largest whole unit", () => {
  assert.deepEqual([60, 90, 300, 3600, 7200, 86400].map(every),
    ["every minute", "every 90 seconds", "every 5 minutes", "every hour", "every 2 hours", "every 24 hours"]);
});

test("the warning names the widget and every risk", () => {
  const w = warning({ id: "org.example.w", name: "Example", permissions: { helper: { scripts: ["h.js"], every: 300 } } });
  assert.equal(w.title, "Give \u201CExample\u201D access to this Mac?");
  assert.equal(w.danger, true);
  assert.equal(w.body, [
    "ID: org.example.w",
    "",
    "This widget includes a program. Vardek will run it every 5 minutes while the widget is on your dashboard, even when its page is not showing. Vardek does not check or limit what the program does.",
    "",
    "It can:",
    "\u2022 read, change or delete any file you can",
    "\u2022 run other programs",
    "\u2022 send your data over the internet",
    "\u2022 use any macOS permission you have given Vardek",
    "",
    "Allow this only if you trust the author. You accept the risk. You can turn it off at any time, but that does not undo anything it has already done.",
  ].join("\n"));
});

test("Return cancels: the dialog's Cancel button takes the focus", () => {
  const html = fs.readFileSync(__dirname + "/index.html", "utf8");
  assert.match(html, /<button id="dlg-cancel" autofocus>/);
  assert.ok(html.indexOf("/admin/mac-access.js") < html.indexOf("/admin/widgets.js"));
});
