import QtQuick
import qs.Commons
import qs.Ui

// One workspace in the grid: a card holding a tile per window.
// Doubles as a drop target so windows can be dragged between workspaces.
BorderSurface {
  id: root

  required property int workspaceId
  property var workspace: null
  property bool focused: false
  property bool addWorkspace: false
  property bool drawer: false
  property bool keyboardSelected: false
  property var draggedToplevel: null
  property bool capturing: true
  // { x, y, width, height } of the workspace's monitor in logical pixels.
  property var monitorBounds: null
  // 0 in the grid, 1 when the card's stage covers the whole screen, which
  // puts every window where it sits on the desktop. The open and close
  // animations run it between the two.
  property real lift: 0
  // The screen the card lifts onto, in scene coordinates.
  property size screenSize: Qt.size(0, 0)
  readonly property real chrome: 1 - lift
  // Fades the card in and out with the rest of the overview.
  property real reveal: 1
  // The window Hyprland will focus here once the overview closes; empty for
  // the one this workspace last had focused.
  property string focusAddress: ""
  property var snapshots: null
  // Omarchy outlines windows with a border just outside their geometry. A
  // lifting card draws the same outline, so nothing pops in when the real
  // desktop takes over. The plugin cannot read Hyprland's settings, so these
  // follow Omarchy's defaults: 2px, the theme accent, and grey when inactive.
  readonly property real outlineWidth: 2
  readonly property color inactiveOutline: "#aa595959"
  readonly property string activeAddress: {
    if (root.focusAddress !== "") return root.focusAddress
    var windows = root.workspace ? root.workspace.toplevels.values : []
    var best = "", order = Infinity
    for (var i = 0; i < windows.length; i++) {
      var ipc = windows[i] ? windows[i].lastIpcObject : null
      var history = ipc ? Number(ipc.focusHistoryID) : NaN
      if (isFinite(history) && history < order) {
        order = history
        best = String(ipc.address || "")
      }
    }
    return best
  }
  // Hyprland has reported where this workspace's windows sit, so a lifted
  // card can put them on their real place.
  readonly property bool geometryReady: {
    if (!root.monitorBounds) return root.windowCount === 0
    var windows = root.workspace ? root.workspace.toplevels.values : []
    for (var i = 0; i < windows.length; i++) {
      var ipc = windows[i] ? windows[i].lastIpcObject : null
      if (!ipc || !ipc.at || !ipc.size) return false
    }
    return true
  }
  readonly property bool previewsReady: {
    var tiles = stage.children
    for (var i = 0; i < tiles.length; i++) {
      if (tiles[i].visible && tiles[i].frameReady === false) return false
    }
    return true
  }

  readonly property var toplevelModel: workspace ? workspace.toplevels : []
  readonly property int windowCount: workspace ? workspace.toplevels.values.length : 0
  readonly property bool occupied: windowCount > 0
  readonly property real monitorAspect: monitorBounds && monitorBounds.height > 0
    ? monitorBounds.width / monitorBounds.height : 1.55

  // Where each window sits, as fractions of the monitor. Falls back to an even
  // grid when Hyprland has no geometry for a window (e.g. it just mapped).
  readonly property var layoutRects: {
    var windows = root.workspace ? root.workspace.toplevels.values : []
    var bounds = root.monitorBounds
    var usable = bounds && bounds.width > 0 && bounds.height > 0
    var rects = []

    // Stored windows are individual thumbnails, not a miniature desktop.
    if (root.drawer) {
      for (var d = 0; d < windows.length; d++)
        rects.push({ x: d / windows.length, y: 0,
          width: 1 / windows.length, height: 1, floating: false })
      return rects
    }

    var resolved = 0

    for (var i = 0; i < windows.length; i++) {
      var ipc = usable && windows[i] ? windows[i].lastIpcObject : null
      if (ipc && root.behindItsGroup(ipc, windows)) {
        rects.push(null)
        continue
      }
      if (!ipc || !ipc.at || !ipc.size || ipc.size[0] <= 0 || ipc.size[1] <= 0) {
        // Hyprland announces a window before its geometry is queried. Hold
        // that one tile back rather than dropping the whole card to a grid.
        rects.push(null)
        continue
      }
      resolved += 1
      rects.push({
        x: (ipc.at[0] - bounds.x) / bounds.width,
        y: (ipc.at[1] - bounds.y) / bounds.height,
        width: ipc.size[0] / bounds.width,
        height: ipc.size[1] / bounds.height,
        floating: ipc.floating === true
      })
    }

    if (resolved > 0) return rects

    var columns = windows.length === 2 ? 2 : Math.max(1, Math.ceil(Math.sqrt(windows.length)))
    var rows = Math.max(1, Math.ceil(windows.length / columns))
    var fallback = []
    for (var j = 0; j < windows.length; j++) {
      fallback.push({
        x: (j % columns) / columns,
        y: Math.floor(j / columns) / rows,
        width: 1 / columns,
        height: 1 / rows,
        floating: false
      })
    }
    return fallback
  }

  // Hyprland reports every member of a tabbed group at the same geometry, so
  // drawing all of them stacks the group into a single smear. Only the tab on
  // top is worth a tile.
  //
  // ponytail: focus history is the one field in the client IPC that tells
  // group members apart — neither `hidden` nor the `grouped` order does.
  // Swap it for an active-member field if Hyprland ever exposes one.
  function behindItsGroup(ipc, windows) {
    var group = ipc.grouped
    if (!group || group.length < 2) return false

    var order = Number(ipc.focusHistoryID)
    if (!isFinite(order)) return false

    for (var i = 0; i < windows.length; i++) {
      var other = windows[i] ? windows[i].lastIpcObject : null
      if (!other || other.address === ipc.address) continue
      if (group.indexOf(other.address) === -1) continue
      if (Number(other.focusHistoryID) < order) return true
    }
    return false
  }

  // How far to slide the tiles, as fractions of the monitor, so the box around
  // all of them sits in the middle of the stage. A lone window or a layout
  // pushed aside by the bar would otherwise hang off-centre in the card.
  readonly property var groupOffset: {
    var minX = Infinity, minY = Infinity, maxX = -Infinity, maxY = -Infinity

    for (var i = 0; i < layoutRects.length; i++) {
      var rect = layoutRects[i]
      if (!rect) continue
      minX = Math.min(minX, rect.x)
      minY = Math.min(minY, rect.y)
      maxX = Math.max(maxX, rect.x + rect.width)
      maxY = Math.max(maxY, rect.y + rect.height)
    }

    // Lifted onto the screen, windows go back to where they really are.
    if (!isFinite(minX)) return { x: 0, y: 0 }
    return { x: (0.5 - (minX + maxX) / 2) * chrome, y: (0.5 - (minY + maxY) / 2) * chrome }
  }

  // A preview box whose edges fall between physical pixels makes the live
  // capture resample, which smears terminal text on a fractionally scaled
  // monitor. Round to the device pixel grid instead. Not while lifted: the
  // card is scaled up then, and so would be the rounding, shifting windows
  // off their place on the desktop.
  function snap(value) {
    if (root.lift > 0) return value
    var ratio = Screen.devicePixelRatio > 0 ? Screen.devicePixelRatio : 1
    return Math.round(value * ratio) / ratio
  }

  // Where a window's tile sits on the stage, in card coordinates.
  function tileBox(rect) {
    if (!rect) return { x: 0, y: 0, width: 1, height: 1 }
    return {
      x: root.snap((rect.x + root.groupOffset.x) * stage.width + stage.inset),
      y: root.snap((rect.y + root.groupOffset.y) * stage.height + stage.inset),
      width: Math.max(1, root.snap(rect.width * stage.width - stage.inset * 2)),
      height: Math.max(1, root.snap(rect.height * stage.height - stage.inset * 2))
    }
  }

  readonly property int draggedSourceWorkspaceId: draggedToplevel && draggedToplevel.workspace
    ? Number(draggedToplevel.workspace.id) : -1
  readonly property bool dragActive: draggedToplevel !== null
    && String(draggedToplevel.address || "") !== ""
    && (drawer || (workspaceId > 0 && workspaceId <= 10))
  readonly property bool foreignDrag: dragActive && draggedSourceWorkspaceId !== workspaceId
  readonly property bool validDropTarget: dragActive && (foreignDrag || (!drawer && windowCount > 1))
  readonly property bool dropHovered: foreignDrag && dropArea.containsDrag
    && root.dropTargetPreview === null
  readonly property real accentBorderWidth: Math.max(Style.space(2), Style.focusBorderWidth)
  readonly property var normalBorderSpec: drawer
    ? Border.flat(keyboardSelected ? Color.accent : "transparent", keyboardSelected ? root.accentBorderWidth : 0)
    : focused
    ? Border.flat(Color.accent, root.accentBorderWidth)
    : (keyboardSelected
      ? Border.withWidth(Border.controlSpec("hover-cursor", Color.menu.text, Color.accent), Math.max(1, Style.hoverBorderWidth))
      : (occupied
        ? Border.surfaceSpec("menu", "border", Color.menu.border, Math.max(1, Style.normalBorderWidth))
        : Border.flat(Util.alpha(Color.menu.border, 0.35), Math.max(1, Style.normalBorderWidth))))

  property var dropTargetPreview: null
  property string dropTargetDirection: ""

  // Which tile is under the pointer, and which side of it the window would
  // take. Grid children are WindowPreview items laid out inside previewArea.
  function updateDropTarget(cardX, cardY) {
    // The drawer is storage, not a numbered workspace with directional tiling.
    if (root.drawer || !validDropTarget) {
      root.dropTargetPreview = null
      root.dropTargetDirection = ""
      return
    }

    var local = stage.mapFromItem(root, cardX, cardY)
    var tile = stage.childAt(local.x, local.y)
    if (!tile || tile.width <= 0 || tile.height <= 0) {
      root.dropTargetPreview = null
      root.dropTargetDirection = ""
      return
    }

    var dragged = root.draggedToplevel ? String(root.draggedToplevel.address || "") : ""
    if (tile.toplevel && dragged !== "" && String(tile.toplevel.address || "") === dragged) {
      root.dropTargetPreview = null
      root.dropTargetDirection = ""
      return
    }

    var dx = (local.x - tile.x) / tile.width - 0.5
    var dy = (local.y - tile.y) / tile.height - 0.5
    root.dropTargetPreview = tile
    root.dropTargetDirection = Math.abs(dx) >= Math.abs(dy)
      ? (dx < 0 ? "l" : "r")
      : (dy < 0 ? "u" : "d")
  }

  function clearDropTarget() {
    root.dropTargetPreview = null
    root.dropTargetDirection = ""
  }

  signal workspaceActivated()
  signal closeRequested()
  signal windowActivated(var toplevel)
  signal windowDragStarted(var toplevel)
  signal windowDragFinished(var toplevel)
  signal windowDropped(var toplevel)
  signal windowDroppedNextTo(var toplevel, var target, string direction)
  signal windowDragMoved(point scenePosition)

  radius: Style.cornerRadius * chrome
  color: drawer
    ? Util.alpha(Color.menu.background, 0.4)
    : Util.alpha(Color.menu.background, (focused ? 1 : (occupied ? 0.82 : 0.62)) * chrome)
  borderSpec: lift > 0
    ? Border.flat(Util.alpha(Color.accent, chrome), root.accentBorderWidth)
    : dropHovered
    ? Border.withWidth(Border.controlSpec("focus", Color.menu.text, Color.accent), Math.max(Style.space(2), Style.focusBorderWidth))
    : (foreignDrag
      ? Border.withWidth(Border.controlSpec("hover-cursor", Color.menu.text, Color.accent), root.accentBorderWidth)
      : normalBorderSpec)
  clip: true
  opacity: (focused || keyboardSelected || dragActive || lift > 0 ? 1 : 0.74) * reveal

  // Off while the overview fades: a Behavior restarted on every frame of
  // another animation holds its start value until that animation ends.
  Behavior on opacity {
    enabled: root.reveal >= 1
    NumberAnimation { duration: 90 }
  }

  // Scale the stage up to the screen and slide it onto it. Both terms run
  // linearly with lift, so every point travels in a straight line.
  readonly property point scenePosition: {
    var _ = [x, y, width, height, parent ? parent.x : 0, parent ? parent.y : 0]
    return parent ? parent.mapToItem(null, x, y) : Qt.point(x, y)
  }
  readonly property real fullScaleX: stage.width > 0 ? screenSize.width / stage.width : 1
  readonly property real fullScaleY: stage.height > 0 ? screenSize.height / stage.height : 1
  transform: [
    Scale {
      xScale: 1 + (root.fullScaleX - 1) * root.lift
      yScale: 1 + (root.fullScaleY - 1) * root.lift
    },
    Translate {
      x: -(root.scenePosition.x + root.fullScaleX * (previewArea.x + stage.x)) * root.lift
      y: -(root.scenePosition.y + root.fullScaleY * (previewArea.y + stage.y)) * root.lift
    }
  ]

  MouseArea {
    anchors.fill: parent
    z: 1
    cursorShape: Qt.PointingHandCursor
    onClicked: root.workspaceActivated()
  }

  Rectangle {
    anchors.fill: parent
    z: 2
    opacity: root.chrome
    color: root.dropHovered
      ? Style.selectedFillFor(Color.menu.text, Color.accent)
      : (root.foreignDrag || root.keyboardSelected
        ? Style.hoverFillFor(Color.menu.text, Color.accent)
        : (root.focused ? Util.alpha(Color.accent, 0.07) : "transparent"))

    Behavior on color { ColorAnimation { duration: 60 } }
  }

  Text {
    visible: !root.occupied && !root.addWorkspace && !root.drawer
    anchors.centerIn: previewArea
    text: "Empty"
    textFormat: Text.PlainText
    color: Color.menu.text
    opacity: 0.42 * root.chrome
    font.family: Style.font.menuFamily
    font.pixelSize: Style.font.body
  }

  Row {
    id: drawerLabel
    visible: root.drawer
    z: 6
    anchors.left: parent.left
    anchors.leftMargin: Style.spacing.md
    anchors.verticalCenter: parent.verticalCenter
    spacing: Style.spacing.sm

    Rectangle {
      width: Style.space(16)
      height: Style.space(12)
      anchors.verticalCenter: parent.verticalCenter
      color: "transparent"
      border.color: Color.menu.text
      radius: Style.space(2)
      opacity: 0.7
      Rectangle {
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.top: parent.top
        anchors.topMargin: Style.space(3)
        width: Style.space(6)
        height: Math.max(1, Style.space(1))
        color: Color.menu.text
      }
    }
    Text {
      text: "Drawer"
      color: Color.menu.text
      font.family: Style.font.menuFamily
      font.pixelSize: Style.font.body
    }
  }

  Item {
    id: previewArea
    visible: !root.addWorkspace
    z: 5
    anchors.fill: parent
    anchors.margins: Style.spacing.md
    anchors.leftMargin: root.drawer ? drawerLabel.width + Style.spacing.md * 2 : Style.spacing.md

    // The stage keeps the monitor's aspect ratio, so a tall split reads as a
    // tall split instead of being stretched to the card.
    Item {
      id: stage
      width: root.snap(Math.min(parent.width,
        parent.height * root.monitorAspect * (root.drawer ? Math.max(1, root.windowCount) : 1)))
      height: root.snap(root.drawer ? parent.height : width / root.monitorAspect)
      x: root.drawer ? 0 : root.snap((parent.width - width) / 2)
      y: root.snap((parent.height - height) / 2)

      readonly property real inset: root.drawer ? Style.spacing.sm / 2 : Math.max(1, Style.space(2)) / 2 * root.chrome

      // Hyprland's window outlines, shown only while the card is lifted and
      // drawn at the screen's pixel width whatever the card's scale.
      Repeater {
        model: root.lift > 0 ? root.toplevelModel : []

        Rectangle {
          required property var modelData
          required property int index

          readonly property var rect: root.layoutRects[index] || null
          readonly property var box: root.tileBox(rect)
          readonly property real thickness: root.outlineWidth / Math.max(1, root.fullScaleX)

          visible: rect !== null
          enabled: false
          x: box.x - thickness
          y: box.y - thickness
          width: box.width + thickness * 2
          height: box.height + thickness * 2
          z: rect && rect.floating ? 2 : 0
          color: "transparent"
          border.width: thickness
          border.color: String(modelData.address || "") === root.activeAddress
            || "0x" + String(modelData.address || "") === root.activeAddress
            ? Color.accent : root.inactiveOutline
          opacity: root.lift
        }
      }

      Repeater {
        model: root.toplevelModel

        WindowPreview {
          id: previewItem
          required property var modelData
          required property int index

          readonly property var rect: root.layoutRects[index] || null
          readonly property var box: root.tileBox(rect)

          visible: rect !== null
          x: box.x
          y: box.y
          width: box.width
          height: box.height
          z: rect && rect.floating ? 2 : 1

          toplevel: modelData
          capturing: root.capturing
          snapshots: root.snapshots
          chrome: root.chrome
          dropDirection: root.dropTargetPreview === previewItem ? root.dropTargetDirection : ""
          onActivated: root.windowActivated(modelData)
          onDragStarted: root.windowDragStarted(modelData)
          onDragFinished: root.windowDragFinished(modelData)
          onDragMoved: function(scenePosition) { root.windowDragMoved(scenePosition) }
        }
      }
    }
  }

  Text {
    visible: root.addWorkspace
    anchors.centerIn: parent
    z: 3
    text: "+"
    textFormat: Text.PlainText
    color: Color.menu.text
    opacity: (root.dropHovered ? 1 : 0.58) * root.chrome
    font.family: Style.font.menuFamily
    font.pixelSize: Style.font.displayLarge
    horizontalAlignment: Text.AlignHCenter
    verticalAlignment: Text.AlignVCenter
  }

  HoverHandler { id: cardHover }

  PanelActionButton {
    id: closeButton
    property bool pointerHovered: false
    onHovered: function(isHovered) { pointerHovered = isHovered }
    anchors.top: parent.top
    anchors.right: parent.right
    anchors.margins: Style.spacing.sm
    z: 30
    readonly property bool revealed: cardHover.hovered && root.occupied
      && !root.drawer && !root.addWorkspace && !root.dragActive && root.lift === 0
    opacity: revealed ? 1 : 0
    visible: opacity > 0
    enabled: revealed
    Behavior on opacity { NumberAnimation { duration: 90 } }
    iconText: "×"
    fontSize: Style.font.icon * 1.6
    foreground: Color.menu.text
    hoverColor: Color.urgent
    color: "transparent"
    onClicked: root.closeRequested()

    PanelToolTip {
      visible: closeButton.pointerHovered && closeButton.enabled
      text: "Close workspace and its " + root.windowCount
        + (root.windowCount === 1 ? " window" : " windows")
      x: (closeButton.width - width) / 2
      y: -height - Style.space(16)
    }
  }

  DropArea {
    id: dropArea
    anchors.fill: parent
    z: 20
    keys: ["ecylmz.spaceview-window"]
    enabled: root.validDropTarget

    onPositionChanged: function(drag) { root.updateDropTarget(drag.x, drag.y) }
    onEntered: function(drag) { root.updateDropTarget(drag.x, drag.y) }
    onExited: root.clearDropTarget()

    onDropped: function(drop) {
      var target = root.dropTargetPreview
      var direction = root.dropTargetDirection
      root.clearDropTarget()

      if (!root.validDropTarget || !drop.source || !drop.source.toplevel) {
        drop.accepted = false
        return
      }

      if (target && target.toplevel && direction !== "") {
        drop.acceptProposedAction()
        root.windowDroppedNextTo(drop.source.toplevel, target.toplevel, direction)
      } else if (root.foreignDrag) {
        drop.acceptProposedAction()
        root.windowDropped(drop.source.toplevel)
      } else {
        drop.accepted = false
      }
    }
  }
}
