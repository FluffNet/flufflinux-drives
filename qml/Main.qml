import QtQuick
import QtQuick.Controls
import com.flufflinux.drives

ApplicationWindow {
    id: window
    LayoutMirroring.enabled: Qt.locale().textDirection === Qt.RightToLeft
    LayoutMirroring.childrenInherit: true
    visible: true
    width: minimumWidth
    height: minimumHeight
    minimumWidth: workspace.implicitWidth
    minimumHeight: workspace.implicitHeight
    title: workspace.windowTitle
    color: palette.window
    Storage { id: storage }
    Workspace {
        id: workspace
        anchors.fill: parent
        backend: storage
        onOpenFolder: url => Qt.openUrlExternally(url)
    }
    onClosing: event => {
        if (workspace.working) {
            event.accepted = false
            workspace.notice(qsTr("Wait for the operation to finish before closing."), false)
        }
    }
}
