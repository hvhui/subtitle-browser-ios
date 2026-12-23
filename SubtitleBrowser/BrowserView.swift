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

    /// Injected at document start in every frame. Jobs:
    /// 1. Stream detection: fetch/XHR (relative URLs resolved),
    ///    performance resources, <video>/<source> src, media src
    ///    setter, MediaSource/object URLs, DOM + inline-script scan
    ///    for .m3u8/.mp4/.mpd/.m4a/.mp3 URLs. Reports video state.
    /// 2. Anti app-redirect: block non-http(s) schemes via click,
    ///    window.open, location assign/replace/href setter (best
    ///    effort), form actions, iframe src, meta refresh.
    /// 3. In-page subtitle overlay + 字幕 button + quick panel that
    ///    stays visible in in-page fullscreen; native video
    ///    fullscreen is redirected to in-page CSS fullscreen so
    ///    the overlay never disappears. Native pushes cue text and
    ///    style via window.__curtainSetSubtitle / __curtainSetStyle.
    /// No screen capture, no microphone.
    static let injectedScript = """
    (function() {
      if (window.__curtainInstalled) return;
      window.__curtainInstalled = true;
      var isTop = (window.top === window);

      function post(payload) {
        try { window.webkit.messageHandlers.subtitleBridge.postMessage(payload); } catch (e) {}
      }
      function abs(u) {
        try { return new URL(String(u), location.href).href; } catch (e) { return null; }
      }
      function schemeOf(u) {
        var m = String(u || '').trim().match(/^([a-zA-Z][a-zA-Z0-9+.-]*):/);
        return m ? m[1].toLowerCase() : '';
      }
      function isWebScheme(s) {
        return ['http','https','about','data','blob','javascript',''].indexOf(s) !== -1;
      }
      function blockApp(url, via) {
        post({ type: 'blocked', scheme: schemeOf(url) || 'app', via: via || '' });
      }

      // ---------- anti app-redirect ----------
      document.addEventListener('click', function(e) {
        var a = e.target && e.target.closest ? e.target.closest('a[href]') : null;
        if (!a) return;
        var href = a.getAttribute('href') || '';
        if (!isWebScheme(schemeOf(href))) {
          e.preventDefault(); e.stopPropagation(); blockApp(href, 'click');
        }
      }, true);
      document.addEventListener('submit', function(e) {
        var f = e.target;
        var action = f && f.getAttribute ? (f.getAttribute('action') || '') : '';
        if (action && !isWebScheme(schemeOf(action))) {
          e.preventDefault(); blockApp(action, 'form');
        }
      }, true);

      var origOpen = window.open;
      window.open = function(url) {
        if (url && !isWebScheme(schemeOf(url))) { blockApp(url, 'window.open'); return null; }
        return origOpen.apply(this, arguments);
      };
      try {
        var loc = window.location;
        var origAssign = loc.assign.bind(loc);
        var origReplace = loc.replace.bind(loc);
        loc.assign = function(url) {
          if (!isWebScheme(schemeOf(url))) { blockApp(url, 'location.assign'); return; }
          return origAssign(url);
        };
        loc.replace = function(url) {
          if (!isWebScheme(schemeOf(url))) { blockApp(url, 'location.replace'); return; }
          return origReplace(url);
        };
      } catch (e) {}
      // location.href setter hook (best effort; some engines refuse).
      try {
        var proto = Object.getPrototypeOf(window.location);
        var desc = Object.getOwnPropertyDescriptor(proto, 'href');
        if (desc && desc.set && desc.configurable) {
          Object.defineProperty(window.location, 'href', {
            get: function() { return desc.get.call(window.location); },
            set: function(url) {
              if (!isWebScheme(schemeOf(url))) { blockApp(url, 'location.href'); return; }
              desc.set.call(window.location, url);
            }
          });
        }
      } catch (e) {}

      function scrubMetaAndIframes(root) {
        try {
          var metas = (root || document).querySelectorAll('meta[http-equiv]');
          for (var i = 0; i < metas.length; i++) {
            if ((metas[i].getAttribute('http-equiv') || '').toLowerCase() === 'refresh') {
              var c = metas[i].getAttribute('content') || '';
              var m = c.match(/url\\s*=\\s*(.+)$/i);
              if (m && !isWebScheme(schemeOf(m[1].trim().replace(/^['"]|['"]$/g, '')))) {
                metas[i].remove(); blockApp(m[1], 'meta-refresh');
              }
            }
          }
          var frames = (root || document).querySelectorAll('iframe[src]');
          for (var j = 0; j < frames.length; j++) {
            var src = frames[j].getAttribute('src') || '';
            if (!isWebScheme(schemeOf(src))) {
              frames[j].removeAttribute('src'); blockApp(src, 'iframe');
            }
          }
        } catch (e) {}
      }

      // ---------- stream detection ----------
      var seenStreams = {};
      var STREAM_RE = /\\.(m3u8|mp4|mpd|m4a|mp3|m4s)(\\?|#|$)/i;
      function reportURL(url, via) {
        if (!url) return;
        var s = String(url);
        if (s.indexOf('blob:') === 0 || s.indexOf('data:') === 0) return;
        if (!STREAM_RE.test(s)) return;
        var a = abs(s);
        if (!a || seenStreams[a]) return;
        seenStreams[a] = 1;
        post({ type: 'stream', url: a, via: via || '' });
      }
      function scanTextForStreams(text) {
        if (!text || text.length > 2000000) return;
        var re = /https?:[^\\s"'<>\\\\]+?\\.(?:m3u8|mp4|mpd|m4a|mp3)(?:\\?[^\\s"'<>\\\\]*)?/gi;
        var m, n = 0;
        while ((m = re.exec(text)) && n < 20) {
          reportURL(m[0].replace(/\\\\\\//g, '/'), 'script-scan');
          n++;
        }
      }

      var origFetch = window.fetch;
      if (origFetch) {
        window.fetch = function(input) {
          try { reportURL(typeof input === 'string' ? input : (input && input.url), 'fetch'); } catch (e) {}
          return origFetch.apply(this, arguments);
        };
      }
      var origXHROpen = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function(method, url) {
        try { reportURL(url, 'xhr'); } catch (e) {}
        return origXHROpen.apply(this, arguments);
      };
      // <video>.src = ... assignments (players that set src in JS).
      try {
        var mediaDesc = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'src');
        if (mediaDesc && mediaDesc.set && mediaDesc.configurable) {
          Object.defineProperty(HTMLMediaElement.prototype, 'src', {
            get: function() { return mediaDesc.get.call(this); },
            set: function(v) { reportURL(v, 'media-src'); mediaDesc.set.call(this, v); }
          });
        }
      } catch (e) {}
      // MSE: blob URL means segments are fed via MediaSource; we
      // cannot read audio from it, but tell native so status is honest.
      try {
        var origCreateObjectURL = URL.createObjectURL;
        URL.createObjectURL = function(obj) {
          var u = origCreateObjectURL.apply(this, arguments);
          try {
            if (window.MediaSource && obj instanceof MediaSource) {
              post({ type: 'mse' });
            }
          } catch (e) {}
          return u;
        };
      } catch (e) {}

      function bestVideo() {
        var videos = document.querySelectorAll('video');
        var best = null;
        for (var i = 0; i < videos.length; i++) {
          var v = videos[i];
          v.setAttribute('playsinline', '');
          v.setAttribute('webkit-playsinline', '');
          if (!best || (v.videoWidth * v.videoHeight) > (best.videoWidth * best.videoHeight)) best = v;
        }
        return best;
      }

      function scan() {
        scrubMetaAndIframes(document);
        try {
          var entries = performance.getEntriesByType('resource');
          for (var i = 0; i < entries.length; i++) reportURL(entries[i].name, 'resource');
        } catch (e) {}
        try {
          var sources = document.querySelectorAll('video[src], video source[src], audio[src], audio source[src]');
          for (var j = 0; j < sources.length; j++) reportURL(sources[j].src || sources[j].getAttribute('src'), 'dom');
        } catch (e) {}
        var best = bestVideo();
        if (best) {
          post({
            type: 'video',
            currentTime: best.currentTime || 0,
            duration: isFinite(best.duration) ? best.duration : 0,
            paused: !!best.paused,
            src: best.currentSrc || best.src || '',
            hasVideo: true
          });
          reportURL(best.currentSrc || best.src, 'video');
        } else if (isTop) {
          post({ type: 'video', currentTime: 0, duration: 0, paused: true, src: '', hasVideo: false });
        }
      }
      var scriptScanDone = false;
      function scanScriptsOnce() {
        if (scriptScanDone) return;
        scriptScanDone = true;
        try {
          var scripts = document.querySelectorAll('script:not([src])');
          for (var i = 0; i < scripts.length; i++) scanTextForStreams(scripts[i].textContent || '');
          scanTextForStreams(document.documentElement.innerHTML.slice(0, 500000));
        } catch (e) {}
      }

      // ---------- in-page fullscreen + subtitle overlay (top frame) ----------
      var fsVideo = null, fsSaved = null;
      function enterPageFullscreen(v) {
        if (!v || fsVideo === v) return;
        exitPageFullscreen();
        fsVideo = v;
        fsSaved = v.getAttribute('style') || '';
        v.style.cssText += ';position:fixed!important;inset:0!important;width:100vw!important;height:100vh!important;max-width:none!important;max-height:none!important;z-index:2147483000!important;background:#000!important;object-fit:contain!important;';
        document.documentElement.style.overflow = 'hidden';
        post({ type: 'pageFullscreen', on: true });
      }
      function exitPageFullscreen() {
        if (!fsVideo) return;
        fsVideo.setAttribute('style', fsSaved || '');
        fsVideo = null; fsSaved = null;
        document.documentElement.style.overflow = '';
        post({ type: 'pageFullscreen', on: false });
      }
      window.__curtainExitFullscreen = exitPageFullscreen;
      try {
        HTMLVideoElement.prototype.webkitEnterFullscreen = function() { enterPageFullscreen(this); };
      } catch (e) {}
      try {
        var origReqFS = Element.prototype.requestFullscreen;
        Element.prototype.requestFullscreen = function() {
          var v = this.tagName === 'VIDEO' ? this : this.querySelector && this.querySelector('video');
          if (v) { enterPageFullscreen(v); return Promise.resolve(); }
          return origReqFS ? origReqFS.apply(this, arguments) : Promise.resolve();
        };
        if (Element.prototype.webkitRequestFullscreen) {
          Element.prototype.webkitRequestFullscreen = Element.prototype.requestFullscreen;
        }
      } catch (e) {}

      if (isTop) {
        var style = { fontSize: 21, opacity: 0.55 };
        var box, btn, panel;
        function ensureUI() {
          if (box || !document.body) return;
          box = document.createElement('div');
          box.id = 'curtain-subtitle';
          box.style.cssText = 'position:fixed;left:16px;right:16px;bottom:110px;z-index:2147483646;text-align:center;pointer-events:none;font-family:-apple-system,sans-serif;';
          box.innerHTML = '<span id="curtain-subtitle-text" style="display:none;color:#fff;font-weight:600;line-height:1.35;padding:3px 8px;border-radius:6px;text-shadow:0 1px 2px rgba(0,0,0,.8);white-space:pre-wrap;"></span>';
          document.body.appendChild(box);

          btn = document.createElement('button');
          btn.textContent = '字幕';
          btn.style.cssText = 'position:fixed;right:14px;bottom:150px;z-index:2147483647;border:none;border-radius:999px;padding:10px 16px;font-size:15px;font-weight:600;color:#fff;background:rgba(0,0,0,.55);backdrop-filter:blur(8px);-webkit-backdrop-filter:blur(8px);';
          btn.addEventListener('click', function(e) {
            e.preventDefault(); e.stopPropagation();
            panel.style.display = panel.style.display === 'none' ? 'block' : 'none';
          });
          document.body.appendChild(btn);

          panel = document.createElement('div');
          panel.style.cssText = 'display:none;position:fixed;right:14px;bottom:200px;width:260px;z-index:2147483647;background:rgba(28,28,30,.92);color:#fff;border-radius:16px;padding:14px;font-family:-apple-system,sans-serif;font-size:14px;backdrop-filter:blur(12px);-webkit-backdrop-filter:blur(12px);';
          panel.innerHTML =
            '<div style="font-weight:700;margin-bottom:10px;">字幕调整</div>' +
            '<label>字号 <span id="c-fs-v"></span><input id="c-fs" type="range" min="12" max="48" step="1" style="width:100%;"></label>' +
            '<label>背景不透明度 <span id="c-op-v"></span><input id="c-op" type="range" min="0" max="100" step="1" style="width:100%;"></label>' +
            '<label>延迟（秒） <span id="c-dl-v"></span><input id="c-dl" type="range" min="-10" max="10" step="0.25" style="width:100%;"></label>' +
            '<label>显示 <select id="c-mode" style="width:100%;margin:4px 0 8px;"><option value="只要中文">只要中文</option><option value="双语">双语</option><option value="只要原文">只要原文</option></select></label>' +
            '<label>识别引擎 <select id="c-eng" style="width:100%;margin:4px 0 8px;"><option value="whisperJapanese">Whisper 日语</option><option value="whisperTurbo">Whisper turbo</option><option value="cloudflare">云端 Cloudflare</option><option value="groq">云端 Groq</option><option value="apple">苹果识别</option></select></label>' +
            '<button id="c-exit" style="width:100%;padding:9px;border:none;border-radius:10px;background:rgba(255,255,255,.16);color:#fff;">退出全屏</button>';
          document.body.appendChild(panel);
          function bind(id, key, fmt) {
            var el = panel.querySelector(id);
            el.addEventListener('input', function() {
              post({ type: 'quickSetting', key: key, value: String(el.value) });
              var lab = panel.querySelector(id + '-v');
              if (lab) lab.textContent = fmt ? fmt(el.value) : el.value;
            });
          }
          bind('#c-fs', 'fontSize', function(v) { return v + 'px'; });
          bind('#c-op', 'opacity', function(v) { return v + '%'; });
          bind('#c-dl', 'delay', function(v) { return v + 's'; });
          bind('#c-mode', 'mode');
          bind('#c-eng', 'engine');
          panel.querySelector('#c-exit').addEventListener('click', function() {
            exitPageFullscreen(); panel.style.display = 'none';
          });
        }
        window.__curtainSetSubtitle = function(text) {
          ensureUI();
          if (!box) return;
          var span = box.querySelector('#curtain-subtitle-text');
          if (!text) { span.style.display = 'none'; span.textContent = ''; return; }
          span.textContent = text;
          span.style.display = 'inline-block';
          span.style.fontSize = style.fontSize + 'px';
          span.style.background = 'rgba(0,0,0,' + style.opacity + ')';
          box.style.bottom = fsVideo ? '48px' : '110px';
          btn.style.bottom = fsVideo ? '96px' : '150px';
        };
        window.__curtainSetStyle = function(fontSize, opacity, delay, mode, engine) {
          ensureUI();
          style.fontSize = fontSize; style.opacity = opacity;
          if (panel) {
            panel.querySelector('#c-fs').value = fontSize;
            panel.querySelector('#c-fs-v').textContent = Math.round(fontSize) + 'px';
            panel.querySelector('#c-op').value = Math.round(opacity * 100);
            panel.querySelector('#c-op-v').textContent = Math.round(opacity * 100) + '%';
            panel.querySelector('#c-dl').value = delay;
            panel.querySelector('#c-dl-v').textContent = delay + 's';
            panel.querySelector('#c-mode').value = mode;
            panel.querySelector('#c-eng').value = engine;
          }
          var span = box && box.querySelector('#curtain-subtitle-text');
          if (span && span.textContent) window.__curtainSetSubtitle(span.textContent);
        };
        window.__curtainSetButtonVisible = function(visible) {
          ensureUI();
          if (btn) btn.style.display = visible ? 'block' : 'none';
          if (!visible && panel) panel.style.display = 'none';
        };
        document.addEventListener('DOMContentLoaded', ensureUI);
      }

      setInterval(scan, 1000);
      document.addEventListener('DOMContentLoaded', function() { scan(); scanScriptsOnce(); });
      setTimeout(scanScriptsOnce, 3000);
      try {
        new MutationObserver(function() { scrubMetaAndIframes(document); })
          .observe(document.documentElement, { childList: true, subtree: true });
      } catch (e) {}
    })();
    """
}
