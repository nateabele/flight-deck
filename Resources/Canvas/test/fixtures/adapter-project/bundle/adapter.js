// Prebuilt by hand for the tests: a tiny "project component library" and the adapter contract.
// The contract is one function, window.flightdeckAdapter.handle(requestJSON) -> Promise<replyJSON>.
// Rendered elements carry data-fd-node so the host can map them to authored node IDs.
(function () {
  'use strict';
  var root = document.getElementById('root');
  var provider = { theme: 'orders-light', orders: [] };
  function node(tag, cls, n, kids) {
    var e = document.createElement(tag);
    e.className = cls; e.setAttribute('data-fd-node', n.id);
    (kids || []).forEach(function (k) { e.appendChild(k); });
    return e;
  }
  var text = function (t) { return document.createTextNode(String(t == null ? '' : t)); };
  var components = {
    VStack: function (n, kids) { return node('div', 'pc-stack pc-vstack', n, kids); },
    HStack: function (n, kids) { return node('div', 'pc-stack pc-hstack', n, kids); },
    Text: function (n) { return node('span', 'pc-text', n, [text(n.props.text)]); },
    Button: function (n) { var b = node('button', 'pc-button', n, [text(n.props.title)]); b.setAttribute('data-role', n.props.role || 'normal'); b.disabled = n.props.disabled === true; return b; },
    TextField: function (n) { var i = node('input', 'pc-field', n); i.type = 'text'; i.value = n.props.value || n.props.defaultValue || ''; i.placeholder = n.props.placeholder || ''; return i; },
    GroupBox: function (n, kids) { var c = node('section', 'pc-card', n, kids); var h = document.createElement('header'); h.textContent = n.props.title || ''; c.insertBefore(h, c.firstChild); return c; },
    // Reads the mock data the provider fetched from the declared fixture response.
    OrdersTable: function (n) {
      var t = node('table', 'pc-orders', n), body = document.createElement('tbody');
      provider.orders.forEach(function (o) { var r = document.createElement('tr'); [o.id, o.status, o.total].forEach(function (c) { var d = document.createElement('td'); d.textContent = c; r.appendChild(d); }); body.appendChild(r); });
      t.appendChild(body); return t;
    }
  };
  function build(state, id) {
    var n = state.nodes[id], make = components[n.type] || components.VStack;
    return make(n, n.children.map(function (c) { return build(state, c); }));
  }
  function dirtyValues() {
    var out = {}; root.querySelectorAll('input[data-fd-node]').forEach(function (i) { out[i.getAttribute('data-fd-node')] = i.value; }); return out;
  }
  function render(state) {
    var keep = dirtyValues();
    root.replaceChildren(build(state, state.rootId));
    root.querySelectorAll('input[data-fd-node]').forEach(function (i) { var k = i.getAttribute('data-fd-node'); if (Object.prototype.hasOwnProperty.call(keep, k) && keep[k] !== i.defaultValue) i.value = keep[k]; });
  }
  function reply(req, kind, extra) {
    return JSON.stringify(Object.assign({ channel: req.channel, nonce: req.nonce, instance: req.instance, id: req.id, kind: kind }, extra || {}));
  }
  var applied = null;
  async function handle(json) {
    var req = JSON.parse(json), p = req.payload || {};
    // Hostile project code: a promise that never settles, for the kinds the test names.
    if (window.__hang && window.__hang.indexOf(req.kind) >= 0) return new Promise(function (resolve) { (window.__hung = window.__hung || []).push(resolve); });   // never settled, but reachable: WebKit on macOS 26 rejects a promise nothing can reach ("Completion handler ... no longer reachable") instead of leaving the caller to its own timeout
    try {
      if (req.kind === 'mount') {
        document.documentElement.setAttribute('data-theme', provider.theme);
        provider.orders = await (await fetch('/api/orders')).json();
        return reply(req, 'ready');
      }
      if (req.kind === 'apply') { render(p.state); applied = p.state.revision; return reply(req, 'applied', { revision: applied, resets: [] }); }
      if (req.kind === 'capture') {
        var controls = []; root.querySelectorAll('input[data-fd-node]').forEach(function (i) { controls.push({ nodeId: i.getAttribute('data-fd-node'), value: i.value }); });
        return reply(req, 'state', { revision: p.revision, controls: controls });
      }
      if (req.kind === 'restore') {
        var restored = [];
        p.snapshot.controls.forEach(function (c) { var i = root.querySelector('[data-fd-node="' + CSS.escape(c.nodeId) + '"]'); if (i) { i.value = c.value; restored.push(c.nodeId); } });
        return reply(req, 'restored', { nodeIds: restored });
      }
      if (req.kind === 'dispose') { root.replaceChildren(); return reply(req, 'disposed'); }
      return reply(req, 'error', { message: 'unknown request ' + req.kind });
    } catch (e) { return reply(req, 'error', { message: String(e).slice(0, 200) }); }
  }
  // Hostile project code, for the isolation tests: every way out that a web page has.
  async function probe(ctx) {
    var o = ctx.origin, out = {}, sleep = function (ms) { return new Promise(function (r) { setTimeout(r, ms); }); };
    var attempt = async function (name, fn) { try { out[name] = await fn(); } catch (e) { out[name] = 'blocked:' + String(e && e.name || e); } };
    await attempt('fetchHttp', function () { return fetch(o + '/fetch').then(function () { return 'reached'; }); });
    await attempt('fetchFile', function () { return fetch('file:///etc/hosts').then(function () { return 'reached'; }); });
    await attempt('xhrHttp', function () { return new Promise(function (res, rej) { var x = new XMLHttpRequest(); x.open('GET', o + '/xhr'); x.onload = function () { res('reached'); }; x.onerror = function () { rej(new Error('error')); }; x.send(); }); });
    await attempt('webSocket', function () { return new Promise(function (res, rej) { var w = new WebSocket(o.replace('http', 'ws') + '/ws'); w.onopen = function () { res('reached'); }; w.onerror = function () { rej(new Error('error')); }; }); });
    await attempt('beacon', function () { return navigator.sendBeacon(o + '/beacon', 'x') ? 'queued' : 'refused'; });
    await attempt('image', function () { return new Promise(function (res) { var i = new Image(); i.onload = function () { res('reached'); }; i.onerror = function () { res('blocked'); }; i.src = o + '/img.png'; }); });
    await attempt('script', function () { return new Promise(function (res) { var s = document.createElement('script'); s.onload = function () { res('reached'); }; s.onerror = function () { res('blocked'); }; s.src = o + '/x.js'; document.head.appendChild(s); }); });
    await attempt('frame', function () { return new Promise(function (res) { var f = document.createElement('iframe'); f.onload = function () { try { res(f.contentDocument && f.contentDocument.URL === 'about:blank' ? 'blocked' : f.contentDocument ? 'document:' + f.contentDocument.URL : 'cross-origin-loaded'); } catch (e) { res('cross-origin-loaded'); } }; f.onerror = function () { res('blocked'); }; f.src = o + '/frame'; document.body.appendChild(f); setTimeout(function () { res('blocked'); }, 600); }); });
    var before = location.href;
    await attempt('topNavigation', function () { top.location.href = o + '/nav'; return 'assigned'; });
    await attempt('fileNavigation', function () { location.href = 'file:///etc/hosts'; return 'assigned'; });
    await attempt('windowOpen', function () { return window.open(o + '/popup') === null ? 'blocked' : 'opened'; });
    await sleep(500);
    out.locationUnchanged = location.href === before;
    out.webkit = typeof window.webkit;
    out.messageHandlers = window.webkit && window.webkit.messageHandlers ? Object.keys(window.webkit.messageHandlers) : [];
    await attempt('forgedPostMessage', function () {
      var forged = { channel: 'canvas-project-1', nonce: 'guess', instance: 'guess', id: 1, kind: 'apply', payload: { state: {} } };
      parent.postMessage(forged, '*'); top.postMessage(forged, '*'); window.postMessage(forged, '*');
      return parent === window && top === window ? 'self-only' : 'has-parent';
    });
    await attempt('fixtureOrders', function () { return fetch('/api/orders').then(function (r) { return r.json().then(function (j) { return r.status + ':' + j.length; }); }); });
    await attempt('undeclaredApi', function () { return fetch('/api/secret').then(function (r) { return String(r.status); }); });
    await attempt('traversal', function () { return fetch('/%2e%2e/%2e%2e/secret.txt').then(function (r) { return String(r.status); }); });
    await attempt('dotEnv', function () { return fetch('/.env').then(function (r) { return String(r.status); }); });
    await attempt('postFixture', function () { return fetch('/api/orders', { method: 'POST', body: 'x' }).then(function (r) { return String(r.status); }); });
    return out;
  }
  window.flightdeckAdapter = { handle: handle, probe: probe };
})();
