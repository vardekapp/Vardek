// WebSocket channels the Admin page needs for a given visible tab. `config`
// stays subscribed for the whole session (every tab reacts to config
// broadcasts); `sensors` subscribes only while the tab that displays it
// them is visible, so an Admin window parked on the Widgets tab doesn't keep
// the daemon's 1 Hz sensor sweep alive.
(function (root, factory) {
  if (typeof module === "object" && module.exports) module.exports = factory();
  else root.TabChannels = factory();
})(typeof self !== "undefined" ? self : this, function () {
  "use strict";

  function channelsForTab(tab, documentHidden) {
    var channels = ["config"];
    if (documentHidden) return channels;
    if (tab === "status") channels.push("sensors");
    return channels;
  }

  return { channelsForTab: channelsForTab };
});
