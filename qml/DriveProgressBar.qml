import QtQuick
import QtQuick.Templates as T

// Use the same solid accent and explicit groove height for every determinate bar.
T.ProgressBar {
    id: bar
    implicitHeight: 14
    padding: 0
    contentItem: Item {
        Rectangle {
            anchors.verticalCenter: parent.verticalCenter
            width: parent.width
            height: 9
            radius: height / 2
            color: Qt.alpha(bar.palette.windowText, 0.12)
            border.color: Qt.alpha(bar.palette.windowText, 0.09)
            Rectangle {
                x: bar.mirrored ? parent.width - width : 0
                width: parent.width * bar.position
                height: parent.height
                radius: parent.radius
                color: bar.palette.highlight
            }
        }
    }
}
