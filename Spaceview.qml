import QtQuick
import Quickshell
import Quickshell.Hyprland
import Quickshell.Wayland
import qs.Commons
import qs.Ui

// Fullscreen workspace overview. Summoned over shell IPC:
//   omarchy-shell shell toggle ecylmz.spaceview
//
// Hyprland is configured in Lua here, so every dispatch goes through the
// hl.dsp.* form; the classic "workspace 3" syntax is a Lua syntax error.
Item {
  id: root

  property string omarchyPath: Quickshell.env("OMARCHY_PATH")
  property var shell: null
  property var manifest: null
  property bool opened: false
  property var targetScreen: Quickshell.screens.length > 0 ? Quickshell.screens[0] : null
  property var draggedToplevel: null
  // Windows take a detour through this hidden workspace when they are
  // repositioned inside the workspace they already live on.
  readonly property string parkingWorkspace: "special:spaceview-move"
  readonly property var layoutEvents: [
    "openwindow", "closewindow", "movewindow", "movewindowv2",
    "workspace", "workspacev2", "createworkspace", "createworkspacev2",
    "destroyworkspace", "destroyworkspacev2", "moveworkspace", "moveworkspacev2",
    "activespecial", "activespecialv2", "changefloatingmode", "fullscreen", "togglegroup", "moveintogroup", "moveoutofgroup"
  ]
  property var pendingReposition: null
  property var pendingActivation: null
  // What the user asked for while a reposition was still in flight, so
  // finishing that move does not drag them back to where they started.
  property int requestedWorkspaceId: -1
  property string requestedWindowAddress: ""
  property point dragScenePosition: Qt.point(0, 0)
  property int selectedCardIndex: -1

  // Open and close animation. The lifted card is the workspace on the desktop
  // behind the overview: at lift 1 it covers the screen with every window
  // where it really sits, over the wallpaper; at 0 it rests in the grid.
  // reveal fades the rest of the overview in after it, and stageOpacity the
  // whole overview where no card can lift (the drawer is open over it).
  property bool closing: false
  property bool waitingToReveal: false
  property int liftedWorkspaceId: -1
  // Where a selection is taking us, so closing lifts that card instead of
  // the current one. 0 when nothing was selected.
  property int exitWorkspaceId: 0
  property real lift: 0
  property real reveal: 1
  property real stageOpacity: 1
  readonly property int liftDuration: 350
  // When leaving switched workspace behind the overview, Hyprland's own
  // workspace slide may still be finishing as the card lands. The overview
  // already shows the end state, so it holds it until the slide has settled.
  readonly property int workspaceSlideSettle: 520
  property real switchedAt: 0
  // Focusing a window makes Hyprland warp the cursor to its centre. When a
  // window is picked with the pointer, the cursor goes back to where the hand
  // left it: the last place the overview saw it.
  property var cursorLanding: null
  // The grid as it stood when closing began: switching workspace behind the
  // closing overview must not reshuffle the cards under the animation.
  property var frozenCards: null

  readonly property var backgroundService: {
    var _ = root.shell ? root.shell.services : null
    return root.shell && typeof root.shell.serviceFor === "function"
      ? root.shell.serviceFor("omarchy.background") : null
  }
  readonly property string wallpaperPath: {
    var service = root.backgroundService
    var path = service ? String(service.displayedBackground || service.currentBackground || "") : ""
    return path || Quickshell.env("HOME") + "/.local/state/omarchy/current/background"
  }

  readonly property var workspaceModel: root.frozenCards ? root.frozenCards.ids : root.workspaceIds()
  readonly property int workspaceCount: workspaceModel.length
  readonly property int nextWorkspaceId: root.frozenCards ? root.frozenCards.next : root.nextWorkspaceAfter(workspaceModel)
  readonly property var overviewCardModel: {
    var ids = workspaceModel.slice()
    if (nextWorkspaceId > 0) ids.push(nextWorkspaceId)
    return ids
  }
  // The cards the grid shows, kept in step with overviewCardModel by edits
  // rather than replaced: a Repeater rebuilds every card when its model is
  // swapped, restarting every live capture behind an app icon.
  ListModel { id: cardList }

  // Pictures of windows taken as their drag begins; see WindowPreview.
  QtObject {
    id: windowSnapshots
    property var frames: ({})
  }

  function syncCardList() {
    var ids = root.overviewCardModel
    for (var i = cardList.count - 1; i >= 0; i--) {
      if (ids.indexOf(cardList.get(i).cardId) === -1) cardList.remove(i)
    }
    for (var j = 0; j < ids.length; j++) {
      var found = -1
      for (var k = j; k < cardList.count; k++) {
        if (cardList.get(k).cardId === ids[j]) { found = k; break }
      }
      if (found === -1) cardList.insert(j, { cardId: ids[j] })
      else if (found !== j) cardList.move(found, j, 1)
    }
    if (cardList.count > ids.length) cardList.remove(ids.length, cardList.count - ids.length)
  }

  onOverviewCardModelChanged: root.syncCardList()
  Component.onCompleted: root.syncCardList()

  readonly property var drawerWorkspace: root.findDrawerWorkspace()
  readonly property int gridCardCount: overviewCardModel.length
  readonly property int cardCount: gridCardCount + 1
  readonly property real drawerHeight: Math.min(Style.space(85), availableHeight * 0.12)
  readonly property real drawerSpace: drawerHeight + gridSpacing
  readonly property var defaultMonitorBounds: root.monitorBoundsFor(-1)
  readonly property real cardAspectRatio: defaultMonitorBounds && defaultMonitorBounds.height > 0
    ? defaultMonitorBounds.width / defaultMonitorBounds.height : 1.55
  readonly property real outerMargin: Math.max(Style.gapsOut, Style.spacing.panelPadding)
  readonly property real gridSpacing: Style.spacing.lg
  // Hyprland's struts for the monitor we draw on, in logical pixels:
  // [left, top, right, bottom]. The overlay covers the whole screen, so the
  // grid has to step around the bar itself.
  readonly property var reservedInsets: {
    var monitors = Hyprland.monitors ? Hyprland.monitors.values : []
    var wanted = root.targetScreen ? root.targetScreen.name : ""

    for (var i = 0; i < monitors.length; i++) {
      var ipc = monitors[i] ? monitors[i].lastIpcObject : null
      if (!ipc || String(ipc.name || "") !== wanted) continue
      var reserved = ipc.reserved
      if (!reserved || reserved.length < 4) break
      return {
        left: reserved[0] || 0,
        top: reserved[1] || 0,
        right: reserved[2] || 0,
        bottom: reserved[3] || 0
      }
    }

    return { left: 0, top: 0, right: 0, bottom: 0 }
  }
  readonly property real availableWidth: Math.max(1, panel.width
    - reservedInsets.left - reservedInsets.right - outerMargin * 2)
  readonly property real availableHeight: Math.max(1, panel.height
    - reservedInsets.top - reservedInsets.bottom - outerMargin * 2)
  // Keep up to three cards on one row; cardWidth scales them to fit.
  readonly property int columns: Math.max(1, Math.min(gridCardCount,
    Math.max(3, Math.ceil(Math.sqrt(gridCardCount * availableWidth / availableHeight / cardAspectRatio)))))
  readonly property int rows: Math.max(1, Math.ceil(gridCardCount / columns))
  readonly property real cardWidth: Math.max(1, Math.min(
    Style.space(520),
    (availableWidth - gridSpacing * (columns - 1)) / columns,
    ((availableHeight - drawerSpace - gridSpacing * (rows - 1)) / rows) * cardAspectRatio))
  readonly property real cardHeight: Math.max(1, cardWidth / cardAspectRatio)

  // Logical bounds of the monitor a workspace lives on, used to scale window
  // geometry into each card. Falls back to the focused monitor.
  function monitorBoundsFor(workspaceId) {
    var workspace = root.workspaceById(workspaceId)
    var wanted = workspace && workspace.lastIpcObject
      ? String(workspace.lastIpcObject.monitor || "") : ""
    var monitors = Hyprland.monitors ? Hyprland.monitors.values : []
    var found = null

    for (var i = 0; i < monitors.length; i++) {
      var ipc = monitors[i] ? monitors[i].lastIpcObject : null
      if (ipc && wanted && String(ipc.name || "") === wanted) { found = ipc; break }
    }

    if (!found && Hyprland.focusedMonitor) found = Hyprland.focusedMonitor.lastIpcObject
    if (!found || !found.width || !found.height) return null

    var scale = found.scale > 0 ? found.scale : 1
    return {
      x: found.x || 0,
      y: found.y || 0,
      width: found.width / scale,
      height: found.height / scale
    }
  }

  function workspaceById(id) {
    var values = Hyprland.workspaces.values
    for (var i = 0; i < values.length; i++) {
      if (values[i].id === id) return values[i]
    }
    return null
  }

  function findDrawerWorkspace() {
    var values = Hyprland.workspaces.values
    for (var i = 0; i < values.length; i++) {
      var ipc = values[i].lastIpcObject
      if (ipc && ipc.name === "special:scratchpad") return values[i]
    }
    return null
  }

  function drawerIsOpen() {
    var monitor = Hyprland.focusedMonitor
    var ipc = monitor ? monitor.lastIpcObject : null
    return !!(ipc && ipc.specialWorkspace && ipc.specialWorkspace.name === "special:scratchpad")
  }

  function activateDrawer() {
    if (root.closing) return
    root.exitWorkspaceId = -1
    root.flushPendingReposition()
    root.dismissThenActivate(function() {
      if (!root.drawerIsOpen())
        Hyprland.dispatch('hl.dsp.workspace.toggle_special("scratchpad")')
    })
  }

  function moveWindowToDrawer(toplevel) {
    var address = root.normalizedAddress(toplevel)
    var workspace = toplevel && toplevel.workspace
    var ipc = workspace ? workspace.lastIpcObject : null
    if (!address || (ipc && ipc.name === "special:scratchpad")) return false
    Hyprland.dispatch('hl.dsp.window.move({ workspace = "special:scratchpad", window = "address:'
      + address + '", follow = false })')
    root.refreshSoon()
    return true
  }

  // Hide empty workspaces, except the current one so it remains selectable.
  function workspaceIds() {
    var ids = []
    var focused = Hyprland.focusedWorkspace
    var values = Hyprland.workspaces.values

    for (var i = 0; i < values.length; i++) {
      var workspace = values[i]
      var id = workspace.id
      // Hyprland can briefly list a recreated workspace twice.
      if (id > 0 && id <= 10 && ids.indexOf(id) === -1
          && (workspace.toplevels.values.length > 0 || (focused && id === focused.id)))
        ids.push(id)
    }

    ids.sort(function(left, right) { return left - right })
    return ids
  }

  function nextWorkspaceAfter(ids) {
    // Reuse an empty slot, including when workspace 10 is already occupied.
    for (var id = 1; id <= 10; id++) {
      if (ids.indexOf(id) === -1) return id
    }
    return -1
  }

  function cardIndexAfterMove(index, dx, dy, count, columnCount) {
    if (count <= 0) return -1
    var current = Math.max(0, Math.min(index, count - 1))
    var cols = Math.max(1, columnCount)
    var row = Math.floor(current / cols)
    var column = current % cols

    if (dx < 0) return Math.max(row * cols, current - 1)
    if (dx > 0) return Math.min(Math.min(row * cols + cols - 1, count - 1), current + 1)

    var targetRow = Math.max(0, Math.min(Math.ceil(count / cols) - 1, row + dy))
    return Math.min(targetRow * cols + column, count - 1)
  }

  function focusedCardIndex() {
    var focused = Hyprland.focusedWorkspace
    return focused ? root.workspaceModel.indexOf(focused.id) : -1
  }

  function initialSelectedCardIndex() {
    if (root.drawerIsOpen()) return root.gridCardCount
    var index = root.focusedCardIndex()
    if (index >= 0) return index
    return root.cardCount > 0 ? 0 : -1
  }

  function moveCardSelection(dx, dy) {
    var index = root.selectedCardIndex
    if (index === root.gridCardCount) {
      if (dy < 0) root.selectedCardIndex = root.gridCardCount - 1
    } else if (dy > 0
        && Math.floor(index / root.columns) === root.rows - 1) {
      root.selectedCardIndex = root.gridCardCount
    } else {
      root.selectedCardIndex = root.cardIndexAfterMove(
        index, dx, dy, root.gridCardCount, root.columns)
    }
  }

  function activateSelectedCard() {
    var index = root.selectedCardIndex
    if (index < 0 || index >= root.cardCount) return
    if (index === root.gridCardCount)
      root.activateDrawer()
    else if (root.nextWorkspaceId > 0 && index === root.workspaceCount)
      root.activateWorkspace(root.nextWorkspaceId)
    else
      root.activateWorkspace(root.overviewCardModel[index])
  }

  function normalizedAddress(toplevel) {
    var address = String((toplevel && toplevel.address) || "").trim()
    if (!address.match(/^(0x)?[0-9a-fA-F]+$/)) return ""
    return address.indexOf("0x") === 0 ? address : "0x" + address
  }

  function sourceWorkspaceId(toplevel) {
    return toplevel && toplevel.workspace ? Number(toplevel.workspace.id) : -1
  }

  function focusedScreen() {
    var monitor = Hyprland.focusedMonitor
    var screens = Quickshell.screens || []
    if (monitor) {
      for (var i = 0; i < screens.length; i++) {
        if (screens[i] && screens[i].name === monitor.name) return screens[i]
      }
    }
    return screens.length > 0 ? screens[0] : null
  }

  // Hyprland re-tiles asynchronously, so poll its geometry a few times after
  // a move instead of reading stale positions once.
  function refreshSoon() {
    settleTimer.ticks = 0
    settleTimer.restart()
  }

  // Safety net for a reposition that was cut short in an earlier session.
  function rescueParkedWindows() {
    var all = Hyprland.toplevels ? Hyprland.toplevels.values : []
    var fallbackId = Hyprland.focusedWorkspace ? Hyprland.focusedWorkspace.id : 1

    for (var i = 0; i < all.length; i++) {
      var ipc = all[i] ? all[i].lastIpcObject : null
      var name = ipc && ipc.workspace ? String(ipc.workspace.name || "") : ""
      if (name !== root.parkingWorkspace) continue

      var address = root.normalizedAddress(all[i])
      if (address)
        Hyprland.dispatch("hl.dsp.window.move({ workspace = \"" + fallbackId
          + "\", window = \"address:" + address + "\", follow = false })")
    }
  }

  function focusedWorkspaceId() {
    return Hyprland.focusedWorkspace ? Hyprland.focusedWorkspace.id : -1
  }

  // A card can lift only onto a desktop it matches: a numbered workspace
  // shown in the grid, with no drawer drawn over it.
  function liftableWorkspace(workspaceId) {
    if (workspaceId <= 0 || workspaceId > 10 || root.drawerIsOpen()) return -1
    return root.overviewCardModel.indexOf(workspaceId) !== -1 ? workspaceId : -1
  }

  function cardFor(workspaceId) {
    var index = root.overviewCardModel.indexOf(workspaceId)
    return index >= 0 ? cardRepeater.itemAt(index) : null
  }

  // The overview stays invisible until the lifted card shows real frames and
  // the wallpaper has decoded, so its first frame matches the desktop.
  function revealWhenReady() {
    if (!root.waitingToReveal) return
    var card = root.cardFor(root.liftedWorkspaceId)
    if (card && (!card.previewsReady || !card.geometryReady)) return
    if (wallpaper.path !== "" && !wallpaper.video && !wallpaper.ready && !wallpaper.failed) return
    root.startOpenAnimation()
  }

  function startOpenAnimation() {
    root.waitingToReveal = false
    revealTimeout.stop()
    closeAnimation.stop()
    if (root.liftedWorkspaceId > 0) root.stageOpacity = 1
    openAnimation.restart()
  }

  // Leaving for another workspace: switch to it now, hidden behind the
  // overview, so the desktop already shows it when the lifted card lands.
  // Window focus still waits for the unmap; the exclusive grab refuses it.
  function leaveFor(workspaceId) {
    root.exitWorkspaceId = workspaceId
    if (root.liftableWorkspace(workspaceId) > 0 && workspaceId !== root.focusedWorkspaceId()) {
      root.switchedAt = Date.now()
      Hyprland.dispatch("hl.dsp.focus({ workspace = \"" + workspaceId + "\" })")
    }
  }

  function open() {
    var reopening = root.opened || root.closing
    closeAnimation.stop()
    slideSettleTimer.stop()
    root.switchedAt = 0
    root.cursorLanding = null
    root.closing = false
    root.frozenCards = null
    root.exitWorkspaceId = 0
    root.pendingActivation = null
    windowSnapshots.frames = ({})
    Hyprland.refreshToplevels()
    Hyprland.refreshWorkspaces()
    Hyprland.refreshMonitors()
    rescueTimer.restart()
    root.targetScreen = root.focusedScreen()
    root.draggedToplevel = null
    root.requestedWorkspaceId = -1
    root.requestedWindowAddress = ""
    root.selectedCardIndex = root.initialSelectedCardIndex()
    root.opened = true
    Qt.callLater(function() { keyCatcher.forceActiveFocus() })

    // Reopened mid-close: play back from wherever the close got to.
    if (reopening) {
      root.startOpenAnimation()
      return
    }
    root.liftedWorkspaceId = root.liftableWorkspace(root.focusedWorkspaceId())
    root.lift = root.liftedWorkspaceId > 0 ? 1 : 0
    root.reveal = root.liftedWorkspaceId > 0 ? 0 : 1
    root.stageOpacity = 0
    root.waitingToReveal = true
    revealTimeout.restart()
    Qt.callLater(root.revealWhenReady)
  }

  function close() {
    // Finish a parked reposition rather than stranding the window on the
    // hidden workspace when the overview is dismissed mid-move.
    root.flushPendingReposition()

    root.draggedToplevel = null
    root.selectedCardIndex = -1
    if (!root.opened) return

    // Hold the panel up while the chosen card grows back over the screen.
    var target = root.exitWorkspaceId !== 0 ? root.exitWorkspaceId : root.focusedWorkspaceId()
    root.exitWorkspaceId = 0
    root.closing = panel.visible
    root.opened = false
    if (!root.closing) return

    root.frozenCards = { ids: root.workspaceModel, next: root.nextWorkspaceId }

    root.waitingToReveal = false
    revealTimeout.stop()
    openAnimation.stop()
    root.liftedWorkspaceId = root.liftableWorkspace(target)
    closeAnimation.restart()
  }

  // Called when a window is picked with the pointer, before it is activated.
  function rememberCursor() {
    root.cursorLanding = pointer.hovered ? pointer.point.scenePosition : null
  }

  function followCursor() {
    if (root.closing && root.cursorLanding && pointer.hovered)
      root.cursorLanding = pointer.point.scenePosition
  }

  // The monitor's place in Hyprland's global layout, for cursor moves.
  function moveCursorTo(point) {
    var bounds = root.monitorBoundsFor(-1)
    var x = Math.round(point.x + (bounds ? bounds.x : 0))
    var y = Math.round(point.y + (bounds ? bounds.y : 0))
    Hyprland.dispatch("hl.dsp.cursor.move({ x = " + x + ", y = " + y + " })")
  }

  function closeAnimationFinished() {
    var wait = root.switchedAt > 0 ? root.workspaceSlideSettle - (Date.now() - root.switchedAt) : 0
    root.switchedAt = 0
    if (wait > 0) {
      slideSettleTimer.interval = wait
      slideSettleTimer.restart()
    } else {
      root.finishClosing()
    }
  }

  function finishClosing() {
    root.closing = false
    root.frozenCards = null
  }

  function dismiss() {
    root.close()
    if (root.shell && typeof root.shell.hide === "function")
      root.shell.hide((root.manifest && root.manifest.id) || "ecylmz.spaceview")
  }

  // Window focus is refused while the overlay owns an exclusive keyboard
  // grab. Wait for the compositor's unmap event, not an arbitrary delay or
  // Qt.callLater (which need not wait for the Wayland unmap to be processed).
  function dismissThenActivate(action) {
    if (root.opened && panel.visible) {
      root.pendingActivation = action
      root.dismiss()
    } else {
      root.dismiss()
      action()
    }
  }

  function activateWorkspace(workspaceId) {
    if (workspaceId <= 0 || workspaceId > 10 || root.closing) return
    root.requestedWorkspaceId = workspaceId
    root.leaveFor(workspaceId)
    root.dismissThenActivate(function() {
      if (root.focusedWorkspaceId() !== workspaceId)
        Hyprland.dispatch("hl.dsp.focus({ workspace = \"" + workspaceId + "\" })")
    })
  }

  function closeWorkspace(workspaceId) {
    if (workspaceId <= 0 || workspaceId > 10) return
    var workspace = root.workspaceById(workspaceId)
    if (!workspace) return

    // Snapshot validated addresses: a close can destroy its model entry, and
    // apps may keep a window open to ask about unsaved work. Never force-kill.
    var windows = workspace.toplevels.values.slice()
    var pending = root.pendingReposition
    if (pending && pending.workspaceId === workspaceId)
      windows.push({ address: pending.address })
    root.flushPendingReposition()

    var addresses = []
    for (var i = 0; i < windows.length; i++) {
      var address = root.normalizedAddress(windows[i])
      if (address && addresses.indexOf(address) === -1) addresses.push(address)
    }
    for (var j = 0; j < addresses.length; j++)
      Hyprland.dispatch('hl.dsp.window.close({ window = "address:' + addresses[j] + '" })')
    root.refreshSoon()
  }

  function activateWindow(toplevel) {
    if (root.closing) return
    root.leaveFor(root.sourceWorkspaceId(toplevel))
    var address = root.normalizedAddress(toplevel)
    if (address) {
      root.requestedWindowAddress = address
      root.dismissThenActivate(function() {
        Hyprland.dispatch("hl.dsp.focus({ window = \"address:" + address + "\" })")
        // Focusing a window warps the cursor to its centre; put it back.
        if (root.cursorLanding) root.moveCursorTo(root.cursorLanding)
        root.cursorLanding = null
      })
    }
    else if (toplevel && toplevel.wayland) {
      root.dismissThenActivate(function() {
        if (toplevel && toplevel.wayland) toplevel.wayland.activate()
      })
    }
  }

  function moveWindowToWorkspace(toplevel, workspaceId) {
    var address = root.normalizedAddress(toplevel)
    var sourceId = root.sourceWorkspaceId(toplevel)
    if (!address || workspaceId <= 0 || workspaceId > 10 || sourceId === workspaceId) return false

    root.draggedToplevel = null
    Hyprland.dispatch("hl.dsp.window.move({ workspace = \"" + workspaceId
      + "\", window = \"address:" + address + "\", follow = false })")
    return true
  }

  // dwindle opens a window next to the workspace's focused window, and
  // `preselect` picks the side, so focus the drop target first.
  function placeWindow(address, targetAddress, direction, workspaceId, restoreId) {
    Hyprland.dispatch("hl.dsp.focus({ window = \"address:" + targetAddress + "\" })")
    Hyprland.dispatch("hl.dsp.layout(\"preselect " + direction + "\")")
    Hyprland.dispatch("hl.dsp.window.move({ workspace = \"" + workspaceId
      + "\", window = \"address:" + address + "\", follow = false })")

    // Focusing the drop target moved us to its workspace. Go back — unless the
    // user has since asked for somewhere else, which outranks the restore.
    if (root.requestedWindowAddress !== "")
      Hyprland.dispatch("hl.dsp.focus({ window = \"address:" + root.requestedWindowAddress + "\" })")
    else if (root.requestedWorkspaceId > 0) {
      if (root.requestedWorkspaceId !== workspaceId)
        Hyprland.dispatch("hl.dsp.focus({ workspace = \"" + root.requestedWorkspaceId + "\" })")
    } else if (restoreId > 0 && restoreId !== workspaceId) {
      Hyprland.dispatch("hl.dsp.focus({ workspace = \"" + restoreId + "\" })")
    }

    root.refreshSoon()
  }

  function moveWindowNextTo(toplevel, workspaceId, target, direction) {
    var address = root.normalizedAddress(toplevel)
    var targetAddress = root.normalizedAddress(target)
    if (!address || !targetAddress || address === targetAddress) return false
    if (workspaceId <= 0 || workspaceId > 10) return false

    var restoreId = Hyprland.focusedWorkspace ? Hyprland.focusedWorkspace.id : -1
    root.draggedToplevel = null
    root.placeWindow(address, targetAddress, direction, workspaceId, restoreId)
    return true
  }

  // Hyprland ignores a move to the workspace a window is already on, so a
  // reposition parks the window on a hidden special workspace first and then
  // brings it back next to the drop target.
  function repositionWindow(toplevel, workspaceId, target, direction) {
    var address = root.normalizedAddress(toplevel)
    var targetAddress = root.normalizedAddress(target)
    if (!address || !targetAddress || address === targetAddress) return false
    if (workspaceId <= 0 || workspaceId > 10) return false

    // A window is already parked; bring it home before parking another one,
    // or it would be stranded on the hidden workspace.
    root.flushPendingReposition()

    root.draggedToplevel = null
    root.pendingReposition = {
      address: address,
      targetAddress: targetAddress,
      direction: direction,
      workspaceId: workspaceId,
      restoreId: Hyprland.focusedWorkspace ? Hyprland.focusedWorkspace.id : -1
    }

    Hyprland.dispatch("hl.dsp.window.move({ workspace = \"" + root.parkingWorkspace
      + "\", window = \"address:" + address + "\", follow = false })")
    repositionTimer.restart()
    return true
  }

  function flushPendingReposition() {
    if (!root.pendingReposition) return
    repositionTimer.stop()
    var job = root.pendingReposition
    root.pendingReposition = null
    root.placeWindow(job.address, job.targetAddress, job.direction, job.workspaceId, job.restoreId)
  }

  function beginWindowDrag(toplevel) {
    if (root.normalizedAddress(toplevel)) root.draggedToplevel = toplevel
  }

  function endWindowDrag(toplevel) {
    if (root.draggedToplevel === toplevel) root.draggedToplevel = null
  }

  PanelWindow {
    id: panel

    screen: root.targetScreen
    visible: (root.opened || root.closing) && root.targetScreen !== null
    anchors { top: true; bottom: true; left: true; right: true }
    color: "transparent"
    WlrLayershell.namespace: "spaceview"
    WlrLayershell.layer: WlrLayer.Overlay
    WlrLayershell.keyboardFocus: WlrKeyboardFocus.Exclusive
    exclusionMode: ExclusionMode.Ignore

    // The desktop's own wallpaper, so the lifted card shrinks away from an
    // empty desk rather than from a dimmed copy of the windows.
    Item {
      anchors.fill: parent
      opacity: root.stageOpacity

      Rectangle {
        anchors.fill: parent
        color: Color.background
      }

      BackgroundMedia {
        id: wallpaper
        anchors.fill: parent
        path: root.wallpaperPath
        cached: true
        constrainDecode: true
        decodeSize: Qt.size(panel.width * Screen.devicePixelRatio, panel.height * Screen.devicePixelRatio)
        onReadyChanged: root.revealWhenReady()
        onFailedChanged: root.revealWhenReady()
      }

      // The theme's menu scrim is tuned for small panels; a fullscreen grid
      // needs a deeper veil, so the theme tint is kept and backed with its
      // background. It clears as a card lifts onto the screen.
      Item {
        anchors.fill: parent
        opacity: 1 - root.lift

        Rectangle {
          anchors.fill: parent
          color: Color.menu.scrim
        }

        Rectangle {
          anchors.fill: parent
          color: Util.alpha(Color.background, 0.6)
        }
      }
    }

    MouseArea {
      anchors.fill: parent
      onClicked: root.dismiss()
    }

    Item {
      id: dragGhost
      z: 100
      visible: root.draggedToplevel !== null
      width: Math.max(Style.space(180), panel.width * 0.16)
      height: width / 1.5
      x: root.dragScenePosition.x - width / 2
      y: root.dragScenePosition.y - height / 2
      opacity: root.draggedToplevel !== null ? 0.92 : 0
      scale: root.draggedToplevel !== null ? 1 : 0.9
      enabled: false

      Behavior on x { NumberAnimation { duration: 45; easing.type: Easing.OutQuad } }
      Behavior on y { NumberAnimation { duration: 45; easing.type: Easing.OutQuad } }
      Behavior on opacity { NumberAnimation { duration: 110 } }
      Behavior on scale { NumberAnimation { duration: 110; easing.type: Easing.OutBack } }

      WindowPreview {
        anchors.fill: parent
        toplevel: root.draggedToplevel
        capturing: root.draggedToplevel !== null
        enabled: false
      }
    }

    HoverHandler {
      id: pointer
      onPointChanged: root.followCursor()
    }

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      opacity: root.stageOpacity
      onMoveRequested: function(dx, dy) { root.moveCardSelection(dx, dy) }
      onActivateRequested: root.activateSelectedCard()
      onCloseRequested: root.dismiss()
      onTextKey: function(text) {
        // 1..9 and 0 jump straight to that workspace.
        if (text >= "1" && text <= "9") root.activateWorkspace(Number(text))
        else if (text === "0") root.activateWorkspace(10)
      }

      WorkspaceCard {
        anchors.top: workspaceGrid.bottom
        anchors.topMargin: root.gridSpacing
        anchors.horizontalCenter: workspaceGrid.horizontalCenter
        width: workspaceGrid.width
        height: root.drawerHeight
        drawer: true
        reveal: root.reveal
        snapshots: windowSnapshots
        workspaceId: root.drawerWorkspace ? root.drawerWorkspace.id : -1
        workspace: root.drawerWorkspace
        monitorBounds: root.monitorBoundsFor(workspaceId)
        capturing: root.opened || root.closing
        draggedToplevel: root.draggedToplevel
        keyboardSelected: root.selectedCardIndex === root.gridCardCount
        focused: root.drawerIsOpen()
        onWorkspaceActivated: root.activateDrawer()
        onWindowActivated: function(toplevel) {
          root.rememberCursor()
          root.activateWindow(toplevel)
        }
        onWindowDragStarted: function(toplevel) { root.beginWindowDrag(toplevel) }
        onWindowDragMoved: function(scenePosition) { root.dragScenePosition = scenePosition }
        onWindowDragFinished: function(toplevel) { root.endWindowDrag(toplevel) }
        onWindowDropped: function(toplevel) { root.moveWindowToDrawer(toplevel) }
      }

      Grid {
        id: workspaceGrid
        // Centred on the area the bar leaves behind, not on the raw screen.
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.horizontalCenterOffset: (root.reservedInsets.left - root.reservedInsets.right) / 2
        anchors.verticalCenter: parent.verticalCenter
        anchors.verticalCenterOffset: (root.reservedInsets.top - root.reservedInsets.bottom - root.drawerSpace) / 2
        columns: root.columns
        spacing: root.gridSpacing

        Repeater {
          id: cardRepeater
          model: cardList
          onItemAdded: root.revealWhenReady()

          WorkspaceCard {
            required property int cardId
            required property int index

            readonly property bool isAddCard: root.nextWorkspaceId > 0
              && index === root.workspaceCount
            readonly property bool lifted: cardId === root.liftedWorkspaceId

            lift: lifted ? root.lift : 0
            screenSize: Qt.size(panel.width, panel.height)
            z: lifted ? 1 : 0
            reveal: lifted ? 1 : root.reveal
            focusAddress: lifted ? root.requestedWindowAddress : ""
            snapshots: windowSnapshots
            onPreviewsReadyChanged: if (lifted) root.revealWhenReady()
            onGeometryReadyChanged: if (lifted) root.revealWhenReady()

            width: root.cardWidth
            height: root.cardHeight
            workspaceId: cardId
            workspace: isAddCard ? null : root.workspaceById(cardId)
            monitorBounds: isAddCard ? null : root.monitorBoundsFor(cardId)
            addWorkspace: isAddCard
            capturing: root.opened || root.closing
            draggedToplevel: root.draggedToplevel
            keyboardSelected: index === root.selectedCardIndex
            focused: !isAddCard && Hyprland.focusedWorkspace !== null
              && Hyprland.focusedWorkspace.id === cardId
            onWorkspaceActivated: root.activateWorkspace(cardId)
            onCloseRequested: root.closeWorkspace(cardId)
            onWindowActivated: function(toplevel) {
              root.rememberCursor()
              root.activateWindow(toplevel)
            }
            onWindowDragStarted: function(toplevel) { root.beginWindowDrag(toplevel) }
            onWindowDragMoved: function(scenePosition) { root.dragScenePosition = scenePosition }
            onWindowDroppedNextTo: function(toplevel, target, direction) {
              if (root.sourceWorkspaceId(toplevel) === cardId)
                root.repositionWindow(toplevel, cardId, target, direction)
              else
                root.moveWindowNextTo(toplevel, cardId, target, direction)
            }
            onWindowDragFinished: function(toplevel) { root.endWindowDrag(toplevel) }
            onWindowDropped: function(toplevel) { root.moveWindowToWorkspace(toplevel, cardId) }
          }
        }
      }
    }
  }

  // Anything that moves, opens or closes a window invalidates the miniature,
  // whoever caused it. Title and focus events are deliberately absent: they
  // fire constantly and would keep the settle timer restarting forever.
  Connections {
    target: Hyprland
    function onRawEvent(event) {
      var name = String(event && event.name ? event.name : "").toLowerCase()
      if (name === "closelayer" && event.data === "spaceview"
          && !root.opened && root.pendingActivation) {
        var action = root.pendingActivation
        root.pendingActivation = null
        action()
      }
      // Quickshell does not refresh monitor IPC state on scratchpad toggles.
      // Keep it current even while closed, so reopening an open drawer never
      // mistakes it for a hidden one and toggles it off.
      if (name === "activespecial" || name === "activespecialv2")
        Hyprland.refreshMonitors()
      if (root.opened && root.layoutEvents.indexOf(name) !== -1) root.refreshSoon()
    }
  }

  // The open animation: the lifted card settles into the grid, then the
  // other cards fade in around it. Without a lifted card the overview fades.
  ParallelAnimation {
    id: openAnimation
    NumberAnimation {
      target: root; property: "stageOpacity"; to: 1
      duration: 180; easing.type: Easing.OutCubic
    }
    NumberAnimation {
      target: root; property: "lift"; to: 0
      duration: root.liftDuration; easing.type: Easing.OutQuint
    }
    SequentialAnimation {
      PauseAnimation { duration: root.liftedWorkspaceId > 0 ? 120 : 0 }
      NumberAnimation {
        target: root; property: "reveal"; to: 1
        duration: 230; easing.type: Easing.OutCubic
      }
    }
  }

  // The reverse: the other cards fade first while the chosen card grows
  // back over the screen. The panel unmaps once it lands.
  ParallelAnimation {
    id: closeAnimation
    NumberAnimation {
      target: root; property: "reveal"; to: 0
      duration: 150; easing.type: Easing.OutCubic
    }
    NumberAnimation {
      target: root; property: "lift"; to: root.liftedWorkspaceId > 0 ? 1 : 0
      duration: root.liftedWorkspaceId > 0 ? root.liftDuration : 0
      easing.type: Easing.OutQuint
    }
    NumberAnimation {
      target: root; property: "stageOpacity"; to: root.liftedWorkspaceId > 0 ? 1 : 0
      duration: 180; easing.type: Easing.OutCubic
    }
    onFinished: root.closeAnimationFinished()
  }

  Timer {
    id: slideSettleTimer
    onTriggered: root.finishClosing()
  }

  // A window that never hands over a frame must not keep the overview hidden.
  Timer {
    id: revealTimeout
    interval: 200
    onTriggered: if (root.waitingToReveal) root.startOpenAnimation()
  }

  Timer {
    id: rescueTimer
    interval: 220
    onTriggered: root.rescueParkedWindows()
  }

  Timer {
    id: repositionTimer
    interval: 140
    onTriggered: root.flushPendingReposition()
  }

  Timer {
    id: settleTimer
    interval: 120
    repeat: true
    property int ticks: 0
    onTriggered: {
      Hyprland.refreshToplevels()
      Hyprland.refreshWorkspaces()
      ticks += 1
      if (ticks >= 3) {
        stop()
        ticks = 0
      }
    }
  }

  Connections {
    target: root.draggedToplevel
    ignoreUnknownSignals: true
    function onDestroyed() { root.draggedToplevel = null }
  }

  onCardCountChanged: {
    if (root.selectedCardIndex >= root.cardCount)
      root.selectedCardIndex = root.cardCount - 1
  }
}
