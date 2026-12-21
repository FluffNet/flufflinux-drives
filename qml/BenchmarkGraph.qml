pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

ColumnLayout {
    id: graph
    required property var bench
    readonly property var row: bench.chart
    readonly property var measurements: bench.scores[row?.key] || ({})
    readonly property int run: Math.max(0, passes.currentIndex)
    readonly property int points: bench.duration * 5
    readonly property var sides: bench.modes.filter(side => measurements[side]?.runs?.length)
    readonly property real upper: {
        let peak = 0
        for (const side of sides) {
            for (const sample of samples(side)) peak = Math.max(peak,bench.value(sample))
        }
        if (!peak) return 1
        const scale = Math.pow(10,Math.floor(Math.log10(peak))-1)
        return Math.ceil(peak / (4*scale)) * 4 * scale
    }
    function samples(side) { return measurements[side]?.runs?.[run]?.samples || [] }
    function ink(side) {
        return side === "read" ? bench.accent
            : side === "write" ? (bench.dark ? "#5dc9f6" : "#0873ac")
            : (bench.dark ? "#efbf60" : "#976300")
    }
    function at(side) {
        return plot.pointer < 0 ? measurements[side]?.runs?.[run] : samples(side)[plot.pointer]
    }
    function restart() { passes.currentIndex=0; plot.pointer=-1; plot.requestPaint() }
    spacing: graph.bench.shortView ? 5 : 12

    RowLayout {
        Layout.fillWidth: true
        Label {
            Layout.fillWidth: true
            font.bold: true
            font.pixelSize: graph.bench.compact ? 15 : 18
            text: graph.row ? graph.row.label + "  " + graph.row.queue : ""
        }
        ComboBox {
            id: passes
            objectName: "graphRun"
            Accessible.name: qsTr("Measured run")
            model: Array.from({length: Math.max(0,...graph.sides.map(side => graph.measurements[side].runs.length))},
                              (_,i)=>qsTr("Run %1").arg(i+1))
            onActivated: plot.pointer = -1
        }
    }
    RowLayout {
        Layout.fillWidth: true
        Repeater {
            model: graph.sides
            ColumnLayout {
                id: key
                required property string modelData
                Layout.fillWidth: true
                Layout.preferredWidth: 1
                Layout.minimumWidth: 0
                spacing: 3
                RowLayout {
                    Rectangle {
                        implicitWidth: 10; implicitHeight: 10; radius: 5
                        color: graph.ink(key.modelData)
                    }
                    Label { text: graph.bench.heading(key.modelData); font.bold: true }
                }
                Label {
                    Layout.fillWidth: true
                    Layout.minimumWidth: 0
                    font.pixelSize: graph.bench.compact ? 17 : 25
                    fontSizeMode: Text.Fit
                    minimumPixelSize: 10
                    font.bold: true
                    text: graph.bench.displayValue(graph.at(key.modelData)) || "-"
                }
            }
        }
    }
    Rectangle {
        Layout.fillWidth: true
        Layout.preferredHeight: graph.bench.shortView ? Math.min(230, Math.max(110, graph.bench.app.height - 310)) : 245
        radius: 8
        color: graph.bench.surface
        Canvas {
            id: plot
            objectName: "benchmarkPlot"
            anchors.fill: parent
            anchors.margins: 10
            property int pointer: -1
            readonly property int plotLeft: graph.bench.compact ? 57 : 74
            readonly property real span: Math.max(1,width-plotLeft-11)
            readonly property real plotTop: 13
            readonly property real plotBottom: height-24
            readonly property var series: graph.sides.map(side=>({
                color:graph.ink(side), values:graph.samples(side).map(s=>graph.bench.value(s))
            }))
            onPointerChanged: requestPaint()
            onSeriesChanged: requestPaint()
            onWidthChanged: requestPaint()
            onHeightChanged: requestPaint()
            onVisibleChanged: if (visible) requestPaint()
            function xPos(i) { return plotLeft + span*(i+0.5)/graph.points }
            function yPos(v) { return plotBottom - (plotBottom-plotTop)*v/graph.upper }
            function inspect(px) { pointer=Math.max(0,Math.min(graph.points-1,Math.floor((px-plotLeft)*graph.points/span))) }
            onPaint: {
                let ctx=getContext("2d")
                ctx.reset()
                ctx.font="11px sans-serif"
                ctx.textAlign="right"
                ctx.textBaseline="middle"
                const text=graph.bench.palette.windowText
                ctx.fillStyle=Qt.alpha(text,0.78)
                ctx.lineWidth=1
                for(let i=0;i<=4;i++){
                    const value=i*graph.upper/4
                    const y=yPos(value)
                    ctx.strokeStyle=Qt.alpha(text,0.14)
                    ctx.beginPath();ctx.moveTo(plotLeft,y);ctx.lineTo(plotLeft+span,y);ctx.stroke()
                    const f=value>=1e6?(value/1e6).toFixed(1)+"M":value>=1e4?(value/1e3).toFixed(1)+"k":Number(value.toPrecision(4)).toString()
                    ctx.fillText(f,plotLeft-8,y)
                }
                ctx.textAlign="center"
                for(let i=0;i<=5;i++)
                    ctx.fillText(Number((i*graph.bench.duration/5).toFixed(1))+"s",plotLeft+i*span/5,height-7)
                if(pointer>=0) {
                    ctx.strokeStyle=Qt.alpha(text,0.55)
                    ctx.beginPath();ctx.moveTo(xPos(pointer),plotTop);ctx.lineTo(xPos(pointer),plotBottom);ctx.stroke()
                }
                for(const s of series) {
                    if(!s.values.length) continue
                    ctx.strokeStyle=s.color
                    ctx.lineWidth=2.5
                    ctx.lineJoin="round"
                    ctx.beginPath()
                    s.values.forEach((v,i)=>i?ctx.lineTo(xPos(i),yPos(v)):ctx.moveTo(xPos(i),yPos(v)))
                    ctx.stroke()
                    if(pointer>=0 && pointer<s.values.length){
                        ctx.fillStyle=s.color
                        ctx.beginPath();ctx.arc(xPos(pointer),yPos(s.values[pointer]),4,0,2*Math.PI);ctx.fill()
                    }
                }
            }
            MouseArea {
                anchors.fill: parent
                hoverEnabled: true
                onPositionChanged: mouse => plot.inspect(mouse.x)
                onPressed: mouse => plot.inspect(mouse.x)
                onExited: plot.pointer=-1
            }
        }
    }
    RowLayout {
        Layout.fillWidth: true
        Label {
            Layout.fillWidth: true
            wrapMode: Text.Wrap
            opacity: 0.78
            text: plot.pointer<0 ? qsTr("Samples every 200 ms") :
                qsTr("%1 to %2 s").arg((plot.pointer/5).toFixed(1)).arg(((plot.pointer+1)/5).toFixed(1))
        }
        ComboBox {
            objectName: "graphUnit"
            model: graph.bench.units
            currentIndex: graph.bench.unitIndex
            Accessible.name: qsTr("Graph unit")
            onActivated: graph.bench.unitIndex=currentIndex
        }
    }
}
