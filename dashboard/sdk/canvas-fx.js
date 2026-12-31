// Vardek canvas effects helper — served at /sdk/canvas-fx.js as a classic
// script (window.vardekFx global, no ES module) so plain-script widgets
// (clock/gauge/macro-pad-style, no `import`) can use it as easily as
// xemd-module widgets. Deliberately small — add primitives only when a
// second widget needs the same thing verbatim, not speculatively.
(function () {
  "use strict";

  // rAF loop that self-pauses on the "pageVisibility" event posted by
  // runtime.js (parent) and clamps dt on resume, so a widget that was
  // display:none for minutes doesn't see a giant dt jump on its first frame
  // back — it sees one clamped frame instead of a jump-cut/explosion.
  function loop(drawFn) {
    var raf = null;
    var lastTs = null;
    var visible = true; // assume visible until told otherwise (handshake races)

    function frame(ts) {
      if (lastTs == null) lastTs = ts;
      var dt = Math.min(ts - lastTs, 1000 / 30); // clamp to one 30fps-equivalent step
      lastTs = ts;
      drawFn(dt);
      raf = requestAnimationFrame(frame);
    }

    function start() {
      if (raf != null) return;
      lastTs = null; // treat the next frame as the first — avoids a dt jump
      raf = requestAnimationFrame(frame);
    }

    function stop() {
      if (raf != null) cancelAnimationFrame(raf);
      raf = null;
    }

    window.addEventListener("message", function (event) {
      if (event.source !== window.parent) return; // parent-only: block sibling spoof
      var msg = event.data;
      if (!msg || msg.type !== "xemd:event" || msg.name !== "pageVisibility") return;
      visible = !!(msg.data && msg.data.visible);
      if (visible) start(); else stop();
    });

    if (visible) start();
    return { stop: stop };
  }

  function easeOutCubic(t) {
    var p = t - 1;
    return p * p * p + 1;
  }

  // Two-pass stroke: wide blurred low-opacity pass + crisp pass, the
  // Canvas2D shadowBlur equivalent of the SVG feGaussianBlur glow already
  // used by several widgets (lincoin-miner, unifi).
  function glowStroke(ctx, pathFn, opts) {
    var color = (opts && opts.color) || "#7aa2f7";
    var width = (opts && opts.width) || 4;
    var blur = (opts && opts.blur) || 16;

    ctx.save();
    ctx.lineCap = "round";
    ctx.lineJoin = "round";

    ctx.shadowColor = color;
    ctx.shadowBlur = blur;
    ctx.strokeStyle = color;
    ctx.globalAlpha = 0.55;
    ctx.lineWidth = width * 1.8;
    ctx.beginPath();
    pathFn(ctx);
    ctx.stroke();

    ctx.shadowBlur = 0;
    ctx.globalAlpha = 1;
    ctx.lineWidth = width;
    ctx.beginPath();
    pathFn(ctx);
    ctx.stroke();

    ctx.restore();
  }

  window.vardekFx = { loop: loop, easeOutCubic: easeOutCubic, glowStroke: glowStroke };
})();
