/// 从页面实际读取的响应识别无后缀的清单。只观察原请求，不复制视频、
/// 不额外下载，也不尝试把仅在 WebView 内有效的 blob: 交给外部播放器。
const webSniffHookScript = r'''
(function () {
  if (window.__kniephosSniff) return;
  var hits = window.__kniephosSniff = new Map();
  function record(url, mime, text) {
    if (!url || !/^https?:/i.test(url)) return;
    if (text instanceof ArrayBuffer && text.byteLength >= 7) {
      text = new TextDecoder().decode(new Uint8Array(text, 0, Math.min(64, text.byteLength)));
    }
    if (typeof text === 'string' && /^\s*#EXTM3U\b/.test(text.slice(0, 64))) {
      mime = 'application/vnd.apple.mpegurl';
    }
    if (!/mpegurl|dash\+xml|^video\/(mp4|webm|x-flv|quicktime|x-matroska)/i.test(mime) &&
        !/\.(m3u8|mpd|mp4|flv|m4v|mov|webm|mkv)([?#]|$)/i.test(url)) return;
    if (!hits.has(url) && hits.size >= 100) hits.delete(hits.keys().next().value);
    hits.set(url, mime || '');
  }
  try {
    var open = XMLHttpRequest.prototype.open;
    XMLHttpRequest.prototype.open = function (method) {
      var result = open.apply(this, arguments);
      if (String(method).toUpperCase() === 'GET') {
        this.addEventListener('load', function () {
          try {
            if (this.status < 200 || this.status >= 300) return;
            record(this.responseURL, this.getResponseHeader('Content-Type'), this.response);
          } catch (_) {}
        }, {once:true});
      }
      return result;
    };
  } catch (_) {}
  try {
    var fetch = window.fetch;
    if (fetch) {
      window.fetch = function (input, init) {
        var result = fetch.apply(this, arguments);
        var method = (init && init.method) || (input && input.method) || 'GET';
        if (String(method).toUpperCase() === 'GET') {
          result.then(function (r) {
            if (!r.ok) return;
            var mime = r.headers.get('Content-Type') || '';
            record(r.url, mime);
            // 某些播放器用 text/plain 或 octet-stream 返回 HLS 清单。
            ['text', 'arrayBuffer'].forEach(function (key) {
              var read = r[key];
              if (typeof read !== 'function') return;
              r[key] = function () {
                var body = read.apply(this, arguments);
                body.then(function (s) { record(r.url, mime, s); }).catch(function () {});
                return body;
              };
            });
          }).catch(function () {});
        }
        return result;
      };
    }
  } catch (_) {}
})();
''';

const webSniffScanScript = r'''
(function () {
  var media = [], frames = [], seen = new Set();
  function scan(w, depth) {
    var d = w.document, page = w.location.href;
    function add(raw, mime, loaded) {
      if (!raw || typeof raw !== 'string' || media.length >= 100) return;
      var u;
      try { u = new URL(raw, d.baseURI); } catch (_) { return; }
      if (!/^https?:$/.test(u.protocol) || seen.has(u.href)) return;
      // 在计入上限之前先筛选，脚本、图片或分片再多也不能挤掉后到的清单。
      if (!loaded && !mime && !/\.(m3u8|mpd|mp4|flv|m4v|mov|webm|mkv)$/i.test(u.pathname)) return;
      seen.add(u.href);
      media.push({url:u.href, mime:mime || '', loaded:!!loaded, page:page});
    }
    d.querySelectorAll('video,audio').forEach(function (v) {
      if (!v.error) add(v.currentSrc || v.src, '', v.tagName === 'VIDEO' && v.readyState >= 1);
      try {
        v.muted = true;
        if (v.paused) {
          var p = v.play();
          if (p && p.catch) p.catch(function () {});
        }
      } catch (_) {}
    });
    try {
      if (w.__kniephosSniff) w.__kniephosSniff.forEach(function (mime, url) {
        add(url, mime);
      });
      w.performance.getEntriesByType('resource').forEach(function (e) {
        if (e.responseStatus >= 400 || !/\.(m3u8|mpd|mp4|flv|m4v|mov|webm|mkv)([?#]|$)/i.test(e.name)) return;
        add(e.name);
      });
    } catch (_) {}
    d.querySelectorAll('video source,audio source,embed,object,meta[property="og:video"],meta[property="og:video:url"]').forEach(function (s) {
      add(s.src || s.getAttribute('data') || s.getAttribute('content'));
    });
    d.querySelectorAll('iframe').forEach(function (f) {
      var src = f.src || f.getAttribute('data-src');
      if (src && !depth) {
        var r = f.getBoundingClientRect();
        frames.push({src:src, w:Math.round(r.width), h:Math.round(r.height)});
      }
      try { if (depth < 2 && f.contentDocument) scan(f.contentWindow, depth+1); } catch (_) {}
    });
    if (!media.length && d.documentElement) {
      var html = d.documentElement.innerHTML;
      var urls = html.match(/https?:\/\/[^"'\s<>?]+\.(?:m3u8|mpd|mp4|flv|webm)(?:\?[^"'\s<>]*)?(?=["'\s<>]|$)/gi) || [];
      urls.slice(0, 30).forEach(function (url) { add(url.replace(/&amp;/g, '&')); });
    }
  }
  scan(window, 0);
  var text = document.body ? (document.body.innerText || '') : '';
  var failed = /视频加载失败|资源未同步|播放失败|无法播放|not found/i.test(text);
  return JSON.stringify({media:media, frames:frames, failed:failed});
})();
''';
