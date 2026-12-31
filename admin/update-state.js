(function (root, factory) {
  if (typeof module === "object" && module.exports) module.exports = factory();
  else root.UpdateState = factory();
})(typeof self !== "undefined" ? self : this, function () {
  "use strict";
  function classify(result) {
    if (!result || typeof result.currentVersion !== "string") return "failed";
    if (result.state === "upToDate") return "upToDate";
    if (result.state === "updateAvailable" && typeof result.latestVersion === "string" &&
        typeof result.releaseURL === "string" && result.releaseURL.length <= 2048 &&
        /^https:\/\/github\.com\/vardekapp\/Vardek\/releases\/(latest|tag\/[A-Za-z0-9._-]+)$/.test(result.releaseURL) &&
        !/[^\x21-\x7e]/.test(result.releaseURL)) return "updateAvailable";
    return "failed";
  }
  return { classify: classify };
});
