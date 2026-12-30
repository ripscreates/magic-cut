/* ES5 syntax and XMLHttpRequest keep the local UI usable in older HTML5 browsers. */
(function () {
  "use strict";
  var byId = function (id) { return document.getElementById(id); };
  var token = document.querySelector('meta[name="magic-cut-token"]').content;
  var albums = [], analysisId = null, current = 0, activeJob = null, busy = false, previewTimer = null;
  var inputs = ["audioFiles", "listFiles", "artFile", "threshold", "gap"];

  function status(message) { byId("status").textContent = message; }
  function setBusy(value) {
    busy = value;
    inputs.forEach(function (id) { byId(id).disabled = value; });
    byId("titles").disabled = value;
    byId("analyze").disabled = value;
    byId("export").disabled = value || !analysisId;
    byId("albumSelect").disabled = value;
    byId("addCut").disabled = value;
    byId("cancel").hidden = !value || !activeJob;
    byId("progress").hidden = !value;
  }
  function reset() {
    analysisId = null; albums = []; current = 0;
    byId("review").hidden = true;
    byId("download").hidden = true;
    stopPreview();
    setBusy(false);
    status("Ready to analyze.");
  }
  function request(method, path, data, done, progress) {
    var xhr = new XMLHttpRequest();
    xhr.open(method, path, true);
    if (method === "POST") { xhr.setRequestHeader("X-Magic-Cut-Token", token); }
    if (data && !(data instanceof File)) { xhr.setRequestHeader("Content-Type", "application/json"); }
    if (progress && xhr.upload) { xhr.upload.onprogress = progress; }
    xhr.onload = function () {
      var response;
      try { response = JSON.parse(xhr.responseText); } catch (ignore) { done(new Error("Invalid server response.")); return; }
      if (xhr.status < 200 || xhr.status >= 300) { done(new Error(response.error || "Request failed.")); return; }
      done(null, response);
    };
    xhr.onerror = function () { done(new Error("Cannot reach the local server.")); };
    xhr.send(data instanceof File ? data : (data ? JSON.stringify(data) : null));
  }
  function post(path, data, done) { request("POST", path, data, done); }
  function stem(name) { return name.replace(/\.[^.]*$/, "").toLowerCase(); }
  function fail(error) {
    activeJob = null; setBusy(false); status(error.message || String(error));
  }
  function files(id) {
    var result = [], list = byId(id).files, i;
    for (i = 0; i < list.length; i += 1) { result.push(list[i]); }
    return result;
  }
  function poll(id, done) {
    activeJob = id; setBusy(true);
    function check() {
      request("GET", "/status?id=" + encodeURIComponent(id) + "&token=" + encodeURIComponent(token), null, function (err, job) {
        if (err) { fail(err); return; }
        status(job.message);
        byId("progress").value = job.progress;
        if (job.state === "running") { window.setTimeout(check, 650); return; }
        activeJob = null; setBusy(false);
        if (job.state !== "done") { status(job.message || job.state); return; }
        done(job.result);
      });
    }
    check();
  }
  function upload(file, kind, done) {
    var path = "/upload?kind=" + kind + "&name=" + encodeURIComponent(file.name);
    request("POST", path, file, done, function (event) {
      if (event.lengthComputable) { byId("progress").value = event.loaded / event.total; }
    });
  }
  function analyze() {
    var audio = files("audioFiles"), lists = files("listFiles"), art = files("artFile")[0];
    var threshold = Number(byId("threshold").value), gap = Number(byId("gap").value);
    var byStem = {}, sources = [], index = 0, tasks = [], artId = null, i;
    if (!audio.length) { status("Choose at least one MP3."); return; }
    if (!(threshold >= -90 && threshold <= -10 && gap >= 0.1 && gap <= 30)) {
      status("Check the silence settings."); return;
    }
    if (audio.length > 256) { status("Choose up to 256 albums per batch."); return; }
    for (i = 0; i < lists.length; i += 1) {
      if (Object.prototype.hasOwnProperty.call(byStem, "$" + stem(lists[i].name))) {
        status("Duplicate tracklist base names."); return;
      }
      byStem["$" + stem(lists[i].name)] = lists[i];
    }
    for (i = 0; i < audio.length; i += 1) {
      var list = byStem["$" + stem(audio[i].name)] || (audio.length === 1 && lists.length === 1 ? lists[0] : null);
      sources.push({audio: null, tracklist: null, artwork: null});
      tasks.push({file: audio[i], kind: "audio", target: sources[i], field: "audio"});
      if (list) { tasks.push({file: list, kind: "tracklist", target: sources[i], field: "tracklist"}); }
    }
    if (lists.length && tasks.filter(function (t) { return t.kind === "tracklist"; }).length !== lists.length) {
      status("Each batch tracklist must match an MP3 base name."); return;
    }
    if (art) { tasks.push({file: art, kind: "artwork"}); }
    reset(); setBusy(true);
    function next() {
      if (index === tasks.length) {
        sources.forEach(function (source) { source.artwork = artId; });
        status("Analyzing albums…");
        post("/analyze", {sources: sources, threshold: threshold, gap: gap}, function (err, result) {
          if (err) { fail(err); return; }
          poll(result.id, function (data) {
            analysisId = result.id;
            albums = data.albums.map(function (album) {
              album.rows = album.tracks.map(function (track) { return {time: formatTime(track.start), title: track.title}; });
              return album;
            });
            showAlbums(); setBusy(false);
            status("Analysis complete. Review cuts, then select Magic Cut.");
          });
        });
        return;
      }
      var task = tasks[index++];
      status("Loading " + task.file.name + " (" + index + "/" + tasks.length + ")");
      byId("progress").value = 0;
      upload(task.file, task.kind, function (err, result) {
        if (err) { fail(err); return; }
        if (task.target) { task.target[task.field] = result.id; } else { artId = result.id; }
        next();
      });
    }
    next();
  }
  function formatTime(seconds) {
    var ms = Math.round(seconds * 1000), h = Math.floor(ms / 3600000);
    var m = Math.floor(ms / 60000) % 60, s = Math.floor(ms / 1000) % 60;
    function pad(n, width) { var v = String(n); while (v.length < width) { v = "0" + v; } return v; }
    return (h ? h + ":" + pad(m, 2) : String(m)) + ":" + pad(s, 2) + "." + pad(ms % 1000, 3);
  }
  function parseTime(value) {
    var match = /^\s*(\d+):(\d{2})(?::(\d{2}))?(\.\d+)?\s*$/.exec(value);
    if (!match) { return NaN; }
    var a = Number(match[1]), b = Number(match[2]), c = match[3] === undefined ? null : Number(match[3]);
    var fraction = Number(match[4] || 0);
    if (b >= 60 && c !== null || (c === null ? b : c) >= 60) { return NaN; }
    return (c === null ? a * 60 + b : a * 3600 + b * 60 + c) + fraction;
  }
  function stopPreview() {
    var player = byId("player");
    if (previewTimer) { window.clearTimeout(previewTimer); previewTimer = null; }
    player.onloadedmetadata = null; player.pause(); player.removeAttribute("src"); player.load();
  }
  function preview(time) {
    if (!isFinite(time) || time < 0 || time >= albums[current].duration) { status("Enter a valid start time first."); return; }
    stopPreview();
    var player = byId("player");
    player.onloadedmetadata = function () {
      player.onloadedmetadata = null;
      player.currentTime = Math.max(0, time - 2);
      var playing = player.play();
      if (playing && playing.catch) { playing.catch(function () { status("Use the audio controls to start preview."); }); }
      previewTimer = window.setTimeout(function () { player.pause(); }, 6000);
    };
    player.src = "/audio?id=" + encodeURIComponent(albums[current].id) + "&token=" + encodeURIComponent(token);
    player.load();
  }
  function showAlbums() {
    var select = byId("albumSelect");
    select.innerHTML = "";
    albums.forEach(function (album, index) {
      var option = document.createElement("option");
      option.value = String(index); option.textContent = album.name; select.appendChild(option);
    });
    current = 0; byId("review").hidden = false; renderRows();
  }
  function makeButton(label, action) {
    var button = document.createElement("button");
    button.type = "button"; button.textContent = label; button.onclick = action; return button;
  }
  function renderRows() {
    var body = byId("rows"), album = albums[current];
    body.innerHTML = "";
    byId("reviewInfo").textContent = "Audio ends at " + formatTime(album.duration) +
      (album.has_tracklist ? ". Tracklist loaded." : ". Silence detection used; check every boundary.");
    album.rows.forEach(function (row, index) {
      var tr = document.createElement("tr"), number = document.createElement("td");
      var timeCell = document.createElement("td"), titleCell = document.createElement("td"), actions = document.createElement("td");
      var time = document.createElement("input"), title = document.createElement("input");
      number.textContent = String(index + 1);
      time.type = "text"; time.value = row.time; time.setAttribute("aria-label", "Start time " + (index + 1));
      title.type = "text"; title.value = row.title; title.setAttribute("aria-label", "Title " + (index + 1));
      time.oninput = time.onchange = function () { row.time = time.value; };
      title.oninput = title.onchange = function () { row.title = title.value; };
      timeCell.appendChild(time); titleCell.appendChild(title);
      actions.appendChild(makeButton("Play", function () { preview(parseTime(row.time)); }));
      actions.appendChild(makeButton("Remove", function () { album.rows.splice(index, 1); renderRows(); }));
      [number, timeCell, titleCell, actions].forEach(function (cell) { tr.appendChild(cell); });
      body.appendChild(tr);
    });
  }
  function exportCuts() {
    if (!analysisId) { return; }
    var edited = {}, missing = false, invalid = false;
    albums.forEach(function (album) {
      if (!album.has_tracklist) { missing = true; }
      var previous = -1;
      edited[album.id] = album.rows.map(function (row) {
        var start = parseTime(row.time), title = row.title.trim();
        if (!isFinite(start) || start < 0 || start >= album.duration || start <= previous || !title) { invalid = true; }
        previous = start;
        return {start: start, title: title};
      });
      if (!album.rows.length) { invalid = true; }
    });
    if (invalid) { status("Each album needs titled cuts in increasing time order within the audio."); return; }
    if (missing && !window.confirm("Some albums have no tracklist. Add a TXT first, or continue with the reviewed cuts?")) { return; }
    stopPreview(); byId("download").hidden = true; setBusy(true); status("Starting export…");
    post("/export", {analysis: analysisId, tracks: edited, titles: byId("titles").checked}, function (err, result) {
      if (err) { fail(err); return; }
      poll(result.id, function (data) {
        var link = byId("download");
        link.href = "/download?id=" + encodeURIComponent(result.id) + "&token=" + encodeURIComponent(token);
        link.hidden = false; status("Finished · " + data.count + " tracks. Download the ZIP.");
      });
    });
  }
  inputs.forEach(function (id) { byId(id).addEventListener("change", reset); });
  byId("albumSelect").onchange = function () { stopPreview(); current = Number(this.value); renderRows(); };
  byId("addCut").onclick = function () {
    var album = albums[current], rows = album.rows, last = rows.length ? parseTime(rows[rows.length - 1].time) : -10;
    var start = Math.min(isFinite(last) ? last + 10 : 0, Math.max(0, album.duration - 0.001));
    rows.push({time: formatTime(start), title: "Track " + (rows.length + 1)}); renderRows();
  };
  byId("analyze").onclick = analyze;
  byId("export").onclick = exportCuts;
  byId("cancel").onclick = function () {
    if (activeJob) {
      post("/cancel", {id: activeJob}, function (err) { if (err) { status(err.message); } else { status("Stopping…"); } });
    }
  };
}());
