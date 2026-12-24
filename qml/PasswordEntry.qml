import QtQuick
import QtQuick.Controls

TextField {
    id: field
    LayoutMirroring.enabled: false
    LayoutMirroring.childrenInherit: true
    implicitHeight: 36
    leftPadding: 7
    rightPadding: eye.width + 6
    echoMode: eye.checked ? TextInput.Normal : TextInput.Password
    onVisibleChanged: if (!visible) eye.checked = false
    onLengthChanged: if (!length) eye.checked = false

    ToolButton {
        id: eye
        objectName: field.objectName + "Eye"
        anchors.right: parent.right
        anchors.rightMargin: 2
        anchors.verticalCenter: parent.verticalCenter
        width: 32
        height: 32
        focusPolicy: Qt.TabFocus
        hoverEnabled: true
        checkable: true
        icon.width: 22
        icon.height: 22
        icon.name: checked ? "view-visible-off" : "view-visible"
        Accessible.name: checked ? qsTr("Hide password") : qsTr("Show password")
        ToolTip.visible: hovered
        ToolTip.text: Accessible.name
    }
}
