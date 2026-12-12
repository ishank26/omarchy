import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons as Commons
import "MenuModel.js" as MenuModel

// The launcher's client for lumen-search, Omarchy's optional local index of the
// user's files and passages.
//
// The worker speaks NDJSON (`lumen-search stdio`), one compact JSON object per
// line in, one per line out. This file owns all of that: finding the binary,
// the process and its stdin, the two lanes, the request bookkeeping that tells
// a late answer from a current one, the preview, and the one place a Lumen row
// is ever acted on. Menu.qml keeps its own search, its rows and its keys, and
// asks this client to draw the extra section.
//
// Nothing here costs anything when file search is off: that is the default, and
// an off switch means no probe, no process and no query.
Item {
  id: lumen

  // The menu this client answers for. Read for the query, the rows and whether
  // the menu is open, and asked for a redraw when hits arrive.
  property var host: null

  // Every piece of state this client keeps, in one place, grouped by what it is
  // about: the protocol below reads better than a jump between scattered
  // declarations does.

  // The opt-in: the flag file `omarchy-toggle file-search` writes, and the
  // environment override the tests use.
  property bool toggleOn: false
  readonly property bool enabled: lumen.toggleOn || Quickshell.env("OMARCHY_FILE_SEARCH") === "1"
  property string togglePath: Quickshell.env("HOME") + "/.local/state/omarchy/toggles/file-search"

  // The binary, resolved from PATH once per session and again whenever the
  // toggle goes on.
  property string bin: ""
  property var probeQueue: []
  property bool probed: false
  readonly property bool available: lumen.enabled && lumen.bin.length > 0

  // The worker: how many times this open replaced one that died on it, and the
  // requests that could not be written to it yet.
  property int restarts: 0
  property var outbox: []

  // The query the worker was last asked about, and the generation it belongs
  // to. A request remembers the generation it was made in, so an answer from an
  // older one belongs to a query the user has already left.
  property string query: ""
  property string sentFor: ""
  property int generation: 0
  property int serial: 0
  property var pending: ({})
  // An act outlives the query that asked for it -- the menu closes the moment
  // one is sent -- so a refusal still has something to arrive into.
  property var acts: ({})
  property int keywordSerial: 0
  property int semanticSerial: 0
  property bool semanticDone: false

  // What the two lanes have answered for the current query.
  property var keywordHits: []
  property var semanticHits: []
  property var hits: []
  property var hitsByItem: ({})
  property string semantic: "disabled"
  property bool filesOnly: false
  property bool indexMissing: false

  // What the worker refused, said out loud for a moment.
  property string errorNotice: ""

  // The preview: the row it belongs to, and what the worker said about it.
  property bool previewOpen: false
  property string previewItem: ""
  property var preview: ({})

  // The value this menu already put on the clipboard for the act it sent.
  property string localCopy: ""

  visible: false
  width: 0
  height: 0

  // ------------------------------------------------------------- the opt-in
  //
  // File search is off unless the user turns it on. `file-search` is a flag
  // file in the toggles directory -- exactly the one `omarchy-toggle
  // file-search` writes -- so an install with lumen-search on PATH still spawns
  // nothing at all until the flag is there.
  //
  // The flag is read by a probe rather than a FileView because "off" is the
  // file not existing yet, and a FileView cannot watch a path that is not
  // there. The *directory* is watched instead, as the bar watches its own flag,
  // and every open re-reads it too, so a flag flipped while the watcher was
  // quiet still takes effect without a shell restart.

  // `test` rather than a shell: the flag is one stat, and a bash startup on the
  // menu's own open path is a cost the launcher does not have to pay.
  Process {
    id: toggleProbe
    running: false
    command: ["test", "-f", lumen.togglePath]
    onExited: function(exitCode) {
      var on = exitCode === 0
      if (on === lumen.toggleOn) return
      lumen.noteToggle(on)
    }
  }

  FileView {
    path: Quickshell.env("HOME") + "/.local/state/omarchy/toggles"
    watchChanges: true
    printErrors: false
    onFileChanged: lumen.probeToggle(true)
  }

  // Turning the toggle on mid-session has to work as well as turning it off:
  // the binary is probed again (the startup probe may well have run before
  // lumen-search was installed) and a worker starts if the menu is open.
  function noteToggle(on) {
    lumen.toggleOn = on
    if (!on) {
      lumen.stop()
      if (lumen.host && lumen.host.opened) lumen.host.rebuildDisplay()
      return
    }
    lumen.probeBin()
    lumen.resume()
  }

  // What to do once there may be a binary where there was none: probe, start,
  // and answer the query that is already typed. Without this the first search
  // of a session can be dropped in the moment between the toggle landing and
  // the PATH walk finding the binary.
  function resume() {
    if (!lumen.host || !lumen.host.opened || lumen.host.dmenuActive) return
    if (lumen.available) lumen.ensureWorker()
    lumen.host.rebuildDisplay()
    if (lumen.planFor(lumen.host.filterText).active) lumen.refresh(lumen.host.filterText)
  }

  // One stat, but not one per keystroke-and-open: a reopen within the same
  // second is answered by the probe already made.
  property double lastToggleProbe: 0

  function probeToggle(force) {
    if (toggleProbe.running) return
    var now = Date.now()
    // The watch already proves something changed in the directory, so only the
    // re-read on open is worth holding back.
    if (force !== true && now - lumen.lastToggleProbe < 1000) return
    lumen.lastToggleProbe = now
    toggleProbe.running = true
  }

  // ------------------------------------------------------------- the binary
  //
  // Presence is resolved without starting anything: one FileView is pointed at
  // one candidate path per PATH entry in turn (a stat, never a fork) and the
  // walk stops at the first hit. OMARCHY_LUMEN_BIN names the binary outright,
  // which is how the tests drive a stand-in worker from a scratch directory.

  function probeBin() {
    var override = String(Quickshell.env("OMARCHY_LUMEN_BIN") || "")
    if (override) {
      lumen.bin = override
      lumen.probed = true
      return
    }
    lumen.probed = true
    lumen.probeQueue = lumen.probeCandidates(Quickshell.env("PATH"))
    lumen.probeNext()
  }

  // One candidate per directory however often PATH names it. The walk moves by
  // re-pointing one FileView at the next path, so handing it the path it is
  // already on is a no-op that never answers, and a duplicate ahead of the real
  // binary would stall discovery there for good.
  function probeCandidates(pathString) {
    var dirs = String(pathString || "").split(":")
    var queue = []
    var seen = ({})
    for (var i = 0; i < dirs.length; i++) {
      var dir = dirs[i].replace(/\/+$/, "")
      if (!dir || seen[dir] === true) continue
      seen[dir] = true
      queue.push(dir + "/lumen-search")
    }
    return queue
  }

  // The walk moves on the following turn of the event loop, never from inside
  // this one: re-pointing the view while its own stat is still finishing drops
  // the new read, and the walk would stop there with every directory after it
  // unvisited.
  function probeNext() {
    if (lumen.probeQueue.length === 0) return
    var next = lumen.probeQueue[0]
    lumen.probeQueue = lumen.probeQueue.slice(1)
    lumenProbe.path = next
  }

  function probeAnswered(path) {
    lumen.bin = String(path || "")
    lumen.probeQueue = []
    lumen.resume()
  }

  Component.onCompleted: lumen.probeToggle()

  FileView {
    id: lumenProbe
    path: ""
    watchChanges: false
    printErrors: false
    onLoaded: lumen.probeAnswered(lumenProbe.path)
    onLoadFailed: Qt.callLater(lumen.probeNext)
  }

  // ------------------------------------------------------------ the process
  //
  // One worker per open, and only for the menu's own opens: dmenu and the
  // keybinding list are other programs' surfaces and never ask it anything.
  function start() {
    if (lumen.host && lumen.host.dmenuActive) return
    lumen.restarts = 0
    lumen.probeToggle()
    // Off means off: no PATH walk, no process, nothing to clean up.
    if (!lumen.enabled) return
    if (!lumen.probed) lumen.probeBin()
    if (!lumen.available) return
    if (worker.running) {
      if (worker.stdinEnabled) {
        // The last open's worker is still up and still ours: keep it, and let
        // the close that was about to happen not happen.
        closeTimer.stop()
        return
      }
      // A worker from the previous open has had its stdin closed and is on its
      // way out. Nothing can reopen that pipe, so it is stopped outright and
      // the outbox replays this open's first request as soon as its
      // replacement is up -- the query is never silently dropped.
      worker.running = false
      return
    }
    lumen.ensureWorker()
  }

  function ensureWorker() {
    if (!lumen.available) return false
    if (worker.running) return worker.stdinEnabled
    worker.command = [lumen.bin, "stdio"]
    worker.stdinEnabled = true
    worker.running = true
    lumen.flushOutbox()
    return true
  }

  // Closing stdin is the whole shutdown protocol: the worker exits on EOF, so
  // an idle shell holds none of its memory. Everything a reply could still land
  // in is dropped first.
  function stop() {
    lumen.drop()
    lumen.previewOpen = false
    lumen.localCopy = ""
    if (!worker.running) return
    // An act is written on the same turn the menu closes, and the close is what
    // ends the worker: giving that write a moment to land is the difference
    // between the file opening and the request being lost in a pipe that was
    // closed underneath it.
    if (worker.stdinEnabled) closeTimer.restart()
    else worker.running = false
  }

  Timer {
    id: closeTimer
    interval: 120
    repeat: false
    onTriggered: if (worker.stdinEnabled) worker.stdinEnabled = false
  }

  Process {
    id: worker
    stdinEnabled: false
    running: false
    stdout: SplitParser {
      onRead: function(data) { lumen.onLine(data) }
    }
    onExited: {
      // Whatever the worker was asked dies with it: none of those answers can
      // arrive now, so their ids are forgotten along with the preview they
      // belonged to.
      lumen.pending = ({})
      lumen.outbox = []
      lumen.keywordSerial = 0
      lumen.semanticSerial = 0
      lumen.sentFor = ""
      lumen.previewOpen = false
      lumen.restarts += 1

      if (!lumen.host || !lumen.host.opened || lumen.host.dmenuActive || lumen.restarts > 3) {
        lumen.drop()
        return
      }
      // The menu is still open, so the query on screen is asked again of the
      // replacement worker rather than left half-answered -- and never more
      // than a few times, so a worker that dies on every start cannot spin.
      lumen.ensureWorker()
      if (lumen.planFor(lumen.host.filterText, false).active) lumen.refresh(lumen.host.filterText)
      else lumen.host.rebuildDisplay()
    }
  }

  // ------------------------------------------------------------ the query
  //
  // `query` is the text the worker was last asked about, `generation` counts how
  // many times it has changed, and every request remembers the generation it
  // was made in. An answer from an older generation belongs to a query the user
  // has already moved past and is thrown away, whichever lane it came from.

  // "?" or "/" first is the user asking for files rather than the menu, so it
  // is stripped before the worker sees it and the menu steps out of the way:
  // "/" is files only, "?" lets quick links through too.
  function planFor(raw, withMenuAnswer) {
    var whole = String(raw || "").trim()
    var text = whole
    var explicit = false
    var files = false
    if (text.length > 0 && (text.charAt(0) === "?" || text.charAt(0) === "/")) {
      explicit = true
      files = text.charAt(0) === "/"
      text = text.slice(1).trim()
    }
    if (!text) return { active: false, text: "", filesOnly: files, explicit: explicit }
    if (!explicit) {
      if (whole.length < 3) return { active: false, text: "", filesOnly: false, explicit: false }
      // A sum answers itself. Offering files under a spotless "= 1605.8" would
      // be noise, so the implicit search steps aside for arithmetic.
      if (typeof MenuModel.evaluateCalc === "function" && MenuModel.evaluateCalc(whole) !== null) return { active: false, text: "", filesOnly: false, explicit: false }
      // Whether the menu already answered is a question about the rows this
      // query produced, so it is only asked once those rows exist: before the
      // list is rebuilt the rows on screen belong to the last query.
      if (withMenuAnswer !== false && lumen.menuMatchCount() >= 4)
        return { active: false, text: "", filesOnly: false, explicit: false }
    }
    return { active: true, text: text, filesOnly: files, explicit: explicit }
  }

  // How many of the rows above the divider are answers the menu found itself.
  function menuMatchCount() {
    var rows = lumen.host ? lumen.host.displayRows : []
    var count = 0
    for (var i = 0; i < rows.length; i++) {
      if (rows[i].section === "lumen" || rows[i].kind === "calc") continue
      count += 1
    }
    return count
  }

  function keyFor(plan) {
    return plan.text + "|" + (plan.filesOnly ? "files" : "all")
  }

  // Called before the list is rebuilt for a new query. Everything the last
  // query produced -- both lanes, the merged list, the preview and every
  // request still in flight -- belongs to a query the user has left behind, and
  // is invalidated here rather than by whichever lane happens to answer next.
  function beginQuery(raw) {
    var plan = lumen.planFor(raw, false)
    lumen.filesOnly = plan.filesOnly
    if (lumen.keyFor(plan) === lumen.sentFor) return plan

    lumen.generation += 1
    lumen.pending = ({})
    lumen.sentFor = ""
    lumen.query = plan.text
    lumen.keywordSerial = 0
    lumen.semanticSerial = 0
    lumen.keywordHits = []
    lumen.semanticHits = []
    lumen.hits = []
    lumen.hitsByItem = ({})
    lumen.indexMissing = false
    lumen.semantic = "disabled"
    lumen.semanticDone = false
    lumen.previewOpen = false
    lumen.previewItem = ""
    lumen.preview = ({})
    return plan
  }


  // Lane 1 goes out with the keystroke. Lane 2 waits for the typing to stop and
  // runs only once the worker has said its vectors are ready, since a semantic
  // pass over an index that is still warming answers nothing.
  function refresh(raw) {
    var plan = lumen.planFor(raw)
    if (!lumen.available || !lumen.host || !lumen.host.opened || lumen.host.dmenuActive || !plan.active) {
      lumen.drop()
      return
    }
    var key = lumen.keyFor(plan)
    if (lumen.sentFor === key) return
    lumen.sentFor = key
    lumen.sendSearch(plan, true)
    semanticTimer.restart()
  }

  function sendSearch(plan, keyword) {
    var id = lumen.request({
      op: "search",
      q: plan.text,
      keyword: keyword,
      limit: 6,
      kind: plan.filesOnly ? "files" : "files,quicklinks"
    })
    if (keyword) lumen.keywordSerial = id
    else lumen.semanticSerial = id
  }

  // Everything this client has produced for the current query, dropped when the
  // query stops meaning anything -- the menu closed, the section was asked for
  // nothing, or the worker died.
  function drop() {
    var had = lumen.hits.length > 0 || lumen.indexMissing
    lumen.generation += 1
    lumen.pending = ({})
    lumen.outbox = []
    lumen.sentFor = ""
    lumen.query = ""
    lumen.keywordSerial = 0
    lumen.semanticSerial = 0
    lumen.keywordHits = []
    lumen.semanticHits = []
    lumen.hits = []
    lumen.hitsByItem = ({})
    lumen.semantic = "disabled"
    lumen.semanticDone = false
    lumen.indexMissing = false
    lumen.previewOpen = false
    lumen.previewItem = ""
    lumen.preview = ({})
    // The notice and the rows it stood among are gone, so the list is redrawn
    // -- but only when there was something there to remove.
    if (had && lumen.host && lumen.host.opened && !lumen.host.dmenuActive) lumen.host.rebuildDisplay()
  }

  // One place where a line is written to the worker. A request made while the
  // previous worker is still exiting waits in the outbox instead of being
  // written into a closed pipe, and is replayed when its replacement is up.
  function request(body) {
    lumen.serial += 1
    var id = lumen.serial
    body.id = id
    var entry = { op: String(body.op || ""), gen: lumen.generation }
    lumen.pending[id] = entry
    if (entry.op === "act") lumen.acts[id] = entry
    // A request made while the previous worker is still exiting waits for its
    // replacement instead of being written into a closed pipe.
    if (!lumen.write(body)) {
      lumen.outbox.push(body)
      lumen.ensureWorker()
    }
    return id
  }

  function write(body) {
    if (!worker.running || !worker.stdinEnabled) return false
    worker.write(JSON.stringify(body) + "\n")
    return true
  }

  function flushOutbox() {
    if (lumen.outbox.length === 0) return
    var queued = lumen.outbox
    lumen.outbox = []
    var still = []
    for (var i = 0; i < queued.length; i++) {
      var entry = lumen.pending[queued[i].id]
      // A request from a query the user has since left is not worth sending.
      if (!entry || entry.gen !== lumen.generation) continue
      if (!lumen.write(queued[i])) still.push(queued[i])
    }
    if (still.length > 0) lumen.outbox = still
  }

  // A process is not writable the instant it is started, and the first query of
  // an open arrives in that same instant. Whatever could not be written waits
  // here until the pipe is up, rather than being dropped.
  Timer {
    id: outboxTimer
    interval: 40
    repeat: true
    running: lumen.outbox.length > 0 && worker.running && worker.stdinEnabled
    onTriggered: lumen.flushOutbox()
  }

  function forget(id) {
    var next = ({})
    for (var key in lumen.pending) {
      if (String(key) !== String(id)) next[key] = lumen.pending[key]
    }
    lumen.pending = next
  }

  // ------------------------------------------------------------ the answers
  //
  // Every answer is matched by its id, which is why an error that carries no
  // "op" -- the contract's one exception -- still lands, and why an answer to a
  // request this client has forgotten cannot be mistaken for a current one.
  function onLine(line) {
    var text = String(line || "").trim()
    if (!text) return

    var message = null
    try { message = JSON.parse(text) } catch (e) { return }
    if (!message || typeof message !== "object") return

    var id = Number(message.id)
    if (!isFinite(id) || id <= 0) return

    var entry = lumen.pending[id]
    if (!entry) {
      // An act is the one request whose answer outlives the query it was sent
      // with, because the menu is already gone by the time it arrives.
      entry = lumen.acts[id]
      if (!entry) return
      delete lumen.acts[id]
      if (message.ok !== true) lumen.fail(entry, message)
      else lumen.applyAct(message)
      return
    }
    lumen.forget(id)

    if (message.ok !== true) {
      lumen.fail(entry, message)
      return
    }
    if (entry.op === "search") lumen.applySearch(entry, message)
    else if (entry.op === "preview") lumen.applyPreview(entry, message)
    else if (entry.op === "act") lumen.applyAct(message)
  }

  function applySearch(entry, message) {
    if (!lumen.host || !lumen.host.opened) return
    if (entry.gen !== lumen.generation) return

    var keyword = Number(message.id) === lumen.keywordSerial
    var semanticLane = Number(message.id) === lumen.semanticSerial
    if (!keyword && !semanticLane) return
    if (message.semantic) lumen.semantic = String(message.semantic)

    var results = Array.isArray(message.results) ? message.results : []
    if (keyword) {
      lumen.keywordHits = results
      // The keyword lane is the authoritative list for this query, so a
      // semantic answer to an earlier lane cannot outlive it.
      lumen.semanticHits = []
      // Nothing found, with a reason of the worker's own: the index has not
      // been built yet, so the section offers to build it rather than staying
      // blank.
      lumen.indexMissing = results.length === 0 && lumen.saysIndexMissing(message)
      // Lane 2 may only run once the worker has said its vectors are ready, and
      // the keyword answer is where it says so. It is armed here rather than
      // only at keystroke time, so an index that finishes warming during the
      // query is still asked.
      if (lumen.semantic === "ready" && !lumen.semanticDone) semanticTimer.restart()
    } else {
      lumen.semanticHits = results
    }
    lumen.merge()
    if (lumen.host.opened && !lumen.host.dmenuActive) lumen.host.rebuildDisplay()
  }

  // An empty answer that names the index is the worker saying it has nothing to
  // search yet -- a fresh install before `omarchy-file-search build` has run --
  // rather than that the query matched nothing.
  function saysIndexMissing(message) {
    if (String(message.status || "") === "empty") return true
    return /index/i.test(String(message.message || ""))
  }

  // Keyword hits keep the worker's own ranking; semantic ones follow, and only
  // the ones the keyword lane did not already find. The list stays short: it
  // sits under the menu to add to it, not to replace it.
  function merge() {
    var merged = []
    var byItem = ({})
    var lanes = [lumen.keywordHits, lumen.semanticHits]

    for (var l = 0; l < lanes.length; l++) {
      var hits = Array.isArray(lanes[l]) ? lanes[l] : []
      for (var i = 0; i < hits.length && merged.length < 8; i++) {
        var hit = hits[i]
        if (!hit || typeof hit !== "object") continue
        var item = String(hit.item || "")
        if (!item || byItem[item]) continue
        byItem[item] = hit
        merged.push(hit)
      }
    }

    lumen.hits = merged
    lumen.hitsByItem = byItem
  }

  function fail(entry, message) {
    var reason = String(message.error || Commons.I18n.t("menu.lumenFailed"))
    console.warn("[lumen] " + entry.op + " refused: " + reason)
    // A preview that cannot be shown closes the pane it belonged to; the reason
    // is said out loud either way rather than dropped.
    if (entry.op === "preview") lumen.closePreview()
    lumen.noteError(reason)
  }

  function applyAct(message) {
    if (message.copied !== true) return
    var value = String(message.copy_value || "")
    if (!value || !lumen.host) return
    // The contract's single clipboard owner: the worker validates the copy and
    // hands back the exact string, and this menu is what writes it. A value it
    // already wrote -- the copy the user asked for, on its way to the same
    // place -- is not written twice.
    if (value === lumen.localCopy) return
    lumen.localCopy = ""
    lumen.host.copyText(value)
  }


  function noteError(text) {
    lumen.errorNotice = String(text || "")
    if (lumen.errorNotice) errorTimer.restart()
  }

  Timer {
    id: errorTimer
    interval: 4000
    repeat: false
    onTriggered: lumen.errorNotice = ""
  }

  // ------------------------------------------------------------ the preview
  //
  // The pane follows the row under the cursor, not the answer that happens to
  // arrive last: an answer for a row the cursor has left is dropped.
  function togglePreview() {
    var row = lumen.rowUnderCursor()
    if (!lumen.previewable(row)) return
    if (lumen.previewOpen) { lumen.closePreview(); return }
    lumen.openPreview(row)
  }

  function openPreview(row) {
    if (!lumen.previewable(row)) return
    lumen.previewOpen = true
    lumen.requestPreview(row)
  }

  function closePreview() {
    lumen.previewOpen = false
    lumen.previewItem = ""
    lumen.preview = ({})
  }

  function requestPreview(row) {
    var hit = row ? lumen.hitFor(row.itemId) : null
    if (!hit || hit.previewable !== true) { lumen.closePreview(); return }

    lumen.previewItem = String(hit.item || "")
    lumen.preview = ({
      item: lumen.previewItem,
      title: String(hit.title || ""),
      displayPath: String(hit.display_path || ""),
      matchKind: String(hit.match_kind || ""),
      snippet: "",
      sizeBytes: 0,
      mtimeUnix: 0,
      loaded: false
    })
    // The answer is recognised by the op it was asked with, by the generation
    // it was asked in, and by the item it names -- the row the cursor is on.
    lumen.request({
      op: "preview",
      item: lumen.previewItem,
      q: lumen.query
    })
  }

  function applyPreview(entry, message) {
    if (!lumen.previewOpen) return
    if (entry.gen !== lumen.generation) return
    // A preview that arrives for the row the cursor has left is a picture of
    // the wrong file.
    if (String(message.item || "") !== lumen.previewItem) return

    lumen.preview = ({
      item: lumen.previewItem,
      title: String(message.title || ""),
      path: String(message.path || ""),
      displayPath: String(message.display_path || ""),
      snippet: String(message.snippet || ""),
      sizeBytes: Number(message.size_bytes || 0),
      mtimeUnix: Number(message.mtime_unix || 0),
      encoding: String(message.encoding || ""),
      matchKind: String(message.match_kind || ""),
      loaded: true
    })
  }

  // The pane lives and dies with the row under the cursor: arrowing onto
  // another file asks for that one, and arrowing onto anything else puts the
  // card back to its own width.
  function syncPreview() {
    if (!lumen.previewOpen) return
    var row = lumen.rowUnderCursor()
    if (!lumen.previewable(row)) { lumen.closePreview(); return }
    var hit = lumen.hitFor(row.itemId)
    if (lumen.previewItem !== String(hit.item || "")) lumen.requestPreview(row)
  }

  // ------------------------------------------------------------ the rows
  //
  // Lumen hits are display rows like any other, so they scroll, section and
  // take the cursor exactly as menu rows do. Each one is identified by the hit
  // it stands for, never by its position: a reply that lands mid-list cannot
  // renumber a row out from under the cursor.
  function displayRows(calcResult) {
    var rows = []
    if (!lumen.available) return rows
    var plan = lumen.planFor(lumen.host ? lumen.host.filterText : "")
    if (!plan.active && lumen.hits.length === 0) return rows
    // Arithmetic answers itself: no rows under a sum it did not ask for.
    if (String(calcResult || "") !== "" && !plan.explicit) return rows

    for (var i = 0; i < lumen.hits.length; i++) {
      var hit = lumen.hits[i]
      var item = String(hit.item || "")
      rows.push({
        itemId: "lumen:" + item,
        lumenItem: item,
        disabled: false,
        kind: "lumen",
        icon: "",
        iconFont: "",
        appIcon: "",
        appId: "",
        label: String(hit.title || item),
        target: "",
        // The filename gets the first line to itself; where it lives is the
        // second one, with the worker's excerpt when there is no directory to
        // name.
        detail: String(hit.display_path || hit.subtitle || ""),
        path: "",
        childCount: 0,
        action: "",
        provider: "",
        score: i,
        section: "lumen"
      })
    }

    // The index has never been built, so the section offers to build it instead
    // of sitting empty: the row is a real row the cursor can take.
    if (lumen.indexMissing) rows.push(lumen.setupRow(rows.length))
    return rows
  }

  function setupRow(score) {
    return {
      itemId: "lumen.setup",
      lumenItem: "",
      setup: true,
      disabled: false,
      kind: "lumen",
      icon: "",
      iconFont: "",
      appIcon: "",
      appId: "",
      label: Commons.I18n.t("menu.lumenSetup"),
      target: "",
      detail: Commons.I18n.t("menu.lumenSetupDetail"),
      path: "",
      childCount: 0,
      action: "",
      provider: "",
      score: score,
      section: "lumen"
    }
  }

  function hitFor(itemId) {
    var id = String(itemId || "")
    if (id.indexOf("lumen:") !== 0) return null
    return lumen.hitsByItem[id.substring(6)] || null
  }

  // Named by its id rather than by a field: the row the cursor holds arrives
  // from the list model, which carries only the roles it was handed.
  function isSetupRow(row) {
    return !!(row && String(row.itemId) === "lumen.setup")
  }

  function rowUnderCursor() {
    if (!lumen.host || lumen.host.dmenuActive || !lumen.host.cursorActive) return null
    var rows = lumen.host.displayRows
    var index = lumen.host.selectedIndex
    if (index < 0 || index >= rows.length) return null
    return rows[index].kind === "lumen" ? rows[index] : null
  }

  // A file row is the only kind with something to preview, a path to copy and
  // keys of its own: a quick link has neither, and the setup row has nothing to
  // say until it has an index.
  function isFile(row) {
    var hit = row ? lumen.hitFor(row.itemId) : null
    return !!(hit && String(hit.kind || "") === "file")
  }

  function previewable(row) {
    var hit = row ? lumen.hitFor(row.itemId) : null
    return !!(hit && hit.previewable === true)
  }

  readonly property bool hintVisible: isFile(lumen.rowUnderCursor())

  // The one line under the list: the keys a Lumen row answers to, or the reason
  // the worker refused the last thing asked of it.
  readonly property bool footerVisible: lumen.hintVisible || lumen.errorNotice.length > 0
  readonly property string footerText: lumen.errorNotice.length > 0
    ? lumen.errorNotice
    : Commons.I18n.t("menu.lumenActions")

  // ------------------------------------------------------------ the actions
  //
  // What the worker said a hit answers to. A quick link, for one, opens and
  // copies but has nothing to reveal, so every key asks before it acts. A hit
  // that names no actions at all is a file hit from a worker that predates the
  // field, and keeps the three it always answered to.
  function actionsFor(hit) {
    var list = hit && Array.isArray(hit.actions) ? hit.actions : []
    var actions = []
    for (var i = 0; i < list.length; i++) {
      var name = String(list[i] || "")
      if (name) actions.push(name)
    }
    return actions.length > 0 ? actions : ["open", "reveal", "copy_path"]
  }

  function supports(hit, action) {
    return lumen.actionsFor(hit).indexOf(action) >= 0
  }

  function primaryAction(hit) {
    var actions = lumen.actionsFor(hit)
    if (actions.indexOf("open") >= 0) return "open"
    if (actions.indexOf("run") >= 0) return "run"
    if (actions.indexOf("copy") >= 0) return "copy"
    return actions[0]
  }

  // The one path every way of choosing a Lumen row goes through: Enter, a
  // click, and Ctrl+Enter or Ctrl+click for the reveal. Modifiers say which.
  function activate(row, modifiers) {
    if (!row) return false
    if (lumen.isSetupRow(row)) { lumen.setUp(); return true }
    if (modifiers & Qt.ControlModifier) return lumen.reveal(row)
    var hit = lumen.hitFor(row.itemId)
    var action = lumen.primaryAction(hit)
    if (!action) return false
    lumen.act(row, action)
    return true
  }

  // Ctrl+Enter reveals in Folio, but only where the hit says it can: a quick
  // link that cannot be revealed keeps the menu open, instead of closing on an
  // act that could never have worked.
  function reveal(row) {
    var hit = row ? lumen.hitFor(row.itemId) : null
    if (!hit || !lumen.supports(hit, "reveal")) return false
    lumen.act(row, "reveal")
    return true
  }

  // Ctrl+Shift+C: the hit copies what it calls a copy, and this menu puts the
  // same value on the clipboard itself, since the worker is on its way out.
  // The value is always the hit's own copy_value -- a quick link's URL, never
  // its title -- because that is the only string the contract says to copy.
  function copyRow(row) {
    var hit = row ? lumen.hitFor(row.itemId) : null
    if (!hit) return false

    var action = ""
    var value = ""
    if (lumen.supports(hit, "copy_path")) {
      action = "copy_path"
      value = String(hit.copy_value || hit.path || "")
    } else if (lumen.supports(hit, "copy")) {
      action = "copy"
      value = String(hit.copy_value || "")
    }
    if (!action || !value) return false

    lumen.localCopy = value
    if (lumen.host) lumen.host.copyText(value)
    lumen.act(row, action)
    return true
  }


  // The worker is asked to act and the menu closes on the same turn: the act
  // line is written before stdin is closed, so the file opens behind a menu
  // that is already gone.
  function act(row, action) {
    var hit = row ? lumen.hitFor(row.itemId) : null
    if (!hit || !action) return
    lumen.request({ op: "act", item: hit.item, action: action })
    if (lumen.host) lumen.host.cancel()
  }

  // The setup row: the one thing to do about an index that does not exist yet
  // is build it, and that needs a terminal to show what will be indexed and to
  // say when it is done.
  function setUp() {
    Quickshell.execDetached([
      "omarchy-launch-floating-terminal-with-presentation",
      "omarchy-file-search setup"
    ])
    if (lumen.host) lumen.host.cancel()
  }

  // Lane 2's idle gate: 250ms after the last keystroke, and only once the
  // worker has said its vectors are ready.
  Timer {
    id: semanticTimer
    interval: 250
    repeat: false
    onTriggered: {
      if (!lumen.host || !lumen.host.opened || lumen.host.dmenuActive) return
      if (lumen.semantic !== "ready" || lumen.semanticDone) return
      if (!lumen.query) return
      var plan = lumen.planFor(lumen.host.filterText)
      if (!plan.active || plan.text !== lumen.query) return
      lumen.semanticDone = true
      lumen.sendSearch(plan, false)
    }
  }
}
