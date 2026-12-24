import QtQuick
import QtQuick.Controls
import org.kde.kirigami as Kirigami

ComboBox {
    id: box
    popup: Popup {
        id: menu
        y: box.height
        width: box.width
        margins: 6
        padding: 4
        popupType: Popup.Item
        focus: false
        implicitHeight: Math.min(options.contentHeight + topPadding + bottomPadding,
                                 Math.max(0, box.Window.height - 2 * margins))
        leftPadding: box.mirrored && bar.visible ? bar.gutter : padding
        rightPadding: !box.mirrored && bar.visible ? bar.gutter : padding
        contentItem: ListView {
            id: options
            clip: true
            model: menu.visible ? box.delegateModel : null
            currentIndex: box.highlightedIndex
            boundsBehavior: Flickable.StopAtBounds
            ScrollBar.vertical: PageScrollBar {
                id: bar
                parent: options.parent
                anchors.top: parent.top
                anchors.bottom: parent.bottom
                anchors.right: parent.right
            }
            Kirigami.WheelHandler {
                target: options
                blockTargetWheel: true
                scrollFlickableTarget: true
                filterMouseEvents: false
            }
        }
    }
}
