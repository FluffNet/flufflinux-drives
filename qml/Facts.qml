import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

Column {
    id: facts
    required property var rows
    property real labelWidth: Math.min(140, width * 0.31)
    signal actionRequested()
    spacing: 6
    Repeater {
        model: facts.rows
        RowLayout {
            required property var modelData
            readonly property string actionText: modelData[4] || ""
            readonly property bool fitValue: !!modelData[3] || !!actionText
            width: facts.width
            visible: !!modelData[1]
            spacing: 14
            Label {
                Layout.preferredWidth: facts.labelWidth
                Layout.alignment: actionText ? Qt.AlignVCenter : Qt.AlignTop
                text: modelData[0]
                textFormat: Text.PlainText
                horizontalAlignment: Text.AlignRight
                wrapMode: Text.Wrap
                opacity: 0.72
            }
            TextEdit {
                readonly property int severity: modelData[2] || 0
                Layout.fillWidth: !fitValue
                Layout.maximumWidth: actionText ? Math.max(60, facts.width - facts.labelWidth - shortcut.implicitWidth - 43) : Infinity
                Layout.minimumWidth: 0
                text: "\u2066" + (modelData[1] || "") + "\u2069"
                // Only the locally formatted health status contains markup.
                textFormat: modelData[5] ? TextEdit.RichText : TextEdit.PlainText
                color: severity === 2 ? Kirigami.Theme.negativeTextColor
                     : severity === 1 ? Kirigami.Theme.neutralTextColor : palette.text
                font.bold: severity > 0
                HoverHandler { id: hover; enabled: !!modelData[3] }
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
            Button {
                id: shortcut
                visible: !!actionText
                objectName: visible ? "healthShortcut" : ""
                icon.name: "help-about-symbolic"
                text: actionText
                display: facts.width - facts.labelWidth < 335 ? AbstractButton.IconOnly : AbstractButton.TextBesideIcon
                Accessible.name: text
                ToolTip.text: text
                ToolTip.visible: display === AbstractButton.IconOnly && (hovered || visualFocus)
                onClicked: facts.actionRequested()
            }
            Item { visible: fitValue; Layout.fillWidth: true }
        }
    }
}
