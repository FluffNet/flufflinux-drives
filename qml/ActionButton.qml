import QtQuick
import QtQuick.Controls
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
    ToolTip.visible: hovered || activeFocus
    ToolTip.delay: 400
    background: Rectangle {
        color: control.pressed ? Qt.alpha(control.palette.highlight, 0.32)
             : control.hovered || control.accent ? Qt.alpha(control.palette.highlight, 0.16) : "transparent"
        border.width: control.visualFocus ? 2 : 0
        border.color: control.palette.highlight
        radius: 9
    }
    contentItem: Item {
        Kirigami.Icon {
            width: 20
            height: 20
            anchors.centerIn: parent
            source: control.symbol
            isMask: true
            color: control.danger ? Kirigami.Theme.negativeTextColor
                : control.enabled && control.accent ? Kirigami.Theme.linkColor : Kirigami.Theme.textColor
            opacity: control.enabled ? 1 : 0.82
        }
    }
}
