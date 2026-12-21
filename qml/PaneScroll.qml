import QtQuick
import QtQuick.Controls
import org.kde.kirigami as Kirigami

Flickable {
    id: view
    readonly property alias wheel: wheelHandler
    clip: true
    contentWidth: width
    boundsBehavior: Flickable.StopAtBounds
    flickableDirection: Flickable.VerticalFlick
    ScrollBar.vertical: ScrollBar {}
    Kirigami.WheelHandler {
        id: wheelHandler
        target: view
        blockTargetWheel: true
        scrollFlickableTarget: true
        filterMouseEvents: false
    }
}
