import QtQuick
import QtQuick.Controls
import org.kde.kirigami as Kirigami

Button {
    id: control
    required property string symbol
    required property string hint
    property real iconRotation: 0
    property color iconColor: palette.window.hslLightness < 0.5 ? "white" : palette.windowText

    implicitWidth: 36
    implicitHeight: 34
    display: AbstractButton.IconOnly
    hoverEnabled: true
    Accessible.name: hint
    ToolTip.text: hint
    ToolTip.visible: !down && (hovered || visualFocus)
    ToolTip.delay: 400

    // Keep action feedback neutral even when the desktop accent is red.
    background: Rectangle {
        radius: 6
        color: control.flat && !control.down && !control.hovered ? "transparent"
             : Qt.tint(control.palette.window, Qt.alpha(control.palette.windowText,
            !control.enabled ? 0.06 : control.down ? 0.29 : control.hovered ? 0.21 : 0.13))
        border.width: control.visualFocus ? 2 : 0
        border.color: control.palette.windowText
    }
    contentItem: Item {
        Kirigami.Icon {
            anchors.centerIn: parent
            width: 24
            height: width
            source: control.symbol
            rotation: control.iconRotation
            isMask: true
            color: control.enabled ? control.iconColor : control.palette.windowText
        }
    }
}
