import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

Column {
    id: facts
    required property int bodyPixels
    required property ReadableColors ink
    readonly property color linkColor: ink.readable(palette.link, ink.background)
    required property var rows
    signal linkActivated(string url)
    property real labelWidth: Math.min(Math.max(140, bodyPixels * 10), width * 0.31)
    spacing: 3
    TextEdit { id: clipboard; visible: false; textFormat: TextEdit.PlainText }
    function copyText(text) {
        clipboard.text = text
        clipboard.selectAll()
        clipboard.copy()
        clipboard.deselect()
    }
    Menu {
        id: pathMenu
        property PopupScrollBar scrollBar: PopupScrollBar { popup: pathMenu }
        objectName: "mountPathMenu"
        property string path
        MenuItem {
            text: qsTr("Copy Path")
            icon.name: "edit-copy"
            onTriggered: facts.copyText(pathMenu.path)
        }
    }
    Repeater {
        model: facts.rows
        RowLayout {
            id: row
            required property var modelData
            readonly property string link: modelData[1]?.url || ""
            readonly property bool fitValue: !!modelData[3] || !!modelData[4] || !!link
            width: facts.width
            visible: !!modelData[1]
            spacing: 14
            Label {
                font.pixelSize: facts.bodyPixels
                Layout.preferredWidth: facts.labelWidth
                Layout.alignment: shortcut.visible ? Qt.AlignVCenter : Qt.AlignTop
                text: modelData[0]
                textFormat: Text.PlainText
                horizontalAlignment: Text.AlignRight
                wrapMode: Text.Wrap
                opacity: 0.72
            }
            TextEdit {
                id: value
                font.pixelSize: facts.bodyPixels
                objectName: link ? "factLink" : ""
                readonly property string path: link ? modelData[1].path : ""
                readonly property int severity: modelData[2] || 0
                Layout.fillWidth: !fitValue
                Layout.maximumWidth: shortcut.visible ? Math.max(60, facts.width - facts.labelWidth - shortcut.implicitWidth - 43)
                    : link ? Math.max(0, facts.width - facts.labelWidth - 2 * row.spacing) : Infinity
                Layout.minimumWidth: 0
                // Let a drag start just outside either end, without shifting the text column.
                leftPadding: link ? 7 : 0
                rightPadding: leftPadding
                topPadding: link ? 2 : 0
                bottomPadding: topPadding
                Layout.leftMargin: -leftPadding
                Layout.rightMargin: -rightPadding
                // Align values with their labels even when the value starts with Latin text.
                horizontalAlignment: TextEdit.AlignLeft
                text: "\u2066" + (link ? modelData[1].text : modelData[1] || "") + "\u2069"
                // Only the locally formatted health status contains markup.
                textFormat: modelData[5] ? TextEdit.RichText : TextEdit.PlainText
                color: link ? facts.linkColor : severity === 2 ? facts.ink.negative
                     : severity === 1 ? facts.ink.warning : palette.text
                font.bold: severity > 0
                font.underline: !!link
                HoverHandler {
                    id: hover
                    enabled: !!link || !!modelData[3]
                    cursorShape: link && !openTap.pressed ? Qt.PointingHandCursor : Qt.IBeamCursor
                }
                TapHandler {
                    id: openTap
                    enabled: !!link
                    acceptedButtons: Qt.LeftButton
                    dragThreshold: point.device?.type === PointerDevice.Mouse ? 3 : -1
                    onTapped: if (!value.selectedText) facts.linkActivated(link)
                }
                ContextMenu.onRequested: position => {
                    if (!link) return
                    pathMenu.path = value.path
                    pathMenu.popup(value, position)
                }
                Accessible.role: link ? Accessible.Link : Accessible.StaticText
                Accessible.name: link ? path : text
                Accessible.onPressAction: if (link) facts.linkActivated(link)
                Keys.onPressed: event => {
                    if (!link) return
                    if (event.matches(StandardKey.Copy) && selectedText) {
                        // Copy the original path without the display-only direction controls.
                        facts.copyText(selectionStart === 0 && selectionEnd === length
                            ? path : selectedText.replace(/[\u2066\u2068\u2069]/g, ""))
                        event.accepted = true
                    } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
                        facts.linkActivated(link)
                        event.accepted = true
                    }
                }
                ToolTip.visible: hover.hovered && !!modelData[3]
                ToolTip.delay: 400
                ToolTip.text: modelData[3] || ""
                Accessible.description: ToolTip.text
                readOnly: true
                selectByMouse: true
                wrapMode: TextEdit.Wrap
                activeFocusOnTab: true
                selectedTextColor: palette.highlightedText
                selectionColor: palette.highlight
            }
            Loader {
                id: shortcut
                sourceComponent: modelData[4] || null
                visible: !!item
            }
            Item { visible: fitValue; Layout.fillWidth: true }
        }
    }
}
