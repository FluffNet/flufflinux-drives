import QtQuick
import QtQuick.Templates as T

// App Center's PageScrollBar, with the same geometry on either axis.
T.ScrollBar {
    id: control
    property color surfaceColor: palette.window
    readonly property int gutter: visible ? 28 : 0
    policy: T.ScrollBar.AlwaysOn
    visible: size < 1
    stepSize: 0.02
    interactive: true
    hoverEnabled: true
    padding: 4
    z: 2
    implicitWidth: vertical ? 16 : 52
    implicitHeight: vertical ? 52 : 16
    minimumSize: Math.min(1, 44 / Math.max(1, vertical ? availableHeight : availableWidth))
    Accessible.name: vertical ? qsTr("Scroll vertically") : qsTr("Scroll horizontally")
    contentItem: Rectangle {
        implicitWidth: control.vertical ? 8 : 44
        implicitHeight: control.vertical ? 44 : 8
        radius: 4
        color: control.pressed || control.hovered ? control.palette.windowText
             : Qt.tint(control.surfaceColor, Qt.alpha(control.palette.windowText, 0.55))
    }
    background: Rectangle {
        color: control.surfaceColor
        Rectangle {
            anchors.centerIn: parent
            width: control.vertical ? 8 : parent.width - 8
            height: control.vertical ? parent.height - 8 : 8
            radius: 4
            color: Qt.tint(control.surfaceColor, Qt.alpha(control.palette.windowText, 0.11))
        }
    }
}
