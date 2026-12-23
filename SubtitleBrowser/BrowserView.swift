import SwiftUI
import WebKit

/// Hosts one tab's WKWebView (WebKit is the web engine — the same
/// engine Safari uses). Each tab owns its web view, so switching
/// tabs keeps pages alive; the view is attached once and any URL
/// queued before attach is flushed by the tab.
struct BrowserView: UIViewRepresentable {
    let tab: BrowserTab

    func makeUIView(context: Context) -> WKWebView {
        Task { @MainActor in tab.attach() }
        return tab.webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    /// Finds <video> elements and .m3u8 stream URLs, reports them to native.
    /// No screen capture, no microphone: only page/DOM/network metadata
    /// that the page itself loaded.
    static let injectedScript = """
    (function() {
      if (window.__subtitleBridgeInstalled) return;
      window.__subtitleBridgeInstalled = true;

      function post(payload) {
        try {
          window.webkit.messageHandlers.subtitleBridge.postMessage(payload);
        } catch (e) {}
      }

      function reportURL(url) {
        if (!url) return;
        var s = String(url);
        if (s.toLowerCase().indexOf('.m3u8') !== -1) {
          post({ type: 'stream', url: s });
        }
      }

      // Hook fetch / XHR so playlist requests are seen even if the
      // player hides the URL from the <video> element (MSE/blob).
      var originalFetch = window.fetch;
      if (originalFetch) {
        window.fetch = function(input) {
          try { reportURL(typeof input === 'string' ? input : input.url); } catch (e) {}
          return originalFetch.apply(this, arguments);
        };
      }
      var originalOpen = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function(method, url) {
        try { reportURL(url); } catch (e) {}
        return originalOpen.apply(this, arguments);
      };

      function scan() {
        // Resource timing entries (playlist + segments).
        try {
          var entries = performance.getEntriesByType('resource');
          for (var i = 0; i < entries.length; i++) {
            reportURL(entries[i].name);
          }
        } catch (e) {}

        var videos = document.querySelectorAll('video');
        var best = null;
        for (var j = 0; j < videos.length; j++) {
          var v = videos[j];
          if (!best || (v.videoWidth * v.videoHeight) > (best.videoWidth * best.videoHeight)) {
            best = v;
          }
        }
        if (best) {
          post({
            type: 'video',
            currentTime: best.currentTime || 0,
            duration: isFinite(best.duration) ? best.duration : 0,
            paused: !!best.paused,
            src: best.currentSrc || best.src || ''
          });
          reportURL(best.currentSrc || best.src);
        }
      }

      // Block tap-through to native apps (bilibili://, intent://,
      // itms-apps:// …): stay on the web page. Native navigation
      // policy cancels these too; intercepting the click also stops
      // JS timers some sites start alongside the app link.
      document.addEventListener('click', function(e) {
        var a = e.target && e.target.closest ? e.target.closest('a[href]') : null;
        if (!a) return;
        var href = a.getAttribute('href') || '';
        var m = href.match(/^([a-zA-Z][a-zA-Z0-9+.-]*):/);
        if (!m) return;
        var scheme = m[1].toLowerCase();
        if (['http','https','about','data','blob','javascript'].indexOf(scheme) === -1) {
          e.preventDefault();
          e.stopPropagation();
        }
      }, true);

      setInterval(scan, 1000);
      document.addEventListener('DOMContentLoaded', scan);
    })();
    """
}
