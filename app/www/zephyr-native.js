(function () {
  'use strict';

  function plugin() {
    return window.Capacitor && window.Capacitor.Plugins && window.Capacitor.Plugins.ZephyrWallet;
  }

  var sink = null, listenerReady = null;
  function ensureListener(P) {
    if (!listenerReady) {
      listenerReady = P.addListener('wallet', function (ev) { if (sink) sink({ data: ev }); });
    }
    return listenerReady;
  }

  async function makeNativeWorker(onmessage) {
    var P = plugin();
    sink = onmessage;
    await ensureListener(P);

    var calls = {
      loadWasm:    function ()  { return P.warmUp(); },
      openWallet:  function (m) {
        var addr = '';
        try { addr = (typeof W !== 'undefined' && W.wallet && W.wallet.address) || ''; } catch (e) {}
        return P.open({ config: m.config, expectAddress: addr });
      },
      setDaemon:   function (m) { return P.setDaemon({ url: m.url, user: m.user || '', pass: m.pass || '' }); },
      setListener: function ()  { return P.setListener(); },
      sync:        function (m) {
        var opts = {};
        if (m && typeof m.startHeight === 'number' && m.startHeight > 0) opts.startHeight = m.startHeight;
        return P.sync(opts);
      },
      stopSyncing: function ()  { return P.stopSyncing(); },
      createSubaddress: function (m) { return P.createSubaddress({ label: m.label || '', minCount: m.minCount || 0 }); },
      prepareTxs:      function (m) { return P.prepareTxs({ txConfigJson: m.txConfigJson, nodeUrl: m.nodeUrl || '', sweep: !!m.sweep }); },
      relayPrepared:   function (m) { return P.relayPrepared({ token: m.token, nodeUrl: m.nodeUrl || '' }); },
      discardPrepared: function () { return P.discardPrepared(); },
      getTxHistory: function () { return P.getTxHistory(); },
      getBalances:  function () { return P.getBalances(); },
      rescanWallet: function (m) { return P.rescanWallet({ height: (m && m.height) || 0 }); },
      getReserveInfo: function () { return P.getReserveInfo(); },
      closeWallet: function ()  { return P.closeWallet(); }
    };

    var alive = true;
    return {
      postMessage: function (m) {
        var fn = calls[m.cmd];
        if (!alive || !fn) {
          onmessage({ data: { type: 'error', id: m.id, cmd: m.cmd, message: alive ? 'Unknown: ' + m.cmd : 'Wallet engine stopped' } });
          return;
        }
        Promise.resolve()
          .then(function () { return fn(m); })
          .then(
            function (res) { if (!alive) return; onmessage({ data: { type: 'result', id: m.id, cmd: m.cmd, data: res || { ok: true } } }); },
            function (e)   { if (!alive) return; onmessage({ data: { type: 'error',  id: m.id, cmd: m.cmd, message: (e && e.message) || String(e) } }); }
          );
      },
      terminate: function () {
        alive = false;
        if (sink === onmessage) sink = null;
        try { P.closeWallet(); } catch (e) {}
      }
    };
  }

  window.__nativeValidateAddress = function (addr) {
    var P = plugin();
    if (!P || typeof P.validateAddress !== 'function') return null;
    return P.validateAddress({ address: String(addr || '') });
  };

  window.__nativePost = function (url, body) {
    var P = plugin();
    if (!P || typeof P.httpPost !== 'function') return null;
    return P.httpPost({ url: url, body: JSON.stringify(body), timeoutMs: /\.onion(:|\/|$)/i.test(url) ? 45000 : 12000 }) .then(
      function (r) {
        var text = (r && r.body) || '';
        if (!text.trim()) throw new Error('Empty response from node — try a different node');
        try { return JSON.parse(text); }
        catch (e) { throw new Error('Node returned non-JSON: ' + text.slice(0, 80).replace(/\n/g, ' ')); }
      },
      function (e) {
        var m = (e && e.message) || '';
        throw new Error(/timeout/i.test(m) ? 'Node timed out — try a different node'
                                           : 'Network error — check connection or node URL' + (m ? ' (' + m + ')' : ''));
      }
    );
  };

  window.__tor = {
    start: function () { var P = plugin(); return (P && typeof P.torStart === 'function') ? P.torStart() : null; },
    status: function () { var P = plugin(); return (P && typeof P.torStatus === 'function') ? P.torStatus() : null; }
  };

  var _ready = null;
  window.__nativeReady = function () {
    var P = plugin();
    if (!P) return Promise.reject(new Error('wallet plugin not found'));
    if (!_ready) {
      _ready = P.warmUp();
      _ready.catch(function () { _ready = null; });
    }
    return _ready;
  };
  window.__nativeKeys = {
    create: function () {
      var P = plugin();
      return P ? P.createKeys() : null;
    },
    restore: function (phrase) {
      var P = plugin();
      return P ? P.restoreKeys({ phrase: phrase }) : null;
    }
  };

  window.__nativePrices = function (nodeUrl) {
    var P = plugin();
    if (!P || typeof P.getPrices !== 'function') return null;
    return P.getPrices({ nodeUrl: nodeUrl });
  };

  window.__nativeInitWallet = async function () {
    try {
      if (!plugin()) throw new Error('wallet plugin not found');
      _walletWorker = await makeNativeWorker(_wOnMessage);
      await _wCmd('loadWasm', {});
      _useWorker = true;
      console.log('[NATIVE] ZephyrWallet plugin active');
    } catch (e) {
      console.error('[NATIVE] wallet engine failed to start:', e && e.message);
      try { toast('Wallet engine failed to start: ' + ((e && e.message) || e), 6000); } catch (_) {}
      throw e;
    }
  };
})();
