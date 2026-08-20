import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Ui
import "Model.js" as Model

Panel {
  id: root
  moduleName: "io.github.antoniowav.departures"
  ipcTarget: "io.github.antoniowav.departures"
  manageIpc: false

  property var anchorItem: null
  property bool openedFromHotkey: false
  property var hostWidget: null
  readonly property var barIdentity: hostWidget || root

  function open() {
    openedFromHotkey = false
    root.controller.show()
    root.refresh()
  }

  function openFromHotkey() {
    openedFromHotkey = true
    root.controller.show()
    root.refresh()
  }

  function close() {
    root.editingSettings = false
    root.controller.hide()
  }

  function toggle() {
    if (root.opened) root.close()
    else root.openFromHotkey()
  }

  function switchPanel(direction) {
    if (root.bar && typeof root.bar.switchPanelFrom === "function")
      return root.bar.switchPanelFrom(root.barIdentity, direction)
    return false
  }

  // In-panel settings editor. Writes go through the shell's inline entry
  // update, the same path `omarchy bar set` uses, so both stay in sync.
  property bool editingSettings: false

  function persistSettings(values) {
    var entry = { id: root.moduleName }
    for (var existing in root.settings) if (existing !== "id") entry[existing] = root.settings[existing]
    for (var key in values) entry[key] = values[key]

    root.settings = entry
    if (root.hostWidget && "settings" in root.hostWidget) root.hostWidget.settings = entry
    if (root.bar && root.bar.shell && typeof root.bar.shell.updateEntryInline === "function")
      root.bar.shell.updateEntryInline(root.moduleName, entry)
  }

  function startEditingSettings() {
    stopRow.field.text = root.stopQuery
    keyRow.field.text = root.apiKey
    refreshRow.field.text = String(root.refreshMin)
    maxRow.field.text = String(root.maxShown)
    editingSettings = true
    Qt.callLater(function() { stopRow.field.forceActiveFocus() })
  }

  function cancelEditingSettings() {
    editingSettings = false
    Qt.callLater(function() { if (keyCatcher) keyCatcher.forceActiveFocus() })
  }

  function saveSettings() {
    persistSettings({
      stop: stopRow.field.text.trim(),
      apiKey: keyRow.field.text.trim(),
      refreshMinutes: Model.refreshMinutes(refreshRow.field.text),
      maxDepartures: Model.maxShown(maxRow.field.text)
    })
    cancelEditingSettings()
  }

  component FieldRow: Column {
    property alias label: fieldLabel.text
    property alias field: fieldInput
    spacing: Style.space(4)

    Text {
      id: fieldLabel
      color: Qt.darker(root.bar ? root.bar.foreground : Color.foreground, 1.5)
      font.family: root.bar ? root.bar.fontFamily : Style.font.family
      font.pixelSize: Style.font.caption
      font.letterSpacing: 1
    }
    TextField {
      id: fieldInput
      width: parent.width
      foreground: root.bar ? root.bar.foreground : Color.foreground
      font.family: root.bar ? root.bar.fontFamily : Style.font.family

      Keys.onPressed: function(event) {
        if (event.key === Qt.Key_Escape) {
          root.cancelEditingSettings()
          event.accepted = true
        } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
          root.saveSettings()
          event.accepted = true
        }
      }
    }
  }

  readonly property string apiKey: String(setting("apiKey", "")).trim()
  readonly property string stopQuery: String(setting("stop", "")).trim()
  readonly property int maxShown: Model.maxShown(setting("maxDepartures", 8))
  readonly property int refreshMin: Model.refreshMinutes(setting("refreshMinutes", 2))

  // Resolved stop identity, from location.name on the configured stop text.
  property string stopId: ""
  property string stopName: ""
  property var departures: []
  property int boardRetries: 0
  property bool lookupFailed: false
  property double nowMs: Date.now()

  readonly property bool configured: apiKey !== "" && stopQuery !== ""
  readonly property var visibleDepartures: Model.upcoming(departures, nowMs, maxShown)
  readonly property var next: visibleDepartures.length > 0 ? visibleDepartures[0] : null

  readonly property string barLabel: !root.configured
    ? " set up"
    : (next ? (Model.glyphFor(next.cat) + " " + Model.countdownText(next.ms, nowMs)) : (stopId ? " —" : " …"))

  readonly property color delayColor: "#d0764f"

  onApiKeyChanged: resetAndRefresh()
  onStopQueryChanged: resetAndRefresh()

  function resetAndRefresh() {
    stopId = ""
    stopName = ""
    departures = []
    lookupFailed = false
    Qt.callLater(refresh)
  }

  function refresh() {
    nowMs = Date.now()
    boardRetries = 0
    if (!configured) return
    if (stopId === "") {
      if (!lookupProc.running) {
        lookupProc.command = ["curl", "-fsS", "--max-time", "10", Model.lookupUrl(apiKey, stopQuery)]
        lookupProc.running = true
      }
      return
    }
    fetchBoard()
  }

  function fetchBoard() {
    if (boardProc.running) return
    boardProc.command = ["curl", "-fsS", "--max-time", "10", Model.boardUrl(apiKey, stopId, 120, 30)]
    boardProc.running = true
  }

  function scheduleBoardRetry() {
    if (boardRetries >= 3) return
    boardRetries++
    retryTimer.restart()
  }

  Process {
    id: lookupProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var matches = Model.parseLookup(text)
        if (matches.length > 0) {
          root.lookupFailed = false
          root.stopId = matches[0].extId
          root.stopName = Model.cleanName(matches[0].name)
          root.fetchBoard()
        } else {
          root.lookupFailed = true
        }
      }
    }
  }

  Process {
    id: boardProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var parsed = Model.parseBoard(text)
        if (parsed.length > 0) {
          root.departures = parsed
          root.boardRetries = 0
        } else {
          root.scheduleBoardRetry()
        }
      }
    }
  }

  Timer {
    id: retryTimer
    interval: 2500
    onTriggered: root.fetchBoard()
  }

  // Configurable board refresh, floored at two minutes to stay well inside
  // Trafiklab's free 30k calls/month; countdowns tick locally in between.
  Timer {
    interval: root.refreshMin * 60 * 1000
    running: root.configured
    repeat: true
    triggeredOnStart: true
    onTriggered: root.refresh()
  }

  Timer {
    interval: 15 * 1000
    running: root.configured
    repeat: true
    onTriggered: root.nowMs = Date.now()
  }

  IpcHandler {
    target: root.ipcTarget

    function open(): void { root.openFromHotkey() }
    function close(): void { root.close() }
    function show(): void { root.openFromHotkey() }
    function hide(): void { root.close() }
    function toggle(): void { root.toggle() }
  }

  KeyboardPanel {
    id: panel
    anchorItem: root.anchorItem
    owner: root.barIdentity
    bar: root.bar
    open: root.opened
    centerOnBar: true
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(400))
    contentHeight: panel.fittedContentHeight(depColumn.implicitHeight)

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      blocked: root.editingSettings
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }

      Column {
        id: depColumn
        width: parent.width
        spacing: Style.space(10)

        // ---- Header: resolved stop name, settings gear on the right.
        Item {
          width: parent.width
          height: headerRow.implicitHeight

          Row {
            id: headerRow
            anchors.left: parent.left
            anchors.leftMargin: Style.space(16)
            spacing: Style.space(8)

            Text {
              text: ""
              color: Qt.darker(root.bar ? root.bar.foreground : Color.foreground, 1.4)
              font.family: root.bar ? root.bar.fontFamily : Style.font.family
              font.pixelSize: Style.font.body
              anchors.verticalCenter: parent.verticalCenter
            }
            Text {
              text: (root.stopName || root.stopQuery || "Departures").toUpperCase()
              color: Qt.darker(root.bar ? root.bar.foreground : Color.foreground, 1.4)
              font.family: root.bar ? root.bar.fontFamily : Style.font.family
              font.pixelSize: Style.font.body
              font.letterSpacing: 1
              anchors.verticalCenter: parent.verticalCenter
            }
          }

          Rectangle {
            width: Style.space(24)
            height: Style.space(24)
            anchors.right: parent.right
            anchors.rightMargin: Style.space(12)
            anchors.verticalCenter: parent.verticalCenter
            radius: Math.min(4, Style.cornerRadius)
            color: gearArea.containsMouse ? Style.hoverFillFor(root.bar ? root.bar.foreground : Color.foreground, Color.accent) : "transparent"

            Text {
              anchors.centerIn: parent
              text: root.editingSettings ? "✕" : ""
              color: Qt.darker(root.bar ? root.bar.foreground : Color.foreground, 1.4)
              font.family: root.bar ? root.bar.fontFamily : Style.font.family
              font.pixelSize: Style.font.bodySmall
            }

            MouseArea {
              id: gearArea
              anchors.fill: parent
              hoverEnabled: true
              cursorShape: Qt.PointingHandCursor
              onClicked: root.editingSettings ? root.cancelEditingSettings() : root.startEditingSettings()
            }
          }
        }

        // ---- Settings editor.
        Column {
          visible: root.editingSettings
          width: parent.width - Style.space(32)
          anchors.horizontalCenter: parent.horizontalCenter
          spacing: Style.space(10)

          FieldRow {
            id: stopRow
            width: parent.width
            label: "STOP"
            field.placeholderText: "e.g. Odenplan"
          }

          FieldRow {
            id: keyRow
            width: parent.width
            label: "TRAFIKLAB API KEY (RESROBOT V2.1)"
            field.placeholderText: "free at trafiklab.se"
          }

          Row {
            width: parent.width
            spacing: Style.space(10)

            FieldRow {
              id: refreshRow
              width: (parent.width - Style.space(10)) / 2
              label: "REFRESH (MIN, 2–30)"
            }
            FieldRow {
              id: maxRow
              width: (parent.width - Style.space(10)) / 2
              label: "DEPARTURES SHOWN"
            }
          }

          Rectangle {
            width: parent.width
            height: Style.space(28)
            radius: Style.cornerRadius
            color: saveArea.containsMouse ? Qt.darker(Color.accent, 1.15) : Color.accent

            Text {
              anchors.centerIn: parent
              text: "SAVE"
              color: Color.background
              font.family: root.bar ? root.bar.fontFamily : Style.font.family
              font.pixelSize: Style.font.bodySmall
              font.bold: true
              font.letterSpacing: 1
            }

            MouseArea {
              id: saveArea
              anchors.fill: parent
              hoverEnabled: true
              cursorShape: Qt.PointingHandCursor
              onClicked: root.saveSettings()
            }
          }
        }

        // ---- Setup and error states.
        Text {
          visible: !root.editingSettings && !root.configured
          width: parent.width - Style.space(32)
          anchors.horizontalCenter: parent.horizontalCenter
          text: root.apiKey === ""
            ? "Add your free Trafiklab ResRobot v2.1 API key in the widget settings (trafiklab.se), then set your stop."
            : "Set your stop name in the widget settings."
          color: Qt.darker(root.bar ? root.bar.foreground : Color.foreground, 1.3)
          font.family: root.bar ? root.bar.fontFamily : Style.font.family
          font.pixelSize: Style.font.bodySmall
          wrapMode: Text.WordWrap
        }

        Text {
          visible: !root.editingSettings && root.configured && root.lookupFailed
          width: parent.width - Style.space(32)
          anchors.horizontalCenter: parent.horizontalCenter
          text: "No stop found for \"" + root.stopQuery + "\" — check the stop name in settings."
          color: root.delayColor
          font.family: root.bar ? root.bar.fontFamily : Style.font.family
          font.pixelSize: Style.font.bodySmall
          wrapMode: Text.WordWrap
        }

        Text {
          visible: !root.editingSettings && root.configured && !root.lookupFailed && root.visibleDepartures.length === 0
          anchors.horizontalCenter: parent.horizontalCenter
          text: "Fetching departures…"
          color: Qt.darker(root.bar ? root.bar.foreground : Color.foreground, 1.5)
          font.family: root.bar ? root.bar.fontFamily : Style.font.family
          font.pixelSize: Style.font.bodySmall
          font.italic: true
        }

        // ---- Departure rows.
        Column {
          visible: !root.editingSettings && root.visibleDepartures.length > 0
          width: parent.width - Style.space(24)
          anchors.horizontalCenter: parent.horizontalCenter
          spacing: 0

          Repeater {
            model: root.visibleDepartures

            Item {
              required property var modelData
              required property int index
              width: parent.width
              height: Style.space(34)

              Rectangle {
                visible: index > 0
                anchors.top: parent.top
                width: parent.width
                height: Style.spacing.hairline
                color: root.bar ? root.bar.foreground : Color.foreground
                opacity: 0.08
              }

              Row {
                anchors.left: parent.left
                anchors.leftMargin: Style.space(4)
                anchors.verticalCenter: parent.verticalCenter
                spacing: Style.space(10)

                Text {
                  text: Model.glyphFor(modelData.cat)
                  color: Qt.darker(root.bar ? root.bar.foreground : Color.foreground, 1.3)
                  font.family: root.bar ? root.bar.fontFamily : Style.font.family
                  font.pixelSize: Style.font.body
                  anchors.verticalCenter: parent.verticalCenter
                }

                Rectangle {
                  width: Math.max(lineText.implicitWidth + Style.space(10), Style.space(30))
                  height: Style.space(20)
                  radius: Style.space(4)
                  color: Color.accent
                  opacity: 0.9
                  anchors.verticalCenter: parent.verticalCenter

                  Text {
                    id: lineText
                    anchors.centerIn: parent
                    text: modelData.line
                    color: Color.background
                    font.family: root.bar ? root.bar.fontFamily : Style.font.family
                    font.pixelSize: Style.font.bodySmall
                    font.bold: true
                  }
                }

                Text {
                  text: modelData.direction
                  color: root.bar ? root.bar.foreground : Color.foreground
                  font.family: root.bar ? root.bar.fontFamily : Style.font.family
                  font.pixelSize: Style.font.body
                  elide: Text.ElideRight
                  width: Style.space(170)
                  anchors.verticalCenter: parent.verticalCenter
                }
              }

              Row {
                anchors.right: parent.right
                anchors.rightMargin: Style.space(4)
                anchors.verticalCenter: parent.verticalCenter
                spacing: Style.space(8)

                Text {
                  visible: modelData.delayMin > 0
                  text: "+" + modelData.delayMin
                  color: root.delayColor
                  font.family: root.bar ? root.bar.fontFamily : Style.font.family
                  font.pixelSize: Style.font.bodySmall
                  anchors.verticalCenter: parent.verticalCenter
                }

                Text {
                  text: Model.clockText(modelData.ms)
                  color: Qt.darker(root.bar ? root.bar.foreground : Color.foreground, 1.5)
                  font.family: root.bar ? root.bar.fontFamily : Style.font.family
                  font.pixelSize: Style.font.bodySmall
                  anchors.verticalCenter: parent.verticalCenter
                }

                Text {
                  text: Model.countdownText(modelData.ms, root.nowMs)
                  color: root.bar ? root.bar.foreground : Color.foreground
                  font.family: root.bar ? root.bar.fontFamily : Style.font.family
                  font.pixelSize: Style.font.body
                  font.bold: true
                  anchors.verticalCenter: parent.verticalCenter
                }
              }
            }
          }
        }

        Text {
          anchors.horizontalCenter: parent.horizontalCenter
          text: "Data: Trafiklab ResRobot"
          color: Qt.darker(root.bar ? root.bar.foreground : Color.foreground, 1.8)
          font.family: root.bar ? root.bar.fontFamily : Style.font.family
          font.pixelSize: Style.font.caption
        }
      }
    }
  }
}
