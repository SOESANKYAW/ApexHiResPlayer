import Foundation

/// The page the browser shows for Wi-Fi Transfer: code entry, then drag-and-drop of files or folders.
/// Each file is first checked with /prepare (so files already on the iPhone are not sent again), then sent
/// on its own with its folder path, one at a time, with progress.
enum WiFiTransferPage {
    static let html = #"""
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Apex Hi-Res Player Wi-Fi Transfer</title>
<style>
:root { --bg:#f5f5f7; --card:#fff; --text:#1d1d1f; --muted:#6e6e73; --accent:#e0245e; --line:#d2d2d7; --ok:#1f9d55; --bad:#d70015; }
@media (prefers-color-scheme: dark) { :root { --bg:#000; --card:#1c1c1e; --text:#f5f5f7; --muted:#98989d; --line:#38383a; } }
* { box-sizing: border-box; }
body { margin:0; background:var(--bg); color:var(--text); font:15px/1.45 -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; }
main { max-width:720px; margin:0 auto; padding:32px 16px 48px; }
h1 { font-size:26px; margin:0 0 4px; }
p.sub { color:var(--muted); margin:0 0 24px; }
.card { background:var(--card); border-radius:14px; padding:20px; margin-bottom:16px; }
input.code { font-size:28px; letter-spacing:10px; width:150px; text-align:center; padding:8px; border:1px solid var(--line); border-radius:10px; background:transparent; color:var(--text); }
button, label.button { display:inline-block; font:inherit; font-weight:600; border:0; border-radius:10px; padding:10px 16px; background:var(--accent); color:#fff; cursor:pointer; margin:4px 8px 4px 0; }
button.secondary, label.secondary { background:transparent; color:var(--accent); border:1px solid var(--accent); }
button:disabled { opacity:.5; cursor:default; }
#drop { border:2px dashed var(--line); border-radius:14px; padding:40px 16px; text-align:center; color:var(--muted); }
#drop.over { border-color:var(--accent); color:var(--accent); }
#drop strong { display:block; color:var(--text); font-size:18px; margin-bottom:6px; }
.bar { height:6px; background:var(--line); border-radius:3px; overflow:hidden; margin:10px 0 4px; }
.bar > div { height:100%; width:0; background:var(--accent); transition:width .2s; }
#status { color:var(--muted); font-size:14px; min-height:20px; }
ul { list-style:none; margin:0; padding:0; max-height:320px; overflow:auto; }
li { padding:6px 0; border-top:1px solid var(--line); font-size:14px; display:flex; gap:8px; word-break:break-all; }
li .s { flex:none; width:18px; }
.ok { color:var(--ok); } .bad { color:var(--bad); } .muted { color:var(--muted); }
.error { color:var(--bad); min-height:20px; margin-top:8px; }
.hidden { display:none; }
.card:has(ul:empty) { display:none; }
</style>
</head>
<body>
<main>
  <h1>Apex Hi-Res Player</h1>
  <p class="sub">Wi-Fi Transfer. Keep the Wi-Fi Transfer screen open on the iPhone while you send music.</p>

  <section id="login" class="card">
    <p>Enter the 4-digit code shown on the iPhone.</p>
    <form id="loginForm">
      <input id="code" class="code" inputmode="numeric" maxlength="4" autocomplete="off" autofocus>
      <button type="submit">Connect</button>
    </form>
    <div id="loginError" class="error"></div>
  </section>

  <section id="upload" class="hidden">
    <div class="card">
      <div id="drop">
        <strong>Drop music files or whole folders here</strong>
        Folders keep their structure (Artist / Album / songs). FLAC, ALAC, WAV, AIFF, DSF, DFF, APE, WavPack, MP3, AAC, Opus, plus .cue, .lrc and cover images.
      </div>
      <p>
        <label class="button">Choose Files<input id="files" type="file" multiple hidden></label>
        <label class="button secondary">Choose Folder<input id="folder" type="file" webkitdirectory multiple hidden></label>
        <button id="stop" class="secondary" disabled>Stop</button>
      </p>
      <div class="bar"><div id="fileBar"></div></div>
      <div class="bar"><div id="allBar"></div></div>
      <div id="status">Ready.</div>
    </div>
    <div class="card">
      <ul id="list"></ul>
    </div>
  </section>
</main>
<script>
(function () {
  var code = sessionStorage.getItem('hrpCode') || '';
  var queue = [], busy = false, stopRequested = false, current = null;
  var doneCount = 0, totalCount = 0, sentBytes = 0, totalBytes = 0, savedCount = 0, haveCount = 0, otherCount = 0;
  var $ = function (id) { return document.getElementById(id); };

  function show(loggedIn) {
    $('login').classList.toggle('hidden', loggedIn);
    $('upload').classList.toggle('hidden', !loggedIn);
  }

  function check(c) {
    return fetch('/check', { headers: { 'X-Code': c }, cache: 'no-store' }).then(function (r) { return r.ok; })
      .catch(function () { return false; });
  }

  $('loginForm').addEventListener('submit', function (e) {
    e.preventDefault();
    var c = $('code').value.trim();
    $('loginError').textContent = '';
    check(c).then(function (ok) {
      if (ok) { code = c; sessionStorage.setItem('hrpCode', c); show(true); }
      else { $('loginError').textContent = 'That code didn’t work. Check the iPhone screen (the code changes after 10 wrong tries).'; }
    });
  });

  if (code) { check(code).then(function (ok) { show(ok); if (!ok) sessionStorage.removeItem('hrpCode'); }); }

  function addRow(symbol, cls, text) {
    var li = document.createElement('li');
    var s = document.createElement('span'); s.className = 's ' + cls; s.textContent = symbol;
    var t = document.createElement('span'); t.textContent = text;
    li.appendChild(s); li.appendChild(t);
    $('list').insertBefore(li, $('list').firstChild);
  }

  function enqueue(items) {
    var added = 0;
    items.forEach(function (it) {
      var name = it.path.split('/').pop();
      if (name.charAt(0) === '.') return;
      queue.push(it); totalCount++; totalBytes += it.file.size; added++;
    });
    if (added && !busy) run();
    updateStatus();
  }

  function updateStatus() {
    if (busy && current) {
      $('status').textContent = 'Sending ' + (doneCount + 1) + ' of ' + totalCount + ': ' + current.path;
    }
    $('allBar').style.width = (totalBytes ? Math.min(100, 100 * sentBytes / totalBytes) : 0) + '%';
  }

  // Asks the iPhone first, so files it already has (or can't use) are not sent at all.
  function prepare(item) {
    return fetch('/prepare', { method: 'POST', cache: 'no-store',
      headers: { 'X-Code': code, 'X-Path': encodeURIComponent(item.path), 'X-Size': String(item.file.size) } })
      .then(function (r) {
        return r.text().then(function (t) {
          var j = {}; try { j = JSON.parse(t); } catch (e) {}
          return { status: r.status, result: j.result, message: j.message || t };
        });
      })
      .catch(function () { return { status: 0, result: 'error', message: 'connection lost' }; });
  }

  function send(item) {
    current = item;
    updateStatus();
    return prepare(item).then(function (p) {
      if (p.result !== 'ok' || stopRequested) return p.result === 'ok' ? { result: 'stopped' } : p;
      return upload(item);
    });
  }

  function upload(item) {
    return new Promise(function (resolve) {
      var x = new XMLHttpRequest();
      current = item; item.xhr = x;
      x.open('POST', '/upload');
      x.setRequestHeader('X-Code', code);
      x.setRequestHeader('X-Path', encodeURIComponent(item.path));
      x.upload.onprogress = function (e) {
        if (e.lengthComputable) {
          $('fileBar').style.width = (100 * e.loaded / e.total) + '%';
          $('allBar').style.width = (totalBytes ? Math.min(100, 100 * (sentBytes + e.loaded) / totalBytes) : 0) + '%';
        }
      };
      x.onload = function () {
        var r = {}; try { r = JSON.parse(x.responseText); } catch (e) {}
        resolve({ status: x.status, result: r.result, message: r.message || x.responseText });
      };
      x.onerror = function () { resolve({ status: 0, result: 'error', message: 'connection lost' }); };
      x.onabort = function () { resolve({ status: 0, result: 'stopped', message: 'stopped' }); };
      $('fileBar').style.width = '0%';
      updateStatus();
      x.send(item.file);
    });
  }

  function run() {
    busy = true; stopRequested = false; $('stop').disabled = false;
    var next = function () {
      if (stopRequested || !queue.length) { return finish(); }
      var item = queue.shift();
      send(item).then(function (r) {
        sentBytes += item.file.size; doneCount++;
        if (r.status === 403) {
          addRow('×', 'bad', item.path + ' (wrong code: enter the new code from the iPhone)');
          sessionStorage.removeItem('hrpCode'); queue = []; show(false); return finish();
        }
        if (r.result === 'saved') savedCount++; else if (r.result === 'exists') haveCount++; else otherCount++;
        if (r.result === 'saved') addRow('✓', 'ok', item.path + (r.message && r.message !== item.path.split('/').pop() ? ' (saved as ' + r.message + ')' : ''));
        else if (r.result === 'exists') addRow('✓', 'muted', item.path + ' (already on the iPhone)');
        else if (r.result === 'skipped') addRow('–', 'muted', item.path + ' (skipped: ' + r.message + ')');
        else if (r.result === 'stopped') addRow('–', 'muted', item.path + ' (stopped)');
        else addRow('×', 'bad', item.path + ' (' + (r.message || 'failed') + ')');
        next();
      });
    };
    next();
  }

  function finish() {
    busy = false; current = null; $('stop').disabled = true; $('fileBar').style.width = '0%';
    var left = queue.length; queue = [];
    var parts = [savedCount + ' sent'];
    if (haveCount) parts.push(haveCount + ' already on the iPhone');
    if (otherCount) parts.push(otherCount + ' skipped or failed');
    if (left) parts.push(left + ' not sent');
    $('status').textContent = (stopRequested ? 'Stopped. ' : 'Done. ') + parts.join(', ') + '.' + (savedCount ? ' The iPhone adds them to the library now.' : '');
    fetch('/done', { method: 'POST', headers: { 'X-Code': code } }).catch(function () {});
    doneCount = 0; totalCount = 0; sentBytes = 0; totalBytes = 0; savedCount = 0; haveCount = 0; otherCount = 0;
    $('allBar').style.width = '100%';
  }

  $('stop').addEventListener('click', function () {
    stopRequested = true;
    if (current && current.xhr) current.xhr.abort();
  });

  function fromInput(input) {
    var items = [];
    for (var i = 0; i < input.files.length; i++) {
      var f = input.files[i];
      items.push({ file: f, path: f.webkitRelativePath || f.name });
    }
    input.value = '';
    enqueue(items);
  }
  $('files').addEventListener('change', function () { fromInput(this); });
  $('folder').addEventListener('change', function () { fromInput(this); });

  function walk(entry, prefix, out) {
    return new Promise(function (resolve) {
      if (entry.isFile) {
        entry.file(function (f) { out.push({ file: f, path: prefix + f.name }); resolve(); }, function () { resolve(); });
      } else if (entry.isDirectory) {
        var reader = entry.createReader(), all = [];
        var read = function () {
          reader.readEntries(function (batch) {
            if (!batch.length) {
              var p = Promise.resolve();
              all.forEach(function (e) { p = p.then(function () { return walk(e, prefix + entry.name + '/', out); }); });
              p.then(resolve);
            } else { all = all.concat(Array.prototype.slice.call(batch)); read(); }
          }, function () { resolve(); });
        };
        read();
      } else { resolve(); }
    });
  }

  var drop = $('drop');
  ['dragenter', 'dragover'].forEach(function (t) {
    document.addEventListener(t, function (e) { e.preventDefault(); drop.classList.add('over'); });
  });
  ['dragleave', 'drop'].forEach(function (t) {
    document.addEventListener(t, function (e) { e.preventDefault(); if (t === 'drop' || e.target === drop) drop.classList.remove('over'); });
  });
  document.addEventListener('drop', function (e) {
    var items = e.dataTransfer.items, out = [], jobs = [];
    if (items && items.length && items[0].webkitGetAsEntry) {
      for (var i = 0; i < items.length; i++) {
        var entry = items[i].webkitGetAsEntry();
        if (entry) jobs.push(walk(entry, '', out));
      }
      Promise.all(jobs).then(function () { enqueue(out); });
    } else {
      var files = e.dataTransfer.files;
      for (var j = 0; j < files.length; j++) out.push({ file: files[j], path: files[j].name });
      enqueue(out);
    }
  });
})();
</script>
</body>
</html>
"""#
}
