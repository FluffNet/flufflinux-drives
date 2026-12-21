import QtQuick
import QtQuick.Layouts
import QtQuick.Controls

Dialog {
    id: result
    required property var app
    readonly property var r: app.report
    // The benchmark returns decimal MB/s. Convert back to bytes for KDE.
    function rate(mbps) { return qsTr("%1/s").arg(app.size(mbps * 1000000)) }
    title: r.reads ? qsTr("Benchmark Results") : qsTr("SMART Data")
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
            Repeater {
                model: result.r.reads ? [
                    [qsTr("Average read speed"),result.rate(result.r.rate),result.r.reads],
                    ...(result.r.writes?.length ? [[qsTr("Average write speed"),result.rate(result.r.writeRate),result.r.writes]] : []),
                    [qsTr("Average access time"),result.r.latency.toLocaleString(Qt.locale(),"f",3)+" ms",result.r.times]] : []
                ColumnLayout {
                    id: chart
                    required property var modelData
                    Layout.fillWidth: true
                    Label { text: chart.modelData[0]+"   "+chart.modelData[1]; font.bold: true }
                    Canvas {
                        Layout.fillWidth: true; Layout.preferredHeight: 124
                        onWidthChanged: requestPaint()
                        onPaint: {
                            let ctx=getContext("2d")
                            ctx.reset()
                            let values=chart.modelData[2]
                            let max=Math.max(...values,0.001)
                            ctx.fillStyle=palette.base
                            ctx.fillRect(0,0,width,height)
                            ctx.strokeStyle=palette.highlight
                            ctx.lineWidth=2
                            ctx.beginPath()
                            values.forEach((v,i)=>ctx.lineTo(i*width/(values.length-1),height-3-v*(height-6)/max))
                            ctx.stroke()
                        }
                    }
                }
            }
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
