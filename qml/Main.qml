import QtQuick
import QtQuick.Controls
import com.flufflinux.drives

ApplicationWindow {
    id: window
    LayoutMirroring.enabled: workspace.rtl
    LayoutMirroring.childrenInherit: true
    visible: true
    width: workspace.implicitWidth
    height: minimumHeight
    minimumWidth: Math.min(workspace.implicitWidth, Math.floor(screen.width * 0.98))
    minimumHeight: workspace.windowHeight(screen.height)
    title: workspace.windowTitle
    color: palette.window
    Storage { id: storage }
    Workspace {
        id: workspace
        anchors.fill: parent
        backend: storage
        rtl: Qt.application.layoutDirection === Qt.RightToLeft
        onOpenFolder: url => Qt.openUrlExternally(url)
    }
    onClosing: event => {
        if (workspace.anyWorking) {
            event.accepted = false
            workspace.notice(qsTr("Wait for the operation to finish before closing."), false)
        } else workspace.closeTools()
    }
}
