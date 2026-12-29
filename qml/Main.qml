import QtQuick
import QtQuick.Controls
import com.flufflinux.drives

ApplicationWindow {
    id: window
    LayoutMirroring.enabled: workspace.rtl
    LayoutMirroring.childrenInherit: true
    visible: true
    // Keep the usual opening size. On short or scaled displays KWin can
    // offer a smaller work area for the title bar and desktop panel.
    width: workspace.implicitWidth
    height: workspace.implicitHeight
    minimumWidth: Math.min(workspace.implicitWidth, Math.floor(screen.width * 0.98))
    minimumHeight: Math.min(workspace.implicitHeight, Math.floor(screen.height * 0.90))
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
        if (workspace.working) {
            event.accepted = false
            workspace.notice(qsTr("Wait for the operation to finish before closing."), false)
        }
    }
}
