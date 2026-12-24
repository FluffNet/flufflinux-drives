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
    readonly property int gutter: bar.gutter
    ScrollBar.vertical: PageScrollBar { id: bar }
    Kirigami.WheelHandler {
        id: wheelHandler
        target: view
        blockTargetWheel: true
        scrollFlickableTarget: true
        filterMouseEvents: false
    }
}
