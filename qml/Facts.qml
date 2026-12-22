import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

Column {
    id: facts
    required property var rows
    property real labelWidth: Math.min(140, width * 0.31)
    spacing: 6
    Repeater {
        model: facts.rows
        RowLayout {
            required property var modelData
            readonly property bool hasIndicator: !!modelData[2]
            width: facts.width
            visible: !!modelData[1]
            spacing: 14
            Label {
                Layout.preferredWidth: facts.labelWidth
                Layout.alignment: Qt.AlignTop
                text: modelData[0]
                textFormat: Text.PlainText
                horizontalAlignment: Text.AlignRight
                wrapMode: Text.Wrap
                opacity: 0.72
            }
            TextEdit {
                Layout.fillWidth: !parent.hasIndicator
                Layout.minimumWidth: 0
                text: "\u2066" + (modelData[1] || "") + "\u2069"
                textFormat: TextEdit.PlainText
                color: palette.text
                readOnly: true
                selectByMouse: true
                wrapMode: TextEdit.Wrap
                activeFocusOnTab: true
                selectedTextColor: palette.highlightedText
                selectionColor: palette.highlight
            }
            Loader {
                visible: active
                active: parent.hasIndicator
                sourceComponent: modelData[2] || null
                Layout.minimumWidth: 0
            }
            Item { visible: parent.hasIndicator; Layout.fillWidth: true }
        }
    }
}
