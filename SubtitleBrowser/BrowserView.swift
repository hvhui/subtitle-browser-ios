import SwiftUI
import WebKit

struct BrowserView: UIViewRepresentable {
    @EnvironmentObject var model: BrowserModel

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.allowsPictureInPictureMediaPlayback = true

        let contentController = WKUserContentController()
        contentController.add(context.coordinator, name: "subtitleBridge")
        contentController.addUserScript(WKUserScript(
            source: Self.injectedScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        configuration.userContentController = contentController

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

        context.coordinator.webView = webView
        Task { @MainActor in
            model.attach(webView: webView)
        }
        return webView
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

      setInterval(scan, 1000);
      document.addEventListener('DOMContentLoaded', scan);
    })();
    """

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        let model: BrowserModel
        weak var webView: WKWebView?

        init(model: BrowserModel) {
            self.model = model
        }

        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any] else { return }
            Task { @MainActor in
                model.handle(message: body)
            }
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            Task { @MainActor in
                model.pageStatus = "正在打开…"
                model.syncNavigationState()
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Task { @MainActor in
                model.pageStatus = "页面已打开，播放影片后自动检测字幕流"
                model.syncNavigationState()
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            Task { @MainActor in
                model.pageStatus = "打开失败：\(error.localizedDescription)"
                model.syncNavigationState()
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            Task { @MainActor in
                model.pageStatus = "打开失败：\(error.localizedDescription)"
                model.syncNavigationState()
            }
        }

        // Keep popups / target=_blank inside the same web view.
        func webView(_ webView: WKWebView,
                     createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
                webView.load(URLRequest(url: url))
            }
            return nil
        }
    }
}
