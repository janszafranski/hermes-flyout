//@ pragma UseQApplication
// Paperclip AI flyout — a standalone, pinnable right-docked panel that embeds
// the Paperclip AI dashboard (localhost:3100) via QtWebEngine.
// Shell-agnostic: runs as its own Quickshell instance (`qs -c paperclip-sidebar`).
// Toggle over IPC:
//   qs -c paperclip-sidebar ipc call sidebar toggle
import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import QtWebEngine
import Quickshell
import Quickshell.Wayland
import Quickshell.Io

ShellRoot {
    id: root

    // --- state ---
    property bool shown: true
    property bool pinned: true
    property int  panelWidth: 520
    property int  scallop: 18
    property int  edgeGap: 10
    property int  scallopInset: 10
    property bool remapping: false
    property int  restackCount: 0
    readonly property string paperclipUrl: "http://localhost:3100"

    // --- palette (matching hermes-sidebar: AMOLED black + catppuccin mauve) ---
    readonly property color colBg:      "#cc000000"
    readonly property color colHeader:  "#cc000000"
    readonly property color colScallop: "#ff000000"
    readonly property color colAccent:  "#cba6f7"     // mauve
    readonly property color colText:    "#cdd6f4"
    readonly property color colSubtle:  "#9399b2"
    readonly property color colBorder:  "#ff222222"

    IpcHandler {
        target: "sidebar"
        function toggle(): void { root.shown = !root.shown }
        function show(): void   { root.shown = true }
        function hide(): void   { root.shown = false }
        function pin(): void    { root.pinned = !root.pinned }
        function widen(): void  { root.panelWidth = (root.panelWidth >= 700 ? 520 : 700) }
        function reload(): void { webView.url = root.paperclipUrl }
    }

    PanelWindow {
        id: win
        visible: root.shown && !root.remapping
        color: "transparent"
        implicitWidth: root.panelWidth + root.scallop

        anchors { right: true; top: true; bottom: true }
        margins { top: -10; bottom: -10; right: -10 }
        exclusiveZone: root.pinned ? root.panelWidth : 0
        mask: Region { x: root.scallop; y: 0; width: root.panelWidth; height: win.height }

        WlrLayershell.namespace: "paperclip-sidebar"
        WlrLayershell.layer: WlrLayer.Top
        WlrLayershell.keyboardFocus: WlrKeyboardFocus.OnDemand

        // Startup restack (disabled — use layerrule order instead)
        Timer {
            id: restackTimer
            interval: 2500; running: false; repeat: true
            onTriggered: {
                root.remapping = true;
                unmapTimer.restart();
                root.restackCount++;
                if (root.restackCount >= 2) running = false;
            }
        }
        Timer {
            id: unmapTimer
            interval: 150; running: false; repeat: false
            onTriggered: root.remapping = false
        }

        // --- panel body: square left edge; concave fillets on the left side ---
        Rectangle {
            id: bg
            anchors { right: parent.right; top: parent.top; bottom: parent.bottom }
            width: root.panelWidth
            color: root.colBg
            border.width: 0

            // top-left concave fillet
            Canvas {
                width: root.scallop; height: root.scallopInset + root.scallop
                x: -root.scallop; y: 0
                onPaint: {
                    var c = getContext("2d");
                    c.clearRect(0, 0, width, height);
                    c.fillStyle = root.colScallop;
                    c.fillRect(0, 0, width, height);
                    c.globalCompositeOperation = "destination-out";
                    c.beginPath(); c.arc(0, height, root.scallop, 0, 2 * Math.PI); c.fill();
                }
            }
            // bottom-left concave fillet
            Canvas {
                width: root.scallop; height: root.scallopInset + root.scallop
                x: -root.scallop; y: bg.height - (root.scallopInset + root.scallop)
                onPaint: {
                    var c = getContext("2d");
                    c.clearRect(0, 0, width, height);
                    c.fillStyle = root.colScallop;
                    c.fillRect(0, 0, width, height);
                    c.globalCompositeOperation = "destination-out";
                    c.beginPath(); c.arc(0, 0, root.scallop, 0, 2 * Math.PI); c.fill();
                }
            }

            ColumnLayout {
                anchors.fill: parent
                anchors.margins: 0
                spacing: 0

                // ---------- header ----------
                Rectangle {
                    Layout.fillWidth: true
                    implicitHeight: 48
                    color: root.colScallop
                    RowLayout {
                        anchors.fill: parent
                        anchors.leftMargin: 10
                        anchors.rightMargin: 8
                        spacing: 6
                        // pin
                        ToolButton {
                            text: root.pinned ? "📌" : "📍"
                            onClicked: root.pinned = !root.pinned
                            ToolTip.text: root.pinned ? "Pinned (reserving space)" : "Floating (overlay)"; ToolTip.visible: hovered
                            contentItem: Label { text: parent.text; color: root.pinned ? root.colAccent : root.colSubtle; font.pixelSize: 15; horizontalAlignment: Text.AlignHCenter }
                            background: Rectangle { color: parent.hovered ? root.colBorder : "transparent"; radius: 6 }
                        }
                        // pop out to browser
                        ToolButton {
                            text: "❮"
                            onClicked: {
                                Quickshell.execDetached(["xdg-open", root.paperclipUrl]);
                                root.shown = false;
                            }
                            ToolTip.text: "Open in browser"; ToolTip.visible: hovered
                            contentItem: Label { text: parent.text; color: root.colSubtle; font.pixelSize: 13; horizontalAlignment: Text.AlignHCenter; verticalAlignment: Text.AlignVCenter }
                            background: Rectangle { color: parent.hovered ? root.colBorder : "transparent"; radius: 6 }
                        }
                        Rectangle { width: 8; height: 8; radius: 4; color: root.colAccent }
                        Label {
                            text: "Paperclip AI"
                            color: root.colText
                            font.pixelSize: 15
                            font.bold: true
                            Layout.fillWidth: true
                        }
                        // reload webview
                        ToolButton {
                            text: "↻"
                            onClicked: webView.reload()
                            ToolTip.text: "Reload"; ToolTip.visible: hovered
                            contentItem: Label { text: parent.text; color: root.colSubtle; font.pixelSize: 16; horizontalAlignment: Text.AlignHCenter }
                            background: Rectangle { color: parent.hovered ? root.colBorder : "transparent"; radius: 6 }
                        }
                        // collapse
                        ToolButton {
                            text: "❯"
                            onClicked: root.shown = false
                            ToolTip.text: "Collapse"; ToolTip.visible: hovered
                            contentItem: Label { text: parent.text; color: root.colSubtle; font.pixelSize: 13; horizontalAlignment: Text.AlignHCenter; verticalAlignment: Text.AlignVCenter }
                            background: Rectangle { color: parent.hovered ? root.colBorder : "transparent"; radius: 6 }
                        }
                        // close (quit process)
                        ToolButton {
                            text: "✕"
                            onClicked: Qt.quit()
                            ToolTip.text: "Quit flyout"; ToolTip.visible: hovered
                            contentItem: Label { text: parent.text; color: root.colSubtle; font.pixelSize: 15; horizontalAlignment: Text.AlignHCenter }
                            background: Rectangle { color: parent.hovered ? root.colBorder : "transparent"; radius: 6 }
                        }
                    }
                }
                Rectangle { Layout.fillWidth: true; height: 1; color: root.colScallop }

                // ---------- webview ----------
                WebEngineView {
                    id: webView
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    url: root.paperclipUrl
                    backgroundColor: "#000000"
                    // Inject dark scrollbar CSS to match the panel theme
                    onLoadingChanged: function(loadRequest) {
                        if (loadRequest.status === WebEngineView.LoadSucceededStatus) {
                            webView.runJavaScript(
                                "if (!document.getElementById('_pc_dark_scroll')) {" +
                                "  var s = document.createElement('style');" +
                                "  s.id = '_pc_dark_scroll';" +
                                "  s.textContent = '::-webkit-scrollbar{width:8px;height:8px}::-webkit-scrollbar-track{background:#111}::-webkit-scrollbar-thumb{background:#333;border-radius:4px}::-webkit-scrollbar-thumb:hover{background:#555}';" +
                                "  document.head.appendChild(s);" +
                                "}"
                            );
                        }
                    }
                }

                // ---------- bottom bar (status + URL) ----------
                Rectangle {
                    Layout.fillWidth: true
                    color: root.colScallop
                    implicitHeight: 28
                    RowLayout {
                        anchors.fill: parent
                        anchors.leftMargin: 10; anchors.rightMargin: 10
                        spacing: 6
                        // loading indicator
                        Label {
                            visible: webView.loading
                            text: "Loading…"
                            color: root.colAccent
                            font.pixelSize: 11
                            font.italic: true
                        }
                        Label {
                            text: webView.url.toString().replace(/^https?:\/\//, "")
                            color: root.colSubtle
                            font.pixelSize: 11
                            elide: Text.ElideRight
                            Layout.fillWidth: true
                        }
                    }
                }
            }
        }
    }
}
