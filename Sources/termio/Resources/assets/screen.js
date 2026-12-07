// The Screen tab's page: one noVNC client, driven from `ScreenWebView` in Swift.
// Swift calls `termioScreen.*`; the page answers through the `termioScreen`
// message handler. Runs after novnc.min.js, which sets `window.RFB`.

const post = (message) => window.webkit.messageHandlers.termioScreen.postMessage(message);
const pageGeneration = typeof window.__termioScreenGeneration === 'number'
  ? window.__termioScreenGeneration
  : 0;

const describeError = (error) => {
  if (error && typeof error.message === 'string' && error.message.length > 0) {
    return error.message;
  }
  return String(error || 'Unknown screen error');
};

try {
  window.addEventListener('contextmenu', (e) => e.preventDefault());

  window.termioScreen = {
    rfb: null,

    connect(url, token, viewOnly, generation) {
      this.disconnect();
      try {
        if (typeof window.RFB !== 'function') {
          throw new Error('VNC client did not load.');
        }
        const target = document.getElementById('screen');
        const rfb = new window.RFB(target, url, {
          wsProtocols: [token],
          shared: true,
        });
        rfb.scaleViewport = true;
        rfb.resizeSession = false;
        rfb.viewOnly = viewOnly;
        rfb.focusOnClick = !viewOnly;
        rfb.background = 'transparent';
        rfb.addEventListener('connect', () => {
          if (this.rfb !== rfb) return;
          post({ event: 'connect', generation });
        });
        rfb.addEventListener('disconnect', (e) => {
          if (this.rfb !== rfb) return;
          this.rfb = null;
          post({ event: 'disconnect', clean: !!e.detail.clean, generation });
        });
        rfb.addEventListener('credentialsrequired', (e) => {
          if (this.rfb !== rfb) return;
          post({ event: 'credentials', types: e.detail.types || ['password'], generation });
        });
        rfb.addEventListener('securityfailure', (e) => {
          if (this.rfb !== rfb) return;
          post({ event: 'securityfailure', reason: e.detail.reason || '', generation });
        });
        rfb.addEventListener('desktopname', (e) => {
          if (this.rfb !== rfb) return;
          post({ event: 'name', name: e.detail.name || '', generation });
        });
        this.rfb = rfb;
      } catch (error) {
        this.rfb = null;
        post({ event: 'failure', reason: describeError(error), generation });
      }
    },

    setViewOnly(viewOnly) {
      if (!this.rfb) return;
      this.rfb.viewOnly = viewOnly;
      this.rfb.focusOnClick = !viewOnly;
      if (viewOnly) this.rfb.blur(); else this.rfb.focus();
    },

    sendCredentials(credentials) {
      if (this.rfb) this.rfb.sendCredentials(credentials);
    },

    screenshot() {
      return this.rfb ? this.rfb.toDataURL('image/png') : null;
    },

    disconnect() {
      if (this.rfb) {
        const rfb = this.rfb;
        this.rfb = null;
        rfb.disconnect();
      }
    },
  };

  window.__termioScreenBooted = true;
  post({ event: 'ready', generation: pageGeneration });
} catch (error) {
  post({ event: 'failure', reason: describeError(error), generation: pageGeneration });
}
