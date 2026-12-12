import QtQuick
import qs.Commons
import qs.Commons as Commons

// The launcher's preview pane: what lumen-search found in the file under the
// cursor, drawn from the worker's own plain text.
//
// It is placed by Menu.qml, which decides whether it rides beside the list or
// opens over it on a display too narrow for both, and which holds the card it
// sits in. Everything it draws reaches it from outside the shell, so every Text
// in here says PlainText: a filename or an excerpt that looks like markup must
// never be promoted to rich text.
Item {
  id: pane

  // The menu this pane belongs to, read for the card's colours, fonts and
  // spacing, and the Lumen client, read for the preview it should show.
  property var menu: null
  property var lumen: null

  clip: true
  LayoutMirroring.enabled: Commons.I18n.rightToLeft
  LayoutMirroring.childrenInherit: true

  readonly property var item: (lumen && lumen.preview) ? lumen.preview : ({})

  Rectangle {
    width: Style.spacing.hairline
    height: parent.height
    anchors.left: parent.left
    color: Util.alpha(menu.foreground, 0.16)
  }

  Column {
    id: header
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: parent.top
    anchors.leftMargin: Style.space(14)
    anchors.rightMargin: Style.space(2)
    spacing: Style.space(4)

    Text {
      objectName: "lumenPreviewTitle"
      width: parent.width
      textFormat: Text.PlainText
      text: pane.item.title || ""
      color: menu.foreground
      font.family: menu.fontFamily
      font.pixelSize: Style.font.subtitle
      font.weight: Font.Medium
      elide: Text.ElideRight
    }

    Text {
      objectName: "lumenPreviewPath"
      width: parent.width
      visible: text.length > 0
      textFormat: Text.PlainText
      text: pane.item.displayPath || ""
      color: menu.foreground
      opacity: 0.7
      font.family: menu.fontFamily
      font.pixelSize: Style.font.bodySmall
      elide: Text.ElideMiddle
    }

    // How the worker found the row (exact, prefix, name, fts5, semantic): a
    // protocol token, so it reads the same in every language, and it belongs
    // here rather than in the list, where it would eat the filename's line.
    Row {
      width: parent.width
      spacing: Style.space(8)

      Text {
        objectName: "lumenPreviewMatch"
        textFormat: Text.PlainText
        visible: text.length > 0
        text: pane.item.matchKind || ""
        color: menu.foreground
        opacity: 0.7
        font.family: menu.fontFamily
        font.pixelSize: Style.font.caption
      }

      Text {
        objectName: "lumenPreviewMeta"
        textFormat: Text.PlainText
        text: pane.metaText()
        color: menu.foreground
        opacity: 0.7
        font.family: menu.fontFamily
        font.pixelSize: Style.font.caption
        elide: Text.ElideRight
      }
    }
  }

  // The snippet is the worker's own plain-text excerpt, drawn in the monospace
  // the shell is set in and bounded by the pane rather than by its own length,
  // so a long file cannot push the header away. A binary file, or one with no
  // excerpt to show, says so in the same place instead of leaving the pane
  // blank.
  Text {
    objectName: "lumenPreviewSnippet"
    anchors.left: header.left
    anchors.right: header.right
    anchors.top: header.bottom
    anchors.topMargin: Style.space(8)
    anchors.bottom: hint.top
    anchors.bottomMargin: Style.space(6)
    textFormat: Text.PlainText
    text: pane.bodyText()
    color: menu.foreground
    opacity: 0.85
    font.family: Style.font.family
    font.pixelSize: Style.font.bodySmall
    wrapMode: Text.Wrap
    elide: Text.ElideRight
    verticalAlignment: Text.AlignTop
    clip: true
  }

  Text {
    id: hint
    objectName: "lumenPreviewHint"
    anchors.left: header.left
    anchors.right: header.right
    anchors.bottom: parent.bottom
    textFormat: Text.PlainText
    text: Commons.I18n.t("menu.lumenPreviewActions")
    color: menu.foreground
    opacity: 0.7
    font.family: menu.fontFamily
    font.pixelSize: Style.font.caption
    elide: Text.ElideRight
  }

  // What the pane's body says: the worker's excerpt, and the localized reason
  // when there is none to show -- a binary file, or one it could not excerpt --
  // instead of an empty box. Nothing at all while the answer is in flight.
  function bodyText() {
    if (pane.item.loaded !== true) return ""
    if (String(pane.item.encoding || "") === "binary") return Commons.I18n.t("menu.lumenBinaryPreview")
    if (!String(pane.item.snippet || "")) return Commons.I18n.t("menu.lumenBinaryPreview")
    return String(pane.item.snippet)
  }

  // Sizes and dates in the chosen language's number and date formats.
  function formatBytes(bytes) {
    var value = Number(bytes || 0)
    if (!isFinite(value) || value <= 0) return ""

    var units = ["B", "KB", "MB", "GB", "TB"]
    var unit = 0
    while (value >= 1024 && unit < units.length - 1) { value = value / 1024; unit += 1 }
    return Commons.I18n.formatNumber(value, unit === 0 || value >= 10 ? 0 : 1) + " " + units[unit]
  }

  function formatStamp(unix) {
    var stamp = Number(unix || 0)
    if (!isFinite(stamp) || stamp <= 0) return ""

    var date = new Date(stamp * 1000)
    if (isNaN(date.getTime())) return ""
    var locale = Qt.locale(Commons.I18n.formatLocale)
    return date.toLocaleDateString(locale, Locale.ShortFormat) + " " + date.toLocaleTimeString(locale, Locale.ShortFormat)
  }

  function metaText() {
    var parts = []
    var size = formatBytes(pane.item.sizeBytes)
    var stamp = formatStamp(pane.item.mtimeUnix)
    if (size) parts.push(size)
    if (stamp) parts.push(stamp)
    return parts.join(" · ")
  }
}
