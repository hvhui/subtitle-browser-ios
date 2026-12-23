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
        post({ type: 'stream', url: a, via: via || '', frameHref: location.href });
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
            hasVideo: true, frameHref: location.href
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

      // ---------- in-page fullscreen + subtitle overlay ----------
      // Native fullscreen bypasses our overlay, so EVERY entry
      // point (webkitEnterFullscreen, webkitEnterFullScreen,
      // requestFullscreen variants, player container buttons) is
      // redirected to a CSS fullscreen container that holds the
      // video AND the subtitle box/button/panel inside it.
      // If the video lives in an iframe, the top frame expands
      // that iframe to fill the screen; overlay stays on top.
      var fsVideo = null, fsSaved = null, fsContainer = null,
          fsParent = null, fsNext = null, fsIframe = null, fsIframeSaved = null;
      function moveOverlayInto(container) {
        if (!isTop) return;
        try {
          var box = document.getElementById('curtain-subtitle');
          var btn = document.getElementById('curtain-btn');
          var panel = document.getElementById('curtain-panel');
          [box, btn, panel].forEach(function(el) {
            if (el && container) container.appendChild(el);
          });
          if (box) { box.style.position = 'absolute'; box.style.bottom = 'calc(40px + env(safe-area-inset-bottom))'; }
          if (btn) { btn.style.position = 'absolute'; btn.style.bottom = 'calc(88px + env(safe-area-inset-bottom))'; }
          if (panel) { panel.style.position = 'absolute'; panel.style.bottom = 'calc(140px + env(safe-area-inset-bottom))'; }
        } catch (e) {}
      }
      function moveOverlayOut() {
        if (!isTop || !document.body) return;
        try {
          ['curtain-subtitle','curtain-btn','curtain-panel'].forEach(function(id) {
            var el = document.getElementById(id);
            if (el) { el.style.position = 'fixed'; document.body.appendChild(el); }
          });
          var box = document.getElementById('curtain-subtitle');
          if (box) box.style.bottom = '110px';
          var btn = document.getElementById('curtain-btn');
          if (btn) btn.style.bottom = '150px';
          var panel = document.getElementById('curtain-panel');
          if (panel) panel.style.bottom = '200px';
        } catch (e) {}
      }
      function enterPageFullscreen(v) {
        if (!v || fsVideo === v) return;
        exitPageFullscreen();
        if (!isTop) {
          // Ask top frame to expand our iframe full-screen.
          try { window.parent.postMessage({ __curtainFs: true }, '*'); } catch (e) {}
        }
        fsVideo = v;
        fsParent = v.parentNode; fsNext = v.nextSibling;
        fsSaved = v.getAttribute('style') || '';
        fsContainer = document.createElement('div');
        fsContainer.id = 'curtain-fs';
        fsContainer.style.cssText = 'position:fixed!important;inset:0!important;width:100vw!important;height:100dvh!important;z-index:2147483000!important;background:#000!important;';
        document.body.appendChild(fsContainer);
        fsContainer.appendChild(v);
        v.style.cssText += ';position:absolute!important;inset:0!important;width:100%!important;height:100%!important;max-width:none!important;max-height:none!important;background:#000!important;object-fit:contain!important;';
        moveOverlayInto(fsContainer);
        document.documentElement.style.overflow = 'hidden';
        post({ type: 'pageFullscreen', on: true });
      }
      function exitPageFullscreen() {
        if (!isTop) {
          try { window.parent.postMessage({ __curtainFs: false }, '*'); } catch (e) {}
        }
        if (fsIframe) {
          fsIframe.setAttribute('style', fsIframeSaved || '');
          fsIframe = null; fsIframeSaved = null;
          moveOverlayOut();
        }
        if (!fsVideo) return;
        moveOverlayOut();
        if (fsParent) {
          if (fsNext && fsNext.parentNode === fsParent) fsParent.insertBefore(fsVideo, fsNext);
          else fsParent.appendChild(fsVideo);
        }
        fsVideo.setAttribute('style', fsSaved || '');
        if (fsContainer) fsContainer.remove();
        fsVideo = null; fsSaved = null; fsContainer = null;
        fsParent = null; fsNext = null;
        document.documentElement.style.overflow = '';
        post({ type: 'pageFullscreen', on: false });
      }
      window.__curtainExitFullscreen = exitPageFullscreen;
      // Subframe asked to go fullscreen: expand that iframe,
      // keep subtitle overlay (in top frame) above it.
      window.addEventListener('message', function(e) {
        if (!e.data || typeof e.data.__curtainFs !== 'boolean') return;
        if (e.data.__curtainFs) {
          var frames = document.querySelectorAll('iframe');
          for (var i = 0; i < frames.length; i++) {
            if (frames[i].contentWindow === e.source) {
              fsIframe = frames[i];
              fsIframeSaved = fsIframe.getAttribute('style') || '';
              fsIframe.style.cssText += ';position:fixed!important;inset:0!important;width:100vw!important;height:100dvh!important;z-index:2147482999!important;background:#000!important;border:none!important;';
              document.documentElement.style.overflow = 'hidden';
              var box = document.getElementById('curtain-subtitle');
              if (box) box.style.bottom = 'calc(40px + env(safe-area-inset-bottom))';
              var btn = document.getElementById('curtain-btn');
              if (btn) btn.style.bottom = 'calc(88px + env(safe-area-inset-bottom))';
              post({ type: 'pageFullscreen', on: true });
              break;
            }
          }
        } else if (fsIframe) {
          exitPageFullscreen();
        }
      });
      try {
        var enterFS = function() { enterPageFullscreen(this); };
        HTMLVideoElement.prototype.webkitEnterFullscreen = enterFS;
        HTMLVideoElement.prototype.webkitEnterFullScreen = enterFS;
      } catch (e) {}
      try {
        var origReqFS = Element.prototype.requestFullscreen;
        var reqFS = function() {
          var v = this.tagName === 'VIDEO' ? this
            : (this.querySelector && this.querySelector('video'));
          if (v) { enterPageFullscreen(v); return Promise.resolve(); }
          // Container without video: still keep it in-page so
          // overlay remains visible; never native fullscreen.
          return Promise.resolve();
        };
        Element.prototype.requestFullscreen = reqFS;
        Element.prototype.webkitRequestFullscreen = reqFS;
        Element.prototype.webkitRequestFullScreen = reqFS;
        if (Element.prototype.mozRequestFullScreen) Element.prototype.mozRequestFullScreen = reqFS;
      } catch (e) {}
      // If anything still reaches native fullscreen, leave it
      // and switch to the CSS container with subtitles.
      document.addEventListener('fullscreenchange', function() {
        var el = document.fullscreenElement || document.webkitFullscreenElement;
        if (el) {
          var v = el.tagName === 'VIDEO' ? el
            : (el.querySelector && el.querySelector('video')) || bestVideo();
          try { document.exitFullscreen(); } catch (e) {}
          try { document.webkitExitFullscreen(); } catch (e) {}
          if (v) setTimeout(function() { enterPageFullscreen(v); }, 50);
        }
      }, true);
      document.addEventListener('webkitfullscreenchange', function() {
        if (document.webkitFullscreenElement) {
          try { document.webkitExitFullscreen(); } catch (e) {}
          var v = bestVideo();
          if (v) setTimeout(function() { enterPageFullscreen(v); }, 50);
        }
      }, true);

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
          btn.id = 'curtain-btn';
          btn.textContent = '字幕';
          btn.style.cssText = 'position:fixed;right:14px;bottom:150px;z-index:2147483647;border:none;border-radius:999px;padding:10px 16px;font-size:15px;font-weight:600;color:#fff;background:rgba(0,0,0,.55);backdrop-filter:blur(8px);-webkit-backdrop-filter:blur(8px);';
          btn.addEventListener('click', function(e) {
            e.preventDefault(); e.stopPropagation();
            panel.style.display = panel.style.display === 'none' ? 'block' : 'none';
          });
          document.body.appendChild(btn);

          panel = document.createElement('div');
          panel.id = 'curtain-panel';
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
          box.style.bottom = fsVideo ? 'calc(40px + env(safe-area-inset-bottom))' : '110px';
          btn.style.bottom = fsVideo ? 'calc(88px + env(safe-area-inset-bottom))' : '150px';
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


      // ---------- in-page fetching (CDN 403s native downloads) ----------
      // Native asks the page to fetch the stream itself
      // (credentials:'include', same session as the player) and
      // stream it back in ~256KB base64 chunks. Runs in every
      // frame; commands are targeted at the frame that reported
      // the stream, broadcast to subframes via postMessage.
      var fetchCancelled = {};
      function b64encode(bytes) {
        var bin = '', CH = 32768;
        for (var i = 0; i < bytes.length; i += CH) {
          bin += String.fromCharCode.apply(null, bytes.subarray(i, i + CH));
        }
        return btoa(bin);
      }
      function postChunks(id, buffer, via, status, contentType, truncated) {
        var bytes = new Uint8Array(buffer);
        var SIZE = 256 * 1024, offset = 0;
        post({ type: 'fetchStart', id: id, status: status, total: bytes.length,
               via: via, contentType: contentType || '', frameHref: location.href });
        while (offset < bytes.length) {
          if (fetchCancelled[id]) return false;
          var slice = bytes.subarray(offset, Math.min(offset + SIZE, bytes.length));
          post({ type: 'fetchChunk', id: id, offset: offset,
                 data: b64encode(slice), frameHref: location.href });
          offset += slice.length;
        }
        post({ type: 'fetchDone', id: id, status: status, total: bytes.length,
               via: via, contentType: contentType || '',
               truncated: !!truncated, frameHref: location.href });
        return true;
      }
      function frameLabel() { return isTop ? '主框架' : '子框架'; }

      async function tryFetchVariant(cmd, useRange, via) {
        var headers = {};
        if (useRange && cmd.range) headers['Range'] = cmd.range;
        var resp = await origFetch(cmd.url, {
          credentials: 'include', mode: 'cors', headers: headers,
          cache: 'force-cache'
        });
        if (resp.type === 'opaque' || resp.status === 0) {
          throw { status: 0, via: via, message: 'opaque 响应读不到内容' };
        }
        if (!resp.ok && resp.status !== 206) {
          throw { status: resp.status, via: via, message: 'HTTP ' + resp.status };
        }
        var total = parseInt(resp.headers.get('content-length') || '0', 10) || 0;
        var ctype = resp.headers.get('content-type') || '';
        post({ type: 'fetchStart', id: cmd.id, status: resp.status, total: total,
               via: via, contentType: ctype, frameHref: location.href });
        var offset = 0, truncated = false;
        if (resp.body && resp.body.getReader) {
          var reader = resp.body.getReader();
          var pending = new Uint8Array(0);
          while (true) {
            if (fetchCancelled[cmd.id]) { try { reader.cancel(); } catch (e) {} return; }
            var r = await reader.read();
            if (r.done) break;
            var merged = new Uint8Array(pending.length + r.value.length);
            merged.set(pending); merged.set(r.value, pending.length);
            pending = merged;
            while (pending.length >= 256 * 1024) {
              if (offset + 256 * 1024 > cmd.maxBytes) { truncated = true; break; }
              post({ type: 'fetchChunk', id: cmd.id, offset: offset,
                     data: b64encode(pending.subarray(0, 256 * 1024)),
                     frameHref: location.href });
              offset += 256 * 1024;
              pending = pending.subarray(256 * 1024);
            }
            if (truncated || offset >= cmd.maxBytes) {
              truncated = true;
              try { reader.cancel(); } catch (e) {}
              break;
            }
          }
          if (!truncated && pending.length) {
            post({ type: 'fetchChunk', id: cmd.id, offset: offset,
                   data: b64encode(pending), frameHref: location.href });
            offset += pending.length;
          }
        } else {
          var buf = await resp.arrayBuffer();
          if (buf.byteLength > cmd.maxBytes) {
            buf = buf.slice(0, cmd.maxBytes); truncated = true;
          }
          var bytes = new Uint8Array(buf);
          for (var o = 0; o < bytes.length; o += 256 * 1024) {
            if (fetchCancelled[cmd.id]) return;
            post({ type: 'fetchChunk', id: cmd.id, offset: o,
                   data: b64encode(bytes.subarray(o, Math.min(o + 256 * 1024, bytes.length))),
                   frameHref: location.href });
          }
          offset = bytes.length;
        }
        post({ type: 'fetchDone', id: cmd.id, status: resp.status,
               total: total || offset, via: via, contentType: ctype,
               truncated: truncated, frameHref: location.href });
      }

      function tryXHRVariant(cmd, via) {
        return new Promise(function(resolve, reject) {
          var xhr = new XMLHttpRequest();
          xhr.open('GET', cmd.url, true);
          xhr.responseType = 'arraybuffer';
          xhr.withCredentials = true;
          if (cmd.range) { try { xhr.setRequestHeader('Range', cmd.range); } catch (e) {} }
          xhr.onload = function() {
            if (xhr.status >= 200 && xhr.status < 300) {
              var buf = xhr.response;
              var truncated = false;
              if (buf.byteLength > cmd.maxBytes) {
                buf = buf.slice(0, cmd.maxBytes); truncated = true;
              }
              postChunks(cmd.id, buf, via, xhr.status,
                         xhr.getResponseHeader('content-type') || '', truncated);
              resolve();
            } else {
              reject({ status: xhr.status, via: via, message: 'HTTP ' + xhr.status });
            }
          };
          xhr.onerror = function() {
            reject({ status: xhr.status || 0, via: via, message: 'XHR 网络错误' });
          };
          xhr.send();
        });
      }

      async function doPageFetch(cmd) {
        post({ type: 'fetchAck', id: cmd.id, frameHref: location.href });
        var errors = [];
        var attempts = [];
        if (cmd.range) attempts.push(function() {
          return tryFetchVariant(cmd, true, '页面内 fetch（Range，' + frameLabel() + '）');
        });
        attempts.push(function() {
          return tryXHRVariant(cmd, '页面内 XHR（' + frameLabel() + '）');
        });
        attempts.push(function() {
          return tryFetchVariant(cmd, false, '页面内 fetch（整片，' + frameLabel() + '）');
        });
        for (var i = 0; i < attempts.length; i++) {
          if (fetchCancelled[cmd.id]) return;
          try { await attempts[i](); return; }
          catch (e) { errors.push(e); }
        }
        // no-cors probe: distinguishes opaque/CORS wall from 403.
        var opaqueNote = '';
        try {
          var probe = await origFetch(cmd.url, { credentials: 'include', mode: 'no-cors' });
          if (probe.type === 'opaque') opaqueNote = '；no-cors 只能拿到 opaque 响应';
        } catch (e) {}
        var last = errors[errors.length - 1] || {};
        post({ type: 'fetchError', id: cmd.id, status: last.status || 0,
               via: '页面内抓取（' + frameLabel() + '）',
               message: errors.map(function(e) {
                 return (e.via || '') + ' HTTP ' + (e.status || 0);
               }).join('，') + opaqueNote,
               frameHref: location.href });
      }

      async function doCapture(cmd) {
        post({ type: 'fetchAck', id: cmd.id, frameHref: location.href });
        var v = bestVideo();
        if (!v) throw { status: 0, via: 'captureStream', message: '此框架没有 video 元素' };
        var stream = null, via = 'captureStream+MediaRecorder（' + frameLabel() + '）';
        try {
          if (v.captureStream) stream = v.captureStream();
          else if (v.mozCaptureStream) stream = v.mozCaptureStream();
        } catch (e) {}
        if (!stream || !stream.getAudioTracks().length) {
          // WebAudio createMediaElementSource is DISABLED: it
          // reroutes/taints the element and silenced playback
          // (user report 2026-12-23). captureStream only; it
          // taps the stream without touching element output.
          throw { status: 0, via: 'captureStream',
                  message: 'captureStream 无音轨或 iOS 不支持（已禁用 WebAudio，避免视频没声音）' };
        }
        // Safety: capture must never mute the playing video.
        if (v.muted) v.muted = false;
        if (!window.MediaRecorder) {
          throw { status: 0, via: via, message: 'MediaRecorder 不可用' };
        }
        var audioOnly = new MediaStream(stream.getAudioTracks());
        var mimes = ['audio/mp4', 'audio/webm;codecs=opus', 'audio/webm', ''];
        var mime = '';
        for (var i = 0; i < mimes.length; i++) {
          if (!mimes[i] || MediaRecorder.isTypeSupported(mimes[i])) { mime = mimes[i]; break; }
        }
        var rec = new MediaRecorder(audioOnly, mime ? { mimeType: mime } : undefined);
        var parts = [];
        rec.ondataavailable = function(e) { if (e.data && e.data.size) parts.push(e.data); };
        var stopped = new Promise(function(res) { rec.onstop = res; });
        rec.start(1000);
        await new Promise(function(res) { setTimeout(res, (cmd.seconds || 15) * 1000); });
        try { rec.stop(); } catch (e) {}
        await stopped;
        var blob = new Blob(parts, { type: rec.mimeType || mime || 'audio/mp4' });
        var buf = await blob.arrayBuffer();
        if (!buf.byteLength) {
          throw { status: 0, via: via, message: '录到 0 字节（可能无声或被 DRM 保护）' };
        }
        postChunks(cmd.id, buf, via, 200, blob.type, false);
      }

      function handleFetchCommand(cmd) {
        if (!cmd || !cmd.id) return;
        if (cmd.kind === 'cancel') { fetchCancelled[cmd.id] = 1; return; }
        if (cmd.kind === 'cancelOthers') {
          if (cmd.winner !== location.href) fetchCancelled[cmd.id] = 1;
          return;
        }
        if (!cmd.broadcast && cmd.targetHref && cmd.targetHref !== location.href) return;
        if (cmd.kind === 'fetch') {
          doPageFetch(cmd).catch(function(e) {
            post({ type: 'fetchError', id: cmd.id, status: (e && e.status) || 0,
                   via: (e && e.via) || '页面内抓取',
                   message: (e && e.message) || String(e),
                   frameHref: location.href });
          });
        } else if (cmd.kind === 'capture') {
          doCapture(cmd).catch(function(e) {
            post({ type: 'fetchError', id: cmd.id, status: (e && e.status) || 0,
                   via: (e && e.via) || 'captureStream',
                   message: (e && e.message) || String(e),
                   frameHref: location.href });
          });
        }
      }
      window.__curtainFetchCommand = function(cmd) {
        if (isTop) {
          // Route into subframes (player iframe): cross-origin
          // postMessage is allowed; injected script there listens.
          try {
            var frames = document.querySelectorAll('iframe');
            for (var i = 0; i < frames.length; i++) {
              try { frames[i].contentWindow.postMessage({ __curtainCmd: cmd }, '*'); } catch (e) {}
            }
          } catch (e) {}
        }
        handleFetchCommand(cmd);
      };
      window.addEventListener('message', function(e) {
        if (e.data && e.data.__curtainCmd) handleFetchCommand(e.data.__curtainCmd);
      });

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
