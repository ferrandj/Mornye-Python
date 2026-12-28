// Fork addition (ferrandj/mornye-python): VPN status badge.
//
// Polls GET /api/v1/vpn/status (same-origin; the web token cookie the
// GUI already carries authenticates it, like every other GUI call) and
// shows a small fixed pill at the bottom-right of the window:
//   grey dot  — VPN désactivé
//   green dot — VPN actif, with provider, exit IP and country
//   red dot   — VPN activé mais le tunnel ne fonctionne pas
// Self-contained and defensive: any failure leaves the app untouched
// and the badge simply retries at the next poll.
(function () {
  'use strict';
  var POLL_MS = 30000;
  var el = null;

  function ensureEl() {
    if (el) return el;
    el = document.createElement('div');
    el.id = 'mornye-vpn-badge';
    el.style.cssText = [
      'position:fixed', 'right:14px', 'bottom:14px', 'z-index:9999',
      'display:flex', 'align-items:center', 'gap:8px',
      'padding:7px 12px', 'border-radius:999px',
      'font:13px/1.3 system-ui, sans-serif',
      'background:rgba(20,20,24,.88)', 'color:#eee',
      'box-shadow:0 2px 10px rgba(0,0,0,.35)'
    ].join(';');
    var dot = document.createElement('span');
    dot.id = 'mornye-vpn-dot';
    dot.style.cssText = 'width:9px;height:9px;border-radius:50%;background:#888;flex:none';
    var text = document.createElement('span');
    text.id = 'mornye-vpn-text';
    text.textContent = 'VPN…';
    el.appendChild(dot);
    el.appendChild(text);
    document.body.appendChild(el);
    return el;
  }

  function render(data) {
    ensureEl();
    var dot = document.getElementById('mornye-vpn-dot');
    var text = document.getElementById('mornye-vpn-text');
    if (!data || !data.enabled) {
      dot.style.background = '#888';
      text.textContent = 'VPN désactivé';
      el.title = 'Le client VPN intégré est désactivé : le trafic de Mornye sort par la connexion normale.';
      return;
    }
    if (data.running) {
      dot.style.background = '#2ecc71';
      var parts = ['VPN actif · ' + (data.provider || 'VPN')];
      if (data.public_ip) parts.push(data.public_ip);
      if (data.country) parts.push(data.country);
      text.textContent = parts.join(' · ');
      el.title = 'Tout le trafic de Mornye sort par le VPN.' +
        (data.organization ? ' (' + data.organization + ')' : '');
      return;
    }
    dot.style.background = '#e74c3c';
    text.textContent = 'VPN en erreur';
    el.title = data.error || 'Le VPN est activé mais le tunnel ne fonctionne pas.';
  }

  function poll() {
    fetch('/api/v1/vpn/status', { credentials: 'same-origin' })
      .then(function (r) { return r.ok ? r.json() : null; })
      .then(render)
      .catch(function () { /* silent: retry at the next poll */ });
  }

  function start() {
    ensureEl();
    poll();
    setInterval(poll, POLL_MS);
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', start);
  } else {
    start();
  }
})();
