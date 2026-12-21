import QtQuick
import QtQuick.Layouts
import QtQuick.Controls

Dialog {
    id: result
    required property var app
    readonly property var r: app.report
    title: qsTr("SMART Data")
    anchors.centerIn: parent
    width: Math.min(620,app.width-30)
    height: Math.min(480,app.height-32)
    modal: true
    standardButtons: Dialog.Close
    contentItem: PaneScroll {
        id: scroll
        contentHeight: reportLayout.implicitHeight + 8
        ColumnLayout {
            id: reportLayout
            width: scroll.width-14
            spacing: 12
            Label { text: result.app.ltr(result.app.reportDevice.dev); font.bold: true }
            Label {
                visible: !!result.r.attributes
                Layout.fillWidth: true
                wrapMode: Text.Wrap
                textFormat: Text.PlainText
                text: [qsTr("Power-on hours  %1").arg(result.app.reportDevice.hours || 0), qsTr("Last self-test  %1").arg(result.app.reportDevice.testStatus || qsTr("Unknown")),
                    result.app.reportDevice.nvme ? "" : qsTr("ID   Attribute   Value / Worst / Threshold   (Raw)"),...(result.r.attributes || [])].join("\n")
                lineHeight: 1.35
            }
        }
    }
}
