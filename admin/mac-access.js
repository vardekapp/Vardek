// The words the user agrees to before a widget's helper may run (docs/adr/0006). Kept apart from
// widgets.js so that a test pins them.
(function (root, factory) {
  if (typeof module === "object" && module.exports) module.exports = factory();
  else root.MacAccess = factory();
})(typeof self !== "undefined" ? self : this, function () {
  "use strict";

  function every(seconds) {
    var units = [[3600, "hour"], [60, "minute"], [1, "second"]];
    var unit = units.find(function (u) { return seconds % u[0] === 0; });
    var count = seconds / unit[0];
    return count === 1 ? "every " + unit[1] : "every " + count + " " + unit[1] + "s";
  }

  function warning(widget) {
    return {
      title: "Give \u201C" + widget.name + "\u201D access to this Mac?",
      body: "ID: " + widget.id +
        "\n\nThis widget includes a program. Vardek will run it " + every(widget.permissions.helper.every) +
        " while the widget is on your dashboard, even when its page is not showing. " +
        "Vardek does not check or limit what the program does." +
        "\n\nIt can:" +
        "\n• read, change or delete any file you can" +
        "\n• run other programs" +
        "\n• send your data over the internet" +
        "\n• use any macOS permission you have given Vardek" +
        "\n\nAllow this only if you trust the author. You accept the risk. You can turn it off at any time, " +
        "but that does not undo anything it has already done.",
      confirmLabel: "Allow Mac access",
      danger: true,
    };
  }

  return { every: every, warning: warning };
});
