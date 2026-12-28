pragma ComponentBehavior: Bound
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
        implicitHeight: Math.min(box.count * box.height + topPadding + bottomPadding,
                                 Math.max(0, box.Window.height - 2 * margins))
        leftPadding: box.mirrored && bar.visible ? bar.gutter : padding
        rightPadding: !box.mirrored && bar.visible ? bar.gutter : padding
        contentItem: ListView {
            id: options
            clip: true
            // KDE may reparent the style's delegateModel into a native menu.
            // Own the rows so that contentHeight is available before opening.
            model: box.model
            delegate: ItemDelegate {
                required property int index
                required property var modelData
                width: options.width
                height: box.height
                hoverEnabled: true
                text: box.textRole ? modelData[box.textRole] : String(modelData)
                highlighted: box.highlightedIndex === index
                readonly property bool tracking: hovered && box.popup.opened
                onTrackingChanged: {
                    if (!tracking) return
                    const delta = index - box.highlightedIndex
                    for (let i = 0; i < Math.abs(delta); ++i) {
                        if (delta > 0) box.incrementCurrentIndex()
                        else box.decrementCurrentIndex()
                    }
                }
                onClicked: {
                    box.currentIndex = index
                    box.activated(index)
                    box.popup.close()
                }
            }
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
