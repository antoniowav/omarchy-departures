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

  property string editProvider: "resrobot"

  function startEditingSettings() {
    editProvider = root.provider
    stopRow.field.text = root.stopQuery
    keyRow.field.text = root.apiKey
    vtKeyRow.field.text = root.vtKey
    vtSecretRow.field.text = root.vtSecret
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
      provider: editProvider,
      stop: stopRow.field.text.trim(),
      apiKey: keyRow.field.text.trim(),
      vtKey: vtKeyRow.field.text.trim(),
      vtSecret: vtSecretRow.field.text.trim(),
      refreshMinutes: Model.refreshMinutes(refreshRow.field.text, editProvider),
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

  readonly property string provider: Model.normalizedProvider(setting("provider", "resrobot"))
  readonly property string apiKey: String(setting("apiKey", "")).trim()
  readonly property string vtKey: String(setting("vtKey", "")).trim()
  readonly property string vtSecret: String(setting("vtSecret", "")).trim()
  readonly property string stopQuery: String(setting("stop", "")).trim()
  readonly property int maxShown: Model.maxShown(setting("maxDepartures", 8))
  readonly property int refreshMin: Model.refreshMinutes(setting("refreshMinutes", 2), provider)

  // Resolved stop identity, from location.name on the configured stop text.
  property string stopId: ""
  property string stopName: ""
  property var departures: []
  property int boardRetries: 0
  property bool lookupFailed: false
  property double nowMs: Date.now()

  readonly property bool configured: stopQuery !== ""
    && (provider === "vasttrafik" ? (vtKey !== "" && vtSecret !== "") : apiKey !== "")
  readonly property var visibleDepartures: Model.upcoming(
    departures.filter(function(d) { return !d.cancelled }), nowMs, maxShown)
  readonly property var next: visibleDepartures.length > 0 ? visibleDepartures[0] : null

  readonly property string barLabel: !root.configured
    ? " set up"
    : (next ? (Model.glyphFor(next.cat) + " " + Model.countdownText(next.ms, nowMs)) : (stopId ? " —" : " …"))

  readonly property color delayColor: "#d0764f"

  onApiKeyChanged: resetAndRefresh()
  onStopQueryChanged: resetAndRefresh()
  onProviderChanged: { vtToken = ""; resetAndRefresh() }
  onVtKeyChanged: { vtToken = ""; resetAndRefresh() }
  onVtSecretChanged: { vtToken = ""; resetAndRefresh() }

  // Västtrafik OAuth2 client-credentials token, refreshed one minute early.
  property string vtToken: ""
  property double vtTokenGoodUntil: 0
  property bool authFailed: false
  property string apiError: ""

  function resetAndRefresh() {
    stopId = ""
    stopName = ""
    departures = []
    lookupFailed = false
    authFailed = false
    apiError = ""
    Qt.callLater(refresh)
  }

  function refresh() {
    boardRetries = 0
    retryRefresh()
  }

  // The retry path runs the fetch flow without resetting boardRetries, so
  // scheduleBoardRetry's cap actually bounds consecutive failures.
  function retryRefresh() {
    nowMs = Date.now()
    if (!configured) return
    if (provider === "vasttrafik" && (vtToken === "" || nowMs > vtTokenGoodUntil)) {
      requestVtToken()
      return
    }
    if (stopId === "") {
      requestLookup()
      return
    }
    fetchBoard()
  }

  // Static curl pipelines. Every dynamic value (URL, key, token) enters via
  // Process.environment — curl imports secrets with `--variable %NAME` and
  // splices them server-side of argv, so nothing sensitive ever appears in
  // world-readable /proc/*/cmdline. The trailing `head -c` hard-caps how many
  // bytes of a hostile response StdioCollector will ever buffer; a truncated
  // body just fails JSON parsing and lands in the bounded retry path.
  // `--proto =https` pins every request to TLS. The scripts are string
  // literals with no interpolation, so user-controlled settings (stop names)
  // can never inject into the shell — they only travel inside $REQ_URL.
  readonly property string curlVtGet:
    "curl -fsS --max-time 10 --proto =https" +
    " --variable %REQ_URL --variable %VT_TOKEN" +
    " --expand-url \"{{REQ_URL}}\"" +
    " --expand-header \"Authorization: Bearer {{VT_TOKEN}}\"" +
    " | head -c 524288"
  readonly property string curlVtGetWithStatus:
    "curl -sS --max-time 10 --proto =https -w '\\n%{http_code}'" +
    " --variable %REQ_URL --variable %VT_TOKEN" +
    " --expand-url \"{{REQ_URL}}\"" +
    " --expand-header \"Authorization: Bearer {{VT_TOKEN}}\"" +
    " | head -c 524288"
  readonly property string curlResrobotGet:
    "curl -fsS --max-time 10 --proto =https" +
    " --variable %REQ_URL --variable %API_KEY" +
    " --expand-url \"{{REQ_URL}}&accessId={{API_KEY:url}}\"" +
    " | head -c 524288"
  readonly property string curlVtToken:
    "curl -fsS --max-time 10 --proto =https -X POST" +
    " -d grant_type=client_credentials" +
    " --variable %REQ_URL --variable %VT_BASIC" +
    " --expand-url \"{{REQ_URL}}\"" +
    " --expand-header \"Authorization: Basic {{VT_BASIC}}\"" +
    " | head -c 65536"

  function requestVtToken() {
    if (tokenProc.running) return
    tokenProc.environment = {
      REQ_URL: Model.VT_TOKEN_URL,
      VT_BASIC: Qt.btoa(vtKey + ":" + vtSecret)
    }
    tokenProc.command = ["bash", "-c", curlVtToken]
    tokenProc.running = true
  }

  function requestLookup() {
    if (lookupProc.running) return
    if (provider === "vasttrafik") {
      lookupProc.environment = { REQ_URL: Model.vtLookupUrl(stopQuery), VT_TOKEN: vtToken }
      lookupProc.command = ["bash", "-c", curlVtGetWithStatus]
    } else {
      lookupProc.environment = { REQ_URL: Model.lookupUrl(stopQuery), API_KEY: apiKey }
      lookupProc.command = ["bash", "-c", curlResrobotGet]
    }
    lookupProc.running = true
  }

  function fetchBoard() {
    if (boardProc.running) return
    if (provider === "vasttrafik") {
      boardProc.environment = { REQ_URL: Model.vtBoardUrl(stopId, 30), VT_TOKEN: vtToken }
      boardProc.command = ["bash", "-c", curlVtGet]
    } else {
      boardProc.environment = { REQ_URL: Model.boardUrl(stopId, 120, 30), API_KEY: apiKey }
      boardProc.command = ["bash", "-c", curlResrobotGet]
    }
    boardProc.running = true
  }

  function scheduleBoardRetry() {
    if (boardRetries >= 3) return
    boardRetries++
    retryTimer.restart()
  }

  Process {
    id: tokenProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var parsed = Model.parseVtToken(text)
        if (parsed) {
          root.authFailed = false
          root.vtToken = parsed.token
          root.vtTokenGoodUntil = Date.now() + parsed.expiresMs - 60000
          if (root.stopId === "") root.requestLookup()
          else root.fetchBoard()
        } else {
          root.authFailed = true
        }
      }
    }
  }

  Process {
    id: lookupProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var raw = String(text || "")
        if (root.provider === "vasttrafik") {
          var cut = raw.lastIndexOf("\n")
          var status = cut >= 0 ? parseInt(raw.slice(cut + 1), 10) : NaN
          if (cut >= 0) raw = raw.slice(0, cut)
          if (status === 401) { root.vtToken = ""; root.scheduleBoardRetry(); return }
          if (status === 403) {
            root.apiError = "Västtrafik says 403 Forbidden — subscribe your app to \"Planera Resa v4\" at developer.vasttrafik.se."
            return
          }
          if (!isNaN(status) && status >= 400) {
            root.apiError = "Västtrafik lookup failed (HTTP " + status + ")."
            return
          }
        }
        var matches = root.provider === "vasttrafik" ? Model.parseVtLookup(raw) : Model.parseLookup(raw)
        if (matches.length > 0) {
          root.lookupFailed = false
          root.apiError = ""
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
        var parsed = root.provider === "vasttrafik" ? Model.parseVtBoard(text) : Model.parseBoard(text)
        if (parsed.length > 0) {
          root.departures = parsed
          root.boardRetries = 0
          root.apiError = ""
        } else {
          // A Västtrafik empty response is most often an expired token:
          // drop it so the retry path re-authenticates.
          if (root.provider === "vasttrafik") root.vtToken = ""
          root.scheduleBoardRetry()
        }
      }
    }
  }

  Timer {
    id: retryTimer
    interval: 2500
    onTriggered: root.retryRefresh()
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
              textFormat: Text.PlainText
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

          Column {
            width: parent.width
            spacing: Style.space(4)

            Text {
              text: "SOURCE"
              color: Qt.darker(root.bar ? root.bar.foreground : Color.foreground, 1.5)
              font.family: root.bar ? root.bar.fontFamily : Style.font.family
              font.pixelSize: Style.font.caption
              font.letterSpacing: 1
            }

            Row {
              width: parent.width
              spacing: Style.space(8)

              Repeater {
                model: [
                  { key: "resrobot", title: "RESROBOT · ALL SWEDEN" },
                  { key: "vasttrafik", title: "VÄSTTRAFIK · REALTIME" }
                ]

                Rectangle {
                  required property var modelData
                  readonly property bool active: root.editProvider === modelData.key
                  width: (parent.width - Style.space(8)) / 2
                  height: Style.space(26)
                  radius: Style.cornerRadius
                  color: active ? Color.accent : "transparent"
                  border.width: active ? 0 : 1
                  border.color: Qt.darker(root.bar ? root.bar.foreground : Color.foreground, 1.8)

                  Text {
                    anchors.centerIn: parent
                    text: parent.modelData.title
                    color: parent.active ? Color.background : Qt.darker(root.bar ? root.bar.foreground : Color.foreground, 1.3)
                    font.family: root.bar ? root.bar.fontFamily : Style.font.family
                    font.pixelSize: Style.font.caption
                    font.letterSpacing: 1
                  }

                  MouseArea {
                    anchors.fill: parent
                    cursorShape: Qt.PointingHandCursor
                    onClicked: root.editProvider = parent.modelData.key
                  }
                }
              }
            }
          }

          FieldRow {
            id: stopRow
            width: parent.width
            label: "STOP"
            field.placeholderText: "e.g. Odenplan"
          }

          FieldRow {
            id: keyRow
            visible: root.editProvider === "resrobot"
            width: parent.width
            label: "TRAFIKLAB API KEY (RESROBOT V2.1)"
            field.placeholderText: "free at trafiklab.se"
          }

          FieldRow {
            id: vtKeyRow
            visible: root.editProvider === "vasttrafik"
            width: parent.width
            label: "VÄSTTRAFIK CLIENT KEY"
            field.placeholderText: "free at developer.vasttrafik.se"
          }

          FieldRow {
            id: vtSecretRow
            visible: root.editProvider === "vasttrafik"
            width: parent.width
            label: "VÄSTTRAFIK CLIENT SECRET"
            field.echoMode: TextInput.Password
          }

          Row {
            width: parent.width
            spacing: Style.space(10)

            FieldRow {
              id: refreshRow
              width: (parent.width - Style.space(10)) / 2
              label: root.editProvider === "vasttrafik" ? "REFRESH (MIN, 1–30)" : "REFRESH (MIN, 2–30)"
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
          visible: !root.editingSettings && root.configured && root.apiError !== ""
          width: parent.width - Style.space(32)
          anchors.horizontalCenter: parent.horizontalCenter
          textFormat: Text.PlainText
          text: root.apiError
          color: root.delayColor
          font.family: root.bar ? root.bar.fontFamily : Style.font.family
          font.pixelSize: Style.font.bodySmall
          wrapMode: Text.WordWrap
        }

        Text {
          visible: !root.editingSettings && root.configured && root.authFailed
          width: parent.width - Style.space(32)
          anchors.horizontalCenter: parent.horizontalCenter
          text: "Västtrafik authentication failed — check client key and secret."
          color: root.delayColor
          font.family: root.bar ? root.bar.fontFamily : Style.font.family
          font.pixelSize: Style.font.bodySmall
          wrapMode: Text.WordWrap
        }

        Text {
          visible: !root.editingSettings && root.configured && root.lookupFailed && root.apiError === ""
          width: parent.width - Style.space(32)
          anchors.horizontalCenter: parent.horizontalCenter
          textFormat: Text.PlainText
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
                    textFormat: Text.PlainText
                    text: modelData.line
                    color: Color.background
                    font.family: root.bar ? root.bar.fontFamily : Style.font.family
                    font.pixelSize: Style.font.bodySmall
                    font.bold: true
                  }
                }

                Text {
                  textFormat: Text.PlainText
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
          text: root.provider === "vasttrafik" ? "Data: Västtrafik (realtime)" : "Data: Trafiklab ResRobot"
          color: Qt.darker(root.bar ? root.bar.foreground : Color.foreground, 1.8)
          font.family: root.bar ? root.bar.fontFamily : Style.font.family
          font.pixelSize: Style.font.caption
        }
      }
    }
  }
}
