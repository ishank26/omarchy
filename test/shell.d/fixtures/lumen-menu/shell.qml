import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons

// Drives the launcher's Lumen section against a stand-in `lumen-search stdio`
// worker that speaks the frozen NDJSON contract, so what is asserted here is
// what the real worker answers.
//
// Modes: `mock` runs with file search forced on, `path` runs with the worker
// found by walking PATH, `optin` starts with the `file-search` toggle off (no
// worker at all) and flips it on mid-run, and `absent` has no worker installed.
//
// Keys cannot be injected here: QtTest sends them to the window it can see, and
// the menu runs in a layer-shell overlay this process does not own. So each key
// is driven through the entry point it calls -- activateIndex for Enter and a
// click, copyRowText for Ctrl+Shift+C, the client's togglePreview for Tab --
// while the bindings themselves are read back from the source.
ShellRoot {
  id: root

  property var failures: []
  property var menu: null
  property string mode: Quickshell.env("LUMEN_TEST_MODE") || "mock"
  property string sourceText: ""
  property string togglePath: Quickshell.env("HOME") + "/.local/state/omarchy/toggles/file-search"
  property int tick: 0
  property int stage: 0
  property string firstItem: ""
  property string secondItem: ""
  property bool previewTried: false

  property var lumen: menu ? menu.lumen : null

  function check(cond, msg) { if (!cond) failures.push(String(msg)) }

  function finish() {
    poll.stop()
    result.setText(JSON.stringify({ ok: failures.length === 0, failures: failures }))
  }

  function findItem(item, name) {
    if (!item) return null
    if (item.objectName === name) return item
    if (item.contentItem) { var hit = findItem(item.contentItem, name); if (hit) return hit }
    var list = item.data || item.children || []
    for (var i = 0; i < list.length; i++) {
      if (list[i] === item || list[i] === item.contentItem) continue
      var found = findItem(list[i], name)
      if (found) return found
    }
    return null
  }

  function lumenRows() {
    var rows = root.menu ? root.menu.displayRows : []
    var hits = []
    for (var i = 0; i < rows.length; i++) if (rows[i].section === "lumen") hits.push(rows[i])
    return hits
  }

  function titles() {
    return root.lumenRows().map(function(row) { return String(row.label || "") })
  }

  function firstLumenIndex() {
    var rows = root.menu ? root.menu.displayRows : []
    for (var i = 0; i < rows.length; i++) if (rows[i].section === "lumen") return i
    return -1
  }

  function rowIndex(itemId) {
    var rows = root.menu ? root.menu.displayRows : []
    for (var i = 0; i < rows.length; i++) if (rows[i].itemId === itemId) return i
    return -1
  }

  // Puts the cursor on the first Lumen row, as arrowing onto it would.
  function focusLumen() {
    var at = root.firstLumenIndex()
    if (at < 0) return false
    root.menu.selectedIndex = at
    root.menu.cursorActive = true
    root.lumen.syncPreview()
    return true
  }

  function focusRow(itemId) {
    var at = root.rowIndex(itemId)
    if (at < 0) return false
    root.menu.selectedIndex = at
    root.menu.cursorActive = true
    root.lumen.syncPreview()
    return true
  }

  // Horizontal fit: a hint is one line the card must be able to draw whole, so
  // the text it lays out is never wider than the line it lays it out in. The
  // implicit width says how wide the text wants to be; once it has been elided,
  // contentWidth is only as wide as the line it was cut to.
  function checkHintFits(name, where) {
    var text = root.findItem(root.menu, name)
    if (!text) { root.check(false, "the " + where + " hint is in the tree"); return }
    root.check(text.visible && text.width > 0, "the " + where + " hint has a line to draw on")
    root.check(text.implicitWidth <= text.width,
      "the " + where + " hint fits as wide as it wants: " + text.implicitWidth + " <= " + text.width + " px")
    root.check(text.contentWidth <= text.width,
      "the " + where + " hint draws inside its line: " + text.contentWidth + " <= " + text.width + " px")
    root.check(String(text.text) !== "menu.lumenActions" && String(text.text) !== "menu.lumenPreviewActions",
      "the " + where + " hint is a translated line, not a key: " + text.text)
    root.check(text.textFormat === Text.PlainText, "the " + where + " hint is plain text")
  }

  QtObject {
    id: fakeShell
    property var appLibrary: null
    function summon() { return false }
    function hide() { return false }
    function toggle() { return false }
  }

  FileView { id: result; path: Quickshell.env("OMARCHY_QML_TEST_RESULT"); atomicWrites: true }
  FileView {
    id: menuSource
    path: Quickshell.env("OMARCHY_PATH") + "/shell/plugins/menu/Menu.qml"
    printErrors: false
    onLoaded: root.sourceText = text()
  }
  // The opt-in switch, flipped by the fixture exactly as `omarchy-toggle
  // file-search` would: the file appears, the shell's watch on the toggles
  // directory sees it, and the launcher starts working without a restart.
  Process {
    id: toggleWriter
    property string action: ""
    command: []
    onExited: root.check(true, "the toggle is written")
    function run(kind) {
      action = kind
      command = ["bash", "-c", kind === "on"
        ? "mkdir -p \"$(dirname \"$1\")\" && : > \"$1\""
        : "rm -f \"$1\"", "bash", root.togglePath]
      running = true
    }
  }

  Component.onCompleted: {
    var shellPath = Quickshell.env("OMARCHY_PATH")
    var comp = Qt.createComponent("file://" + shellPath + "/shell/plugins/menu/Menu.qml")
    if (comp.status !== Component.Ready) {
      check(false, "Menu.qml loads: " + comp.errorString())
      finish()
      return
    }
    menu = comp.createObject(root, { omarchyPath: shellPath, shell: fakeShell })
    if (!menu) {
      check(false, "Menu.qml instantiates")
      finish()
      return
    }

    // The PATH walk is a list of candidates, one per directory however often
    // PATH names it: a duplicate is a path the single FileView never leaves.
    var candidates = menu.lumen.probeCandidates("/one:/one/:/two:/one:/three")
    check(JSON.stringify(candidates) === JSON.stringify(["/one/lumen-search", "/two/lumen-search", "/three/lumen-search"]),
      "the PATH walk visits a directory once, however often PATH names it: " + JSON.stringify(candidates))
    check(menu.lumen.probeCandidates("").length === 0, "an empty PATH asks for no candidates")

    menu.open("{}")
    poll.start()
  }

  // One step per poll, so every wait is a stage boundary rather than a sleep in
  // the middle of a check.
  Timer {
    id: poll
    interval: 50
    repeat: true
    onTriggered: {
      root.tick += 1
      if (root.tick > 600) { root.check(false, "the menu answered in time, at stage " + root.stage); root.finish(); return }

      if (root.stage === 0) {
        if (!root.menu || !root.menu.rowsLoaded || root.menu.displayRows.length === 0) return

        if (root.mode === "absent") {
          // Nothing installed and the toggle on: the launcher is exactly what it
          // always was, with no worker and nothing to fail.
          root.check(!root.lumen.available, "no file search is offered without a worker")
          root.check(root.lumen.bin === "", "no binary was found for lumen-search")
          root.check(!root.lumen.previewOpen, "no preview is open without a worker")
          root.check(root.menu.displayRows.length > 0, "the menu still lists its own rows")
          root.finish()
          return
        }

        if (root.mode === "optin") {
          // The worker is on PATH and the index is there, but file search has
          // not been asked for: nothing may start until it is.
          root.check(!root.lumen.toggleOn, "the file-search toggle starts off")
          root.check(!root.lumen.enabled, "file search is off while the toggle is off")
          root.check(!root.lumen.available, "a worker on PATH is not used while the toggle is off")
          root.check(root.lumen.bin === "", "no binary is probed while the toggle is off")
          root.menu.setFilter("roof quote")
          root.stage = 40
          root.tick = 0
          return
        }

        root.check(root.lumen.enabled, "file search is enabled")
        if (root.mode === "path" && !root.lumen.available && root.tick < 120) return
        root.check(root.lumen.available, root.mode === "path"
          ? "the menu found lumen-search on PATH"
          : "the menu found lumen-search through OMARCHY_LUMEN_BIN")
        if (!root.lumen.available) { root.finish(); return }
        root.stage = 1
        root.menu.setFilter("roof quote")
        return
      }

      // ---------------------------------------------------------- opt-in
      if (root.stage === 40) {
        // A query typed with the toggle off: no rows, and nothing sent.
        if (root.titles().length !== 0) { root.check(false, "no files are offered while the toggle is off"); root.finish(); return }
        if (root.tick < 8) return
        root.check(!root.lumen.available, "still nothing while the toggle is off")
        toggleWriter.run("on")
        root.stage = 41
        root.tick = 0
        return
      }

      if (root.stage === 41) {
        // No shell restart, no reopening: the toggle alone starts it.
        if (!root.lumen.toggleOn && root.tick < 100) return
        root.check(root.lumen.toggleOn, "flipping the toggle on is seen without a restart")
        root.check(root.lumen.enabled, "file search follows the toggle")
        root.stage = 42
        root.tick = 0
        return
      }

      if (root.stage === 42) {
        // The PATH walk answers one candidate at a time, so the binary may be a
        // few stats behind the flag.
        if (!root.lumen.available && root.tick < 120) return
        root.check(root.lumen.available, "the worker is found once the toggle is on")
        if (!root.lumen.available) { root.finish(); return }
        // The query typed before the toggle is answered too, not dropped.
        if (root.titles().length < 3 && root.tick < 200) return
        root.check(root.titles().indexOf("Roof quote.md") >= 0,
          "the query typed before the toggle is answered afterwards: " + JSON.stringify(root.titles()))
        root.menu.cancel()
        root.stage = 16
        root.tick = 0
        return
      }

      // ---------------------------------------------------------- the section
      if (root.stage === 1) {
        var names = root.titles()
        if (names.length < 3) return
        root.check(names.indexOf("Roof quote.md") >= 0, "the keyword lane's hits are listed: " + JSON.stringify(names))
        root.check(names.indexOf("Passage about roofs") >= 0, "the semantic lane's hit joins them: " + JSON.stringify(names))
        root.check(names.indexOf("Roof index") >= 0, "both keyword hits are listed: " + JSON.stringify(names))

        var rows = root.menu.displayRows
        root.check(rows[rows.length - 1].section === "lumen", "the Lumen hits are the rows below the divider")
        root.check(root.menu.listHeight > root.menu.baseRowHeight, "the list reserves the divider's height")

        // A row is identified by the hit it stands for, never by its position.
        var first = root.lumenRows()[0]
        var hit = root.lumen.hitFor(first.itemId)
        root.check(!!hit, "a Lumen row carries the hit it stands for")
        root.check(String(first.itemId) !== "lumen.0" && String(first.itemId).indexOf("lumen:file:") === 0,
          "a Lumen row is named after its item, not its position: " + first.itemId)
        root.check(String(first.lumenItem) === String(hit.item), "a Lumen row pins the hit's own item: " + first.lumenItem)
        root.check(String(first.detail) === String(hit.display_path),
          "the row's second line is where the file lives: " + first.detail)
        root.firstItem = String(hit.item)

        if (root.mode === "path") {
          root.check(!!root.lumen.hitFor(root.lumenRows()[0].itemId), "a hit found through PATH carries its record")
          root.menu.cancel()
          root.stage = 16
          root.tick = 0
          return
        }
        root.stage = 2
        return
      }

      if (root.stage === 2) {
        if (!root.focusLumen()) { root.check(false, "a Lumen row can take the cursor"); root.finish(); return }
        root.check(root.lumen.hintVisible, "the keyboard hint shows on a focused file row")
        var footer = root.findItem(root.menu, "lumenHintFooter")
        root.check(!!footer && footer.visible && footer.height > 0, "the keyboard hint footer is laid out")
        root.check(!!footer && footer.y + footer.height <= footer.parent.height + 1, "the hint footer fits inside the card")
        root.check(root.menu.baseCardWidth <= 300 + 1, "the card is the menu's default width: " + root.menu.baseCardWidth)
        root.checkHintFits("lumenHintText", "keyboard")

        // The filename owns its line: no match badge and no path sit beside it.
        var list = root.findItem(root.menu, "resultList")
        root.check(!!list, "the row list is in the tree")
        if (!list) { root.finish(); return }
        list.forceLayout()
        var delegate = list.itemAtIndex(root.firstLumenIndex())
        if (!delegate) return
        var label = root.findItem(delegate, "rowLabel")
        root.check(!!label, "the Lumen row draws its label")
        if (label) {
          root.check(label.textFormat === Text.PlainText, "the Lumen label is rendered as plain text")
          root.check(String(label.text) === "Roof quote.md", "the row shows the hit's title: " + label.text)
          // Full width of the row's own line, less the insets: a pathway is not
          // allowed to eat the filename.
          root.check(label.width >= delegate.width - 2 * root.menu.contentMargin - Style.space(40),
            "the filename gets the whole line: " + label.width + " of " + delegate.width)
        }
        root.check(!root.findItem(delegate, "lumenBadge"), "the match kind is not in the list row")

        var tabBound = /Qt\.Key_Tab[\s\S]{0,400}?root\.lumen\.togglePreview\(\)/.test(root.sourceText)
        root.check(tabBound, "Tab is bound to the preview toggle")
        var clickBound = /onClicked:[\s\S]{0,400}?root\.activateIndex\(/.test(root.sourceText)
        root.check(clickBound, "a click runs the row through activateIndex()")

        var base = root.menu.baseCardWidth
        root.check(root.menu.cardWidth === base && root.menu.previewPaneWidth === 0,
          "a Lumen row costs the card nothing until the preview is asked for")
        root.lumen.togglePreview()
        root.check(root.lumen.previewOpen, "Tab opens the preview")
        root.check(root.menu.cardWidth === base + root.menu.previewPaneWidth + root.menu.previewGap,
          "the card widens by exactly the pane and its gap")
        root.check(Math.abs(root.menu.mainColumnWidth - (base - 2 * root.menu.contentMargin)) <= 8,
          "the list column keeps the card's own width, so no row reflows")
        root.stage = 3
        return
      }

      if (root.stage === 3) {
        var title = root.findItem(root.menu, "lumenPreviewTitle")
        var snippet = root.findItem(root.menu, "lumenPreviewSnippet")
        if (!title || !title.text || !snippet || !String(snippet.text).length) return
        root.check(String(title.text) === "Roof quote.md", "the preview names the focused file: " + title.text)
        root.check(title.textFormat === Text.PlainText, "the preview title is plain text")
        root.check(String(snippet.text).indexOf("bounded plain text") >= 0, "the preview shows the worker's snippet: " + snippet.text)
        root.check(snippet.textFormat === Text.PlainText, "the snippet is plain text")
        root.check(root.menu.previewPaneWidth >= 300, "the preview pane is open at its full width: " + root.menu.previewPaneWidth)
        root.checkHintFits("lumenPreviewHint", "preview pane")

        // The match kind lives in the pane's header now, not in the row.
        var match = root.findItem(root.menu, "lumenPreviewMatch")
        root.check(!!match && String(match.text) === "fts5", "the pane's header says how the row matched: " + (match ? match.text : "none"))
        root.check(!!match && match.textFormat === Text.PlainText, "the match kind is plain text")

        // A preview asked for one file and answered for another row's file must
        // not land: the pane follows the cursor, not the answer.
        var second = root.lumenRows()[1]
        root.secondItem = String(root.lumen.hitFor(second.itemId).item)
        root.focusRow(second.itemId)
        if (root.lumen.previewItem !== root.secondItem) return
        root.focusRow(root.lumenRows()[0].itemId)
        root.stage = 4
        root.tick = 0
        return
      }

      if (root.stage === 4) {
        // Back on the first file, and the second file's slow answer has had
        // every chance to land on the wrong row by now.
        var title = root.findItem(root.menu, "lumenPreviewTitle")
        if (!title || String(title.text) !== "Roof quote.md") return
        if (root.tick < 16) return
        root.check(String(root.lumen.preview.item) === root.firstItem,
          "the slow answer for the row the cursor left was dropped: " + root.lumen.preview.item)
        root.check(String(root.lumen.preview.snippet).indexOf("bounded plain text") >= 0,
          "the pane still shows the focused file's excerpt")
        root.check(String(root.lumen.previewItem) === root.firstItem,
          "the preview belongs to the row under the cursor: " + root.lumen.previewItem)
        root.lumen.togglePreview()
        root.check(!root.lumen.previewOpen, "Tab closes the preview again")
        root.check(root.menu.previewPaneWidth === 0, "the pane gives its width back")
        root.check(root.menu.cardWidth === root.menu.baseCardWidth, "the card is the menu's own width again")

        // A preview the worker refuses says so instead of failing silently.
        root.menu.setFilter("broken preview")
        root.stage = 5
        return
      }

      if (root.stage === 5) {
        if (root.titles().indexOf("Broken file") < 0) return
        root.focusLumen()
        if (!root.previewTried) {
          root.previewTried = true
          root.lumen.togglePreview()
          return
        }
        if (!root.lumen.errorNotice.length) return
        root.check(root.lumen.errorNotice === "cannot excerpt",
          "a refused preview is said out loud: " + root.lumen.errorNotice)
        root.check(!root.lumen.previewOpen, "a refused preview closes the pane it belonged to")
        var footer = root.findItem(root.menu, "lumenHintFooter")
        root.check(!!footer && footer.visible, "the notice takes the hint's line")
        var text = root.findItem(root.menu, "lumenHintText")
        root.check(!!text && String(text.text) === "cannot excerpt", "the notice is drawn: " + (text ? text.text : "none"))
        root.check(!!text && text.textFormat === Text.PlainText, "the notice is plain text")

        // A click on a file row goes through activateIndex, the same entry the
        // keys use, and the act it sends is the hit's own open.
        root.menu.setFilter("quote reveal")
        root.stage = 6
        return
      }

      if (root.stage === 6) {
        if (!root.focusLumen()) return
        var row = root.menu.displayRows[root.menu.selectedIndex]
        root.check(root.menu.opened, "the menu is open before the click")
        root.menu.heldModifiers = 0
        root.menu.activateIndex(root.menu.selectedIndex, { x: 40, y: 20 })
        root.check(!root.menu.opened, "a click on a file row closes the menu: " + row.itemId)
        // Reopened on the very next turn, while the worker is still exiting:
        // the first query of the open must not be dropped into a closed pipe.
        root.menu.open("{}")
        root.menu.setFilter("quote reveal")
        root.stage = 8
        root.tick = 0
        return
      }

      if (root.stage === 8) {
        if (!root.menu.opened || !root.focusLumen()) return
        // Ctrl+click: same entry, Ctrl held, so the reveal is what happens.
        root.menu.heldModifiers = Qt.ControlModifier
        root.menu.activateIndex(root.menu.selectedIndex, { x: 40, y: 20 })
        root.check(!root.menu.opened, "Ctrl+click on a file row closes the menu")
        root.menu.heldModifiers = 0
        root.menu.open("{}")
        root.menu.setFilter("quicklink test")
        root.stage = 10
        root.tick = 0
        return
      }

      if (root.stage === 10) {
        // A quick link opens and copies, and has nothing to reveal: the keys
        // read the hit's own actions instead of assuming a file's.
        if (root.titles().indexOf("Docs site") < 0) return
        if (!root.focusLumen()) return
        var row = root.menu.displayRows[root.menu.selectedIndex]
        var hit = root.lumen.hitFor(row.itemId)
        root.check(JSON.stringify(root.lumen.actionsFor(hit)) === JSON.stringify(["open", "copy"]),
          "the quick link's own actions are read: " + JSON.stringify(root.lumen.actionsFor(hit)))
        root.check(!root.lumen.supports(hit, "reveal"), "a quick link has nothing to reveal")
        root.check(root.lumen.primaryAction(hit) === "open", "Enter opens a quick link")
        root.check(root.lumen.activate(row, Qt.ControlModifier) === false, "Ctrl+Enter refuses an unsupported reveal")
        root.check(root.menu.opened, "the menu stays open when there is nothing to reveal")
        // Ctrl+Shift+C copies the hit's own copy value: the URL, never its
        // title, and once.
        root.check(root.menu.copyRowText(row) === true, "Ctrl+Shift+C copies a quick link")
        root.check(!root.menu.opened, "the copy closes the menu behind it")
        root.stage = 11
        root.tick = 0
        return
      }

      if (root.stage === 11) {
        // The worker answered the act with a refusal, which is kept and said.
        if (root.lumen.errorNotice !== "denied" && root.tick < 100) return
        root.check(root.lumen.errorNotice === "denied", "a refused act is kept: " + root.lumen.errorNotice)
        root.menu.open("{}")
        root.menu.setFilter("/roof")
        root.stage = 13
        root.tick = 0
        return
      }

      if (root.stage === 13) {
        // "/" is files only: the menu steps out of the way, so every row is a
        // Lumen row, and the request asks for files alone.
        if (!root.lumen.filesOnly) { root.check(false, "\"/\" puts the section in files-only mode"); root.finish(); return }
        if (root.titles().length < 1) return
        var rows = root.menu.displayRows
        var mine = 0
        for (var i = 0; i < rows.length; i++) if (rows[i].section !== "lumen") mine += 1
        root.check(mine === 0, "\"/\" leaves no menu rows behind: " + mine)
        root.check(String(root.menu.filterText).charAt(0) === "/", "the search line keeps the prefix the user typed")
        root.menu.setFilter("/nothing at all")
        root.stage = 14
        root.tick = 0
        return
      }

      if (root.stage === 14) {
        // Nothing found in files-only mode says so in its own words.
        if (root.lumenRows().length !== 0) return
        var empty = root.findItem(root.menu, "noMatchesText")
        root.check(!!empty, "the empty state is drawn")
        if (empty) {
          root.check(String(empty.text) === Commons.I18n.t("menu.lumenNoFiles"),
            "files-only says no file matched: " + empty.text)
          root.check(empty.textFormat === Text.PlainText, "the empty state is plain text")
        }
        root.menu.setFilter("1480 * 1.085")
        root.stage = 15
        root.tick = 0
        return
      }

      if (root.stage === 15) {
        // A sum answers itself, and no file rows are offered under it.
        var rows = root.menu.displayRows
        var first = rows.length > 0 ? rows[0] : null
        if (!first || first.kind !== "calc") return
        root.check(String(first.label) === "= 1605.8", "the calculator's row sits on top: " + first.label)
        root.check(root.lumenRows().length === 0, "a sum is not buried under file hits")
        root.check(root.lumen.hits.length === 0, "and none were asked for")
        // Ctrl+Shift+C on the calculator's own row copies the sum.
        root.check(root.menu.copyRowText(first) === true, "Ctrl+Shift+C copies the calculator's answer")
        root.check(!root.menu.opened, "the calculator hands its answer over and closes")
        root.stage = 18
        root.tick = 0
        return
      }

      if (root.stage === 18) {
        // A slow query the user leaves behind: its answer arrives after the
        // fresh one and must not land in the list.
        if (root.tick < 6) return
        root.menu.open("{}")
        root.menu.setFilter("delay query")
        root.menu.setFilter("roof quote")
        root.stage = 19
        root.tick = 0
        return
      }

      if (root.stage === 19) {
        // Long enough for the slow answer to have arrived.
        if (root.tick < 18) return
        var names = root.titles()
        root.check(names.indexOf("STALE hit") < 0, "a stale query's answer was dropped: " + JSON.stringify(names))
        root.check(names.indexOf("Roof quote.md") >= 0,
          "the current query's own hits are the ones listed: " + JSON.stringify(names))
        root.stage = 17
        root.tick = 0
        return
      }

      if (root.stage === 17) {
        // A display too narrow for both: the pane opens over the list rather
        // than pushing the card past the screen.
        var wide = root.menu.previewLayout(1400)
        var narrow = root.menu.previewLayout(320)
        var edge = 320 - Style.gapsOut * 2
        root.check(!wide.inPlace && wide.pane >= Style.space(160), "a wide screen shows the pane beside the list")
        root.check(wide.card <= 1400 - Style.gapsOut * 2, "a wide screen's card fits: " + wide.card)
        root.check(narrow.inPlace && narrow.pane === 0, "a narrow screen opens the pane over the list")
        root.check(narrow.card <= edge, "a narrow screen's card fits: " + narrow.card + " <= " + edge)
        root.stage = 20
        root.tick = 0
        return
      }

      if (root.stage === 20) {
        // An index that has never been built: the section offers to build it,
        // as a real row the cursor takes rather than a line to read.
        if (root.tick === 1) {
          if (!root.menu.opened) root.menu.open("{}")
          root.menu.setFilter("empty index")
          return
        }
        var at = root.rowIndex("lumen.setup")
        if (at < 0 && root.tick < 200) return
        root.check(at >= 0, "an unbuilt index offers a row to build it")
        if (at < 0) { root.finish(); return }
        var row = root.menu.displayRows[at]
        root.check(row.disabled === false, "the setup row can be picked")
        root.check(root.menu.rowSelectable(at), "the setup row takes the cursor")
        root.check(String(row.label) === Commons.I18n.t("menu.lumenSetup"),
          "the setup row says what it does: " + row.label)
        root.check(String(row.detail) === Commons.I18n.t("menu.lumenSetupDetail"),
          "the setup row says what happens next: " + row.detail)
        root.menu.selectedIndex = at
        root.menu.cursorActive = true
        root.check(!root.lumen.hintVisible, "the setup row is not a file row")
        root.menu.activateIndex(at)
        root.check(!root.menu.opened, "choosing the setup row closes the menu behind the terminal")
        root.stage = 16
        root.tick = 0
        return
      }

      if (root.stage === 16) {
        // Give the worker its EOF before the result ends the run.
        if (root.tick < 12) return
        root.finish()
        return
      }
    }
  }
}
