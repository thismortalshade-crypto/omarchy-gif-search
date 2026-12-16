import QtQuick
import QtQuick.Dialogs
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui

BarWidget {
  id: root
  moduleName: "io.github.thismortalshade-crypto.gif-search"
  implicitWidth: icon.implicitWidth
  implicitHeight: icon.implicitHeight

  property bool popupOpen: false
  readonly property bool opened: popupOpen

  // Per-widget overrides from shell.json
  readonly property bool autoClose: root.setting("autoClose", false) === true
  readonly property bool animateOnHover: root.setting("animateOnHover", true) !== false
  readonly property bool showTrending: root.setting("showTrending", true) !== false
  readonly property int maxResults: Math.max(6, Math.min(36, Number(root.setting("maxResults", 12)) || 12))
  readonly property string defaultSaveDir: String(root.setting("defaultSaveDir", "") || "").trim()

  property string message: "start"
  property string activeTab: "trending"
  property string activeQuery: ""
  property int currentOffset: 0
  property bool hasMore: false
  property bool appendMode: false

  property string copied: ""
  property string operation: ""
  property string pendingTask: ""
  property var pendingArgs: []
  property bool pendingAppend: false

  property int cursorIndex: -1
  property int hoveredIndex: -1
  property var searchHistory: []
  property int recentsCount: 0
  property int favoritesCount: 0
  property bool initialized: false
  property var auxQueue: []

  readonly property bool busyTransfer: worker.running && (operation === "copy" || operation === "copyUrl" || operation === "save")
  readonly property bool browsingResults: worker.running && (operation === "search" || operation === "trending" || operation === "list")
  readonly property string scriptPath: decodeURIComponent(Qt.resolvedUrl("gifs.py").toString().replace(/^file:\/\//, ""))

  readonly property int inspectedIndex: hoveredIndex >= 0 && hoveredIndex < results.count
    ? hoveredIndex
    : (cursorIndex >= 0 && cursorIndex < results.count ? cursorIndex : -1)

  function open() { popupOpen = true }
  function close() { popupOpen = false }

  Translations { id: strings; directory: Qt.resolvedUrl("i18n") }
  ListModel { id: results }

  onPopupOpenChanged: {
    if (popupOpen) {
      if (!initialized) {
        initialized = true
        enqueueAux(["state"])
      }
    } else {
      hoveredIndex = -1
    }
  }

  function formatMeta(index) {
    if (index < 0 || index >= results.count) return ""
    const item = results.get(index)
    if (!item || !item.size) return ""
    const isMb = item.size >= 1024 * 1024
    const sizeText = isMb
      ? Commons.I18n.formatNumber(item.size / (1024 * 1024), 1)
      : Commons.I18n.formatNumber(Math.max(1, Math.round(item.size / 1024)))
    if (item.imgWidth > 0 && item.imgHeight > 0) {
      return strings.t(isMb ? "meta.mb" : "meta.kb")
        .arg(Commons.I18n.formatNumber(item.imgWidth))
        .arg(Commons.I18n.formatNumber(item.imgHeight))
        .arg(sizeText)
    }
    return strings.t(isMb ? "meta.sizeOnlyMb" : "meta.sizeOnlyKb").arg(sizeText)
  }

  function applyMeta(obj) {
    if (Array.isArray(obj.history)) searchHistory = obj.history
    if (typeof obj.recentsCount === "number") recentsCount = obj.recentsCount
    if (typeof obj.favoritesCount === "number") favoritesCount = obj.favoritesCount
    if (typeof obj.hasMore === "boolean") hasMore = obj.hasMore
    if (typeof obj.nextOffset === "number") currentOffset = obj.nextOffset
  }

  function enqueueAux(args) {
    if (auxWorker.running) {
      auxQueue = auxQueue.concat([args])
      return
    }
    auxWorker.command = ["/usr/bin/python3", scriptPath].concat(args)
    auxWorker.running = true
  }

  function toggleFavorite(token) {
    if (!token) return
    enqueueAux(["favorite", token])
  }

  function removeToken(token) {
    if (!token) return
    for (let i = 0; i < results.count; i++) {
      if (results.get(i).token === token) {
        results.remove(i)
        if (cursorIndex === i) cursorIndex = results.count > 0 ? Math.min(i, results.count - 1) : -1
        else if (cursorIndex > i) cursorIndex -= 1
        if (hoveredIndex === i) hoveredIndex = -1
        else if (hoveredIndex > i) hoveredIndex -= 1
        if (results.count === 0 && !worker.running) {
          if (activeTab === "favorites") message = "emptyFavorites"
          else if (activeTab === "recents") message = "emptyRecents"
          else if (activeTab === "search" || activeTab === "trending") message = "empty"
        }
        break
      }
    }
  }

  function startSearch(query, append) {
    const trimmed = String(query || "").trim()
    if (!trimmed) return
    activeTab = "search"
    activeQuery = trimmed
    const offset = append ? currentOffset : 0
    if (!append) {
      currentOffset = 0
      hasMore = false
    }
    run("search", [trimmed, String(offset), String(maxResults)], append)
  }

  function loadTrending(append) {
    activeTab = "trending"
    activeQuery = ""
    const offset = append ? currentOffset : 0
    if (!append) {
      currentOffset = 0
      hasMore = false
    }
    run("trending", [String(offset), String(maxResults)], append)
  }

  function loadList(kind) {
    activeTab = kind
    activeQuery = ""
    currentOffset = 0
    hasMore = false
    run("list", [kind], false)
  }

  function loadMore() {
    if (worker.running || !hasMore) return
    if (activeTab === "search" && activeQuery) startSearch(activeQuery, true)
    else if (activeTab === "trending") loadTrending(true)
  }

  function copyGif(token, mode) {
    if (!token) return
    const op = mode === "url" ? "copyUrl" : "copy"
    run(op, [token, mode === "url" ? "url" : "gif"], false)
  }

  function run(task, args, append) {
    const isAppend = append === true
    if (worker.running) {
      if (browsingResults && (task === "search" || task === "trending" || task === "list" || task === "copy" || task === "copyUrl")) {
        pendingTask = task
        pendingArgs = args
        pendingAppend = isAppend
        if (task === "search" || task === "trending" || task === "list") {
          if (!isAppend) {
            results.clear()
            copied = ""
            cursorIndex = -1
            hoveredIndex = -1
            hasMore = false
          }
          message = task === "trending" ? "trending" : "search"
        } else {
          copied = args[0]
          message = task
        }
        worker.signal(15)
      }
      return
    }
    appendMode = isAppend
    if (task === "search" || task === "trending" || task === "list") {
      if (!isAppend) {
        results.clear()
        copied = ""
        cursorIndex = -1
        hoveredIndex = -1
        hasMore = false
      }
    } else if (task === "copy" || task === "copyUrl") {
      copied = args[0]
    }
    operation = task
    message = task === "trending" ? "trending" : (task === "list" ? "search" : task)
    const pyCmd = task === "copyUrl" ? "copy" : task
    worker.command = ["/usr/bin/python3", scriptPath, pyCmd].concat(args)
    worker.running = true
  }

  Process {
    id: auxWorker
    stdout: SplitParser {
      onRead: data => {
        try {
          const obj = JSON.parse(data)
          if (!obj || typeof obj.type !== "string") return
          root.applyMeta(obj)
          if (obj.type === "state") {
            if (results.count === 0 && !worker.running) {
              if (root.recentsCount > 0) root.loadList("recents")
              else if (root.showTrending) root.loadTrending(false)
            }
          } else if (obj.type === "favorite" && typeof obj.token === "string") {
            for (let i = 0; i < results.count; i++) {
              if (results.get(i).token === obj.token) {
                if (root.activeTab === "favorites" && !obj.favorite) {
                  results.remove(i)
                  if (root.cursorIndex >= results.count) root.cursorIndex = results.count - 1
                  if (results.count === 0) root.message = "emptyFavorites"
                } else {
                  results.setProperty(i, "favorite", obj.favorite === true)
                }
                break
              }
            }
          }
        } catch (e) {}
      }
    }
    onExited: {
      if (root.auxQueue.length > 0) {
        const next = root.auxQueue[0]
        root.auxQueue = root.auxQueue.slice(1)
        Qt.callLater(() => root.enqueueAux(next))
      }
    }
  }

  Process {
    id: worker
    stdout: SplitParser {
      onRead: data => {
        if (root.pendingTask !== "") return
        try {
          const obj = JSON.parse(data)
          if (!obj || typeof obj.type !== "string") return
          if (obj.type === "meta") {
            root.applyMeta(obj)
            return
          }
          if (obj.type === "item" && root.browsingResults) {
            if (typeof obj.token !== "string" || !obj.token || typeof obj.source !== "string" || !obj.source) return
            for (let i = 0; i < results.count; i++) {
              if (results.get(i).token === obj.token) return
            }
            results.append({
              token: obj.token,
              source: obj.source,
              gifSource: typeof obj.gifSource === "string" ? obj.gifSource : "",
              imgWidth: typeof obj.width === "number" ? obj.width : 0,
              imgHeight: typeof obj.height === "number" ? obj.height : 0,
              size: typeof obj.size === "number" ? obj.size : 0,
              favorite: obj.favorite === true
            })
            if (root.operation === "search" || root.operation === "trending") {
              root.message = "loadingMore"
            }
          }
        } catch (e) {}
      }
    }
    onExited: code => {
      if (root.pendingTask !== "") {
        const nextTask = root.pendingTask
        const nextArgs = root.pendingArgs
        const nextAppend = root.pendingAppend
        root.pendingTask = ""
        root.pendingArgs = []
        root.pendingAppend = false
        Qt.callLater(() => root.run(nextTask, nextArgs, nextAppend))
        return
      }
      if (code === 2) {
        root.copied = ""
        root.message = "expired"
      } else if (code !== 0) {
        if (root.operation === "copy" || root.operation === "copyUrl") root.message = "copyFailed"
        else if (root.operation === "save") root.message = "saveFailed"
        else root.message = "failed"
      } else if (root.operation === "search" || root.operation === "trending") {
        root.message = results.count ? "choose" : "empty"
      } else if (root.operation === "list") {
        if (results.count > 0) root.message = "choose"
        else root.message = root.activeTab === "favorites" ? "emptyFavorites" : "emptyRecents"
      } else if (root.operation === "save") {
        root.message = "saved"
      } else {
        root.message = root.operation === "copyUrl" ? "linkCopied" : "copied"
        if (root.autoClose) root.close()
      }
    }
  }

  WidgetButton {
    id: icon
    anchors.fill: parent
    bar: root.bar
    hasVisualContent: true
    fixedWidth: root.vertical ? root.barSize : Style.bar.iconSlot
    fixedHeight: root.vertical ? Style.bar.iconSlot : root.barSize
    Item {
      anchors.centerIn: parent
      width: Style.space(19)
      height: width
      scale: icon.pressScale
      Text {
        textFormat: Text.PlainText
        text: "󰋩"
        color: icon.foreground
        font.family: icon.fontFamily
        font.pixelSize: Style.space(16)
        anchors.centerIn: parent
        anchors.horizontalCenterOffset: -Style.space(2)
        anchors.verticalCenterOffset: -Style.space(2)
      }
      Text {
        textFormat: Text.PlainText
        text: "󰍉"
        color: icon.foreground
        style: Text.Outline
        styleColor: root.bar && !root.bar.transparent ? root.bar.background : Commons.Color.background
        font.family: icon.fontFamily
        font.pixelSize: Style.space(12)
        anchors.centerIn: parent
        anchors.horizontalCenterOffset: Style.space(5)
        anchors.verticalCenterOffset: Style.space(5)
      }
    }
    tooltipText: strings.t("title")
    onPressed: function(mouseButton) {
      if (mouseButton === Qt.LeftButton) root.popupOpen = !root.popupOpen
    }
  }

  KeyboardPanel {
    id: panel
    anchorItem: root
    owner: root
    bar: root.bar
    open: root.popupOpen
    focusTarget: panel.loadedContent ? panel.loadedContent.searchField : null
    yielding: panel.loadedContent ? panel.loadedContent.dialogVisible : false
    contentWidth: fittedContentWidth(Style.space(450))
    contentHeight: fittedContentHeight(panel.loadedContentHeight)

    content: Component {
      PanelKeyCatcher {
        id: catcher
        width: parent.width
        implicitHeight: body.implicitHeight
        blocked: !catcher.activeFocus

        readonly property Item searchField: field
        readonly property bool dialogVisible: picker.visible
        property string dialogToken: ""
        property int historyIndex: -1
        property string historyDraft: ""

        readonly property var reactionChips: [
          { key: "chip.thumbsUp", query: "thumbs up" },
          { key: "chip.laugh", query: "laugh" },
          { key: "chip.applause", query: "applause" },
          { key: "chip.facepalm", query: "facepalm" },
          { key: "chip.celebrate", query: "celebrate" }
        ]

        function moveGrid(dx, dy) {
          if (results.count === 0) return
          const cols = 3
          if (root.cursorIndex < 0) {
            root.cursorIndex = 0
          } else {
            const next = root.cursorIndex + dx + dy * cols
            if (dy < 0 && root.cursorIndex < cols) {
              root.cursorIndex = -1
              field.forceActiveFocus()
              return
            }
            root.cursorIndex = Math.max(0, Math.min(results.count - 1, next))
          }
          grid.positionViewAtIndex(root.cursorIndex, GridView.Contain)
        }

        onCloseRequested: root.close()
        onMoveRequested: function(dx, dy) { moveGrid(dx, dy) }
        onActivateRequested: function(modifiers) {
          if (!root.busyTransfer && root.cursorIndex >= 0 && root.cursorIndex < results.count) {
            const mode = (modifiers & Qt.ShiftModifier) ? "url" : "gif"
            root.copyGif(results.get(root.cursorIndex).token, mode)
          }
        }
        onTabRequested: function(direction) {
          if (direction < 0) {
            root.cursorIndex = -1
            field.forceActiveFocus()
          } else if (root.copied !== "" && !worker.running) {
            saveDefaultButton.forceActiveFocus()
          } else {
            root.cursorIndex = -1
            field.forceActiveFocus()
          }
        }
        onTextKey: function(text) {
          if (text === "/") {
            root.cursorIndex = -1
            field.forceActiveFocus()
          } else if (text === "f" || text === "F") {
            if (root.cursorIndex >= 0 && root.cursorIndex < results.count) {
              root.toggleFavorite(results.get(root.cursorIndex).token)
            }
          }
        }

        FolderDialog {
          id: picker
          title: strings.t("other")
          onAccepted: {
            const token = catcher.dialogToken
            catcher.dialogToken = ""
            if (token && !root.busyTransfer) root.run("save", [token, selectedFolder.toString()], false)
          }
          onRejected: catcher.dialogToken = ""
        }

        Column {
          id: body
          width: parent.width
          spacing: Style.space(8)

          TextField {
            id: field
            foreground: Commons.Color.popups.text
            width: parent.width
            maximumLength: 100
            readOnly: root.busyTransfer
            placeholderText: strings.t("prompt")
            onTextEdited: catcher.historyIndex = -1
            Keys.onEscapePressed: root.close()
            Keys.onUpPressed: function(event) {
              if (root.searchHistory.length === 0) return
              if (catcher.historyIndex < 0) catcher.historyDraft = text
              const next = Math.min(root.searchHistory.length - 1, catcher.historyIndex + 1)
              catcher.historyIndex = next
              text = root.searchHistory[next]
              cursorPosition = text.length
              event.accepted = true
            }
            Keys.onDownPressed: function(event) {
              if (catcher.historyIndex >= 0) {
                catcher.historyIndex -= 1
                text = catcher.historyIndex >= 0 ? root.searchHistory[catcher.historyIndex] : catcher.historyDraft
                cursorPosition = text.length
                event.accepted = true
                return
              }
              if (results.count > 0) {
                root.cursorIndex = 0
                catcher.forceActiveFocus()
                grid.positionViewAtIndex(0, GridView.Contain)
                event.accepted = true
              }
            }
            Keys.onTabPressed: function(event) {
              if (results.count > 0) {
                root.cursorIndex = Math.max(0, root.cursorIndex)
                catcher.forceActiveFocus()
                grid.positionViewAtIndex(root.cursorIndex, GridView.Contain)
                event.accepted = true
              }
            }
            onAccepted: {
              catcher.historyIndex = -1
              if (!root.busyTransfer && text.trim()) root.startSearch(text.trim(), false)
            }
          }

          Flow {
            width: parent.width
            spacing: Style.space(5)
            Button {
              foreground: Commons.Color.popups.text
              text: strings.t("tab.trending")
              selected: root.activeTab === "trending"
              bordered: true
              focusable: true
              verticalPadding: Style.space(3)
              Keys.onEscapePressed: root.close()
              onClicked: {
                field.text = ""
                root.loadTrending(false)
              }
            }
            Button {
              foreground: Commons.Color.popups.text
              text: root.recentsCount > 0
                ? strings.t("tab.recentsCount").arg(Commons.I18n.formatNumber(root.recentsCount))
                : strings.t("tab.recents")
              selected: root.activeTab === "recents"
              bordered: true
              focusable: true
              verticalPadding: Style.space(3)
              Keys.onEscapePressed: root.close()
              onClicked: {
                field.text = ""
                root.loadList("recents")
              }
            }
            Button {
              foreground: Commons.Color.popups.text
              text: root.favoritesCount > 0
                ? strings.t("tab.favoritesCount").arg(Commons.I18n.formatNumber(root.favoritesCount))
                : strings.t("tab.favorites")
              selected: root.activeTab === "favorites"
              bordered: true
              focusable: true
              verticalPadding: Style.space(3)
              Keys.onEscapePressed: root.close()
              onClicked: {
                field.text = ""
                root.loadList("favorites")
              }
            }
          }

          Flow {
            width: parent.width
            visible: field.text.trim() === "" && root.activeTab !== "search"
            spacing: Style.space(4)
            Repeater {
              model: catcher.reactionChips
              delegate: Button {
                required property var modelData
                foreground: Commons.Color.popups.text
                text: strings.t(modelData.key)
                fontSize: Style.font.bodySmall
                horizontalPadding: Style.space(7)
                verticalPadding: Style.space(2)
                bordered: true
                Keys.onEscapePressed: root.close()
                onClicked: {
                  field.text = modelData.query
                  root.startSearch(modelData.query, false)
                }
              }
            }
          }

          Item {
            width: parent.width
            height: Math.max(statusLabel.implicitHeight, metaLabel.implicitHeight)
            Text {
              id: statusLabel
              anchors.left: parent.left
              anchors.right: metaLabel.visible ? metaLabel.left : parent.right
              anchors.rightMargin: metaLabel.visible ? Style.space(8) : 0
              anchors.verticalCenter: parent.verticalCenter
              textFormat: Text.PlainText
              text: strings.t(root.message)
              font.family: Style.font.family
              font.pixelSize: Style.font.body
              color: Commons.Color.popups.text
              elide: Text.ElideRight
            }
            Text {
              id: metaLabel
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              visible: text !== ""
              textFormat: Text.PlainText
              text: root.formatMeta(root.inspectedIndex)
              font.family: Style.font.family
              font.pixelSize: Style.font.bodySmall
              color: Qt.alpha(Commons.Color.popups.text, 0.72)
            }
          }

          Flow {
            width: parent.width
            visible: root.copied !== "" && !worker.running
            spacing: Style.space(6)
            Button {
              id: saveDefaultButton
              foreground: Commons.Color.popups.text
              text: root.defaultSaveDir ? strings.t("saveCustom") : strings.t("default")
              bordered: true
              focusable: true
              Keys.onEscapePressed: root.close()
              onClicked: root.run("save", root.defaultSaveDir ? [root.copied, root.defaultSaveDir] : [root.copied], false)
            }
            Button {
              foreground: Commons.Color.popups.text
              text: strings.t("other")
              bordered: true
              focusable: true
              Keys.onEscapePressed: root.close()
              onClicked: {
                catcher.dialogToken = root.copied
                picker.open()
              }
            }
            Button {
              foreground: Commons.Color.popups.text
              text: strings.t("copyLink")
              bordered: true
              focusable: true
              Keys.onEscapePressed: root.close()
              onClicked: root.copyGif(root.copied, "url")
            }
          }

          Item {
            visible: results.count > 0
            width: parent.width
            height: grid.height

            GridView {
              id: grid
              model: results
              width: parent.width
              height: Math.min(3, Math.ceil(count / 3)) * cellHeight
              cellWidth: Math.floor(width / 3)
              cellHeight: Style.space(104)
              clip: true
              boundsBehavior: Flickable.StopAtBounds

              WheelScroll {
                flickable: grid
                stepHeight: grid.cellHeight
              }

              delegate: Rectangle {
                id: tile
                required property int index
                required property string token
                required property string source
                required property string gifSource
                required property int imgWidth
                required property int imgHeight
                required property int size
                required property bool favorite

                readonly property bool hovered: mouse.containsMouse || favMouse.containsMouse
                readonly property bool keyboardFocused: root.hoveredIndex < 0 && catcher.activeFocus && root.cursorIndex === index
                readonly property bool highlighted: hovered || keyboardFocused
                readonly property bool playPreview: root.popupOpen && root.animateOnHover && highlighted && gifSource !== ""

                width: grid.cellWidth - Style.space(5)
                height: grid.cellHeight - Style.space(5)
                opacity: thumb.status === Image.Error ? 0 : 1
                color: Qt.alpha(Commons.Color.popups.text, 0.08)
                radius: Style.space(5)
                border.color: Commons.Color.accent
                border.width: highlighted || root.copied === token ? 2 : 0

                Component.onDestruction: {
                  if (root.hoveredIndex === tile.index) root.hoveredIndex = -1
                }

                Image {
                  id: thumb
                  anchors.fill: parent
                  anchors.margins: Style.space(4)
                  fillMode: Image.PreserveAspectFit
                  asynchronous: true
                  cache: false
                  visible: !animLoader.item || animLoader.item.status !== AnimatedImage.Ready
                  source: tile.source
                  onStatusChanged: {
                    if (status === Image.Error) Qt.callLater(() => root.removeToken(tile.token))
                  }
                }

                Loader {
                  id: animLoader
                  anchors.fill: parent
                  anchors.margins: Style.space(4)
                  active: tile.playPreview
                  sourceComponent: Component {
                    AnimatedImage {
                      anchors.fill: parent
                      fillMode: Image.PreserveAspectFit
                      asynchronous: true
                      cache: false
                      playing: true
                      source: tile.gifSource
                    }
                  }
                }

                MouseArea {
                  id: mouse
                  anchors.fill: parent
                  enabled: !root.busyTransfer
                  acceptedButtons: Qt.LeftButton | Qt.RightButton
                  hoverEnabled: true
                  cursorShape: enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
                  onEntered: root.hoveredIndex = tile.index
                  onExited: if (root.hoveredIndex === tile.index) root.hoveredIndex = -1
                  onClicked: function(ev) {
                    root.cursorIndex = tile.index
                    root.copyGif(tile.token, ev.button === Qt.RightButton ? "url" : "gif")
                  }
                }

                Rectangle {
                  id: favBadge
                  visible: tile.favorite || tile.highlighted || favMouse.containsMouse
                  anchors.top: parent.top
                  anchors.right: parent.right
                  anchors.margins: Style.space(5)
                  width: Style.space(22)
                  height: width
                  radius: width / 2
                  color: Qt.alpha(Commons.Color.popups.background, 0.78)
                  border.width: favMouse.containsMouse ? 1 : 0
                  border.color: Commons.Color.accent

                  Text {
                    anchors.centerIn: parent
                    textFormat: Text.PlainText
                    text: tile.favorite ? "󰓎" : "󰓒"
                    font.family: icon.fontFamily
                    font.pixelSize: Style.space(13)
                    color: tile.favorite ? Commons.Color.accent : Commons.Color.popups.text
                  }

                  MouseArea {
                    id: favMouse
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onEntered: root.hoveredIndex = tile.index
                    onExited: if (root.hoveredIndex === tile.index && !mouse.containsMouse) root.hoveredIndex = -1
                    onClicked: function(ev) {
                      ev.accepted = true
                      root.toggleFavorite(tile.token)
                    }
                  }
                }
              }
            }

            Rectangle {
              visible: grid.contentHeight > grid.height + 1
              anchors.right: parent.right
              anchors.rightMargin: Style.space(1)
              y: grid.contentHeight > 0 ? Math.max(0, Math.min(grid.height - height, (grid.contentY / grid.contentHeight) * grid.height)) : 0
              width: Style.space(3)
              height: grid.contentHeight > 0 ? Math.max(Style.space(20), (grid.height / grid.contentHeight) * grid.height) : 0
              radius: width / 2
              color: Qt.alpha(Commons.Color.popups.text, 0.35)
            }
          }

          Button {
            width: parent.width
            visible: root.hasMore && !worker.running && (root.activeTab === "search" || root.activeTab === "trending")
            foreground: Commons.Color.popups.text
            text: strings.t("loadMore")
            bordered: true
            focusable: true
            Keys.onEscapePressed: root.close()
            onClicked: root.loadMore()
          }
        }
      }
    }
  }
}
