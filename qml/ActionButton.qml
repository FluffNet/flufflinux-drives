import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

ToolButton {
    id: control
    required property string symbol
    required property string hint
    property bool danger: false
    property bool accent: false
    implicitWidth: 36
    implicitHeight: 34
    Accessible.name: hint
    ToolTip.text: hint
    ToolTip.visible: (hovered || activeFocus) && (!text || caption.truncated)
    ToolTip.delay: 400
    background: Rectangle {
        color: control.pressed ? Qt.alpha(control.palette.highlight, 0.32)
             : control.hovered || control.accent ? Qt.alpha(control.palette.highlight, 0.16) : "transparent"
        border.width: control.visualFocus ? 2 : 0
        border.color: control.palette.highlight
        radius: 9
    }
    contentItem: RowLayout {
        spacing: 8
        Kirigami.Icon {
            Layout.preferredWidth: 20
            Layout.preferredHeight: 20
            Layout.alignment: Qt.AlignCenter
            source: control.symbol
            isMask: true
            color: control.danger ? Kirigami.Theme.negativeTextColor
                : control.enabled && control.accent && control.palette.window.hslLightness < 0.5
                    ? "white" : Kirigami.Theme.textColor
            opacity: control.enabled ? 1 : 0.82
        }
        Label {
            id: caption
            visible: control.text.length > 0
            Layout.fillWidth: true
            Layout.minimumWidth: 0
            text: control.text
            textFormat: Text.PlainText
            elide: Text.ElideRight
            color: Kirigami.Theme.textColor
        }
    }
}
