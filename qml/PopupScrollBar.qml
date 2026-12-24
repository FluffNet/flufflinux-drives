import QtQuick
import QtQuick.Controls

// Keep KDE's popup list, selection and keyboard handling. Replace its attached
// scrollbar and reserve the trailing gutter outside the list's hit area.
PageScrollBar {
    id: bar
    required property var popup
    property bool attached: false
    visible: attached && popup.visible && size < 1
    parent: popup.contentItem.parent
    anchors.top: parent.top
    anchors.bottom: parent.bottom
    anchors.right: parent.right
    Binding {
        target: bar.popup
        property: bar.mirrored ? "leftPadding" : "rightPadding"
        value: 28
        when: bar.visible
    }
    Connections {
        target: bar.popup
        function onAboutToShow() {
            const list = bar.popup.contentItem
            if (!(list instanceof Flickable) || bar.attached) return
            if (list.ScrollBar.vertical) list.ScrollBar.vertical.policy = ScrollBar.AlwaysOff
            list.ScrollBar.vertical = bar
            bar.attached = true
        }
    }
}
