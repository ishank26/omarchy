import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons as Commons

// Drives the launcher's inline arithmetic through a real Menu.qml: the sum a
// query works out to stands on top of the list, and both Enter and Ctrl+Shift+C
// put it on the clipboard through wl-copy, with no shell in between.
//
// Keys cannot be injected here: the menu runs in a layer-shell overlay this
// process does not own. So the two keys are driven through the entry points
// they call (activateIndex for Enter, copyRowText for Ctrl+Shift+C) while the
// bindings themselves are read back from the source.
ShellRoot {
  id: root

  property var failures: []
  property var menu: null
  property string sourceText: ""
  property int tick: 0
  property int stage: 0
  property int copiesAtEnter: 0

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
    menu.open("{}")
    poll.start()
  }

  Timer {
    id: poll
    interval: 50
    repeat: true
    onTriggered: {
      root.tick += 1
      // A FileView does not report writes to the file it already opened, so
      // while a copy is expected the log is re-read instead of watched.
      if (root.stage === 2 || root.stage === 5) copyLog.reload()
      if (root.tick > 400) { root.check(false, "the menu answered in time, at stage " + root.stage); root.finish(); return }

      if (root.stage === 0) {
        if (!root.menu || !root.menu.rowsLoaded || root.menu.displayRows.length === 0) return

        // Enter is bound to the row under the cursor, and Ctrl+Shift+C to the
        // copy path; both are read off the source because the overlay owns the
        // keyboard.
        root.check(/Qt\.Key_Return[\s\S]{0,900}?root\.activateIndex\(root\.selectedIndex\)/.test(root.sourceText),
          "Enter runs the row under the cursor through activateIndex()")
        root.check(/Key_C[\s\S]{0,300}?root\.copyRowText\(/.test(root.sourceText),
          "Ctrl+Shift+C copies the row under the cursor")

        root.stage = 1
        root.menu.setFilter("12+7*3")
        return
      }

      if (root.stage === 1) {
        var rows = root.menu.displayRows
        var first = rows.length > 0 ? rows[0] : null
        if (!first || first.kind !== "calc") return
        root.check(String(first.label) === "= 33", "the calculator's row sits on top: " + (first ? first.label : "none"))
        root.check(root.menu.calcResult === "33", "the calculator keeps the answer Enter copies")
        root.check(String(first.detail) === Commons.I18n.t("menu.calcCopy"),
          "the row says what running it does: " + (first ? first.detail : ""))
        root.check(root.menu.rowSelectable(0), "the calculator's row can take the cursor")
        root.check(root.menu.selectedIndex === 0 && root.menu.cursorActive,
          "the cursor lands on the calculator's row")

        // Enter.
        root.menu.activateIndex(0)
        root.check(!root.menu.opened, "Enter hands the answer over and closes")
        root.stage = 2
        return
      }

      if (root.stage === 2) {
        // A copy is one detached process; give it the moment it needs.
        if (!root.copied("33")) return
        root.copiesAtEnter = root.copyCount("33")
        root.check(root.copiesAtEnter === 1, "Enter copies the answer once: " + root.copiesAtEnter)
        root.menu.open("{}")
        root.stage = 3
        return
      }

      if (root.stage === 3) {
        if (!root.menu.opened || !root.menu.rowsLoaded) return
        root.menu.setFilter("12+7*3")
        root.stage = 4
        return
      }

      if (root.stage === 4) {
        // What the card draws for the row is covered by the row list's own
        // delegate assertions in menu-lumen-test.sh and by the plain-text scan
        // in qml-text-format-test.sh: a fixture cannot rely on the overlay's
        // window having been given a scene in every environment.
        var row = root.menu.focusedRow()
        if (!row || row.kind !== "calc") return
        // Ctrl+Shift+C.
        root.check(root.menu.copyRowText(row) === true, "Ctrl+Shift+C copies the calculator's answer")
        root.check(!root.menu.opened, "the copy closes the menu behind it")
        root.stage = 5
        return
      }

      if (root.stage === 5) {
        if (root.copyCount("33") < root.copiesAtEnter + 1) return
        root.check(root.copyCount("33") === root.copiesAtEnter + 1,
          "Ctrl+Shift+C copies the answer once more: " + root.copyCount("33"))
        root.menu.open("{}")
        root.stage = 6
        return
      }

      if (root.stage === 6) {
        if (!root.menu.opened || !root.menu.rowsLoaded) return
        // A query that is not arithmetic gets no row at all, and one that is a
        // plain number is a number, not a sum.
        root.menu.setFilter("firefox")
        root.stage = 7
        return
      }

      if (root.stage === 7) {
        var rows = root.menu.displayRows
        var calc = rows.filter(function(row) { return row.kind === "calc" })
        root.check(calc.length === 0, "a word is not an expression")
        root.check(root.menu.calcResult === "", "a word leaves no answer behind: " + root.menu.calcResult)
        root.menu.setFilter("123")
        root.stage = 8
        return
      }

      if (root.stage === 8) {
        var rows = root.menu.displayRows
        var calc = rows.filter(function(row) { return row.kind === "calc" })
        root.check(calc.length === 0, "a plain number gets no calculator row")
        root.finish()
        return
      }
    }
  }

  FileView {
    id: copyLog
    path: Quickshell.env("WL_COPY_LOG") || ""
    printErrors: false
    property string body: ""
    onLoaded: body = text()
  }

  function copyCount(value) {
    var lines = String(copyLog.body || "").split("\n")
    var count = 0
    for (var i = 0; i < lines.length; i++) if (lines[i] === value) count += 1
    return count
  }

  function copied(value) { return root.copyCount(value) > 0 }
}
