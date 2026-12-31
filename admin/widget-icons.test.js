const { test } = require('node:test');
const assert = require('node:assert/strict');
const { iconInfo } = require('./widget-icons.js');

test('bundled widgets keep their built-in icons', () => {
  assert.deepEqual(iconInfo({ id: 'com.vardek.macro-pad' }), { emoji: '⌨️', grad: '#8E8E93' });
  assert.equal(iconInfo('com.vardek.clock').emoji, '🕐');
});
test('add-ons cannot borrow a bundled look by name or emoji', () => {
  assert.equal(iconInfo({ id: 'app.evil.macro-pad', source: 'user' }).emoji, '🧩');
  assert.equal(iconInfo({ id: 'app.evil.pad', icon: '⌨️' }).emoji, '🧩');
  assert.equal(iconInfo('app.evil.clock').emoji, '🧩');
});
test('add-ons keep their own icons', () => {
  assert.equal(iconInfo({ id: 'app.vardek.space-launch' }).emoji, '🚀');
  assert.equal(iconInfo({ id: 'app.example.x', icon: '🦊' }).emoji, '🦊');
  assert.equal(iconInfo({ id: 'app.example.x' }).emoji, '🧩');
});
