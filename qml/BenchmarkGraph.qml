pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

ColumnLayout {
    id: graph
    required property var bench
    readonly property var row: bench.chart
    readonly property var measurements: bench.scores[row?.key] || ({})
    readonly property var sides: bench.modes.filter(side => measurements[side]?.runs?.length)
    readonly property int runCount: Math.max(0, ...sides.map(side => measurements[side].runs.length))
    readonly property int firstRun: Math.max(0, passes.currentIndex - 1)
    readonly property int visibleRuns: passes.currentIndex > 0 ? 1 : Math.max(1, runCount)
    readonly property int pointsPerRun: bench.duration * 5
    readonly property int points: visibleRuns * pointsPerRun
    readonly property int divisions: Math.max(2, Math.min(5, Math.floor(plot.innerHeight / 38)))
    readonly property real upper: {
        let peak = 0
        for (const series of plot.series)
            for (const value of series.values) peak = Math.max(peak, value)
        if (!peak) return 1
        // Reserve room above peaks and round each tick to a readable interval.
        const step = peak * 1.06 / divisions
        const scale = Math.pow(10, Math.floor(Math.log10(step)) - 1)
        return Math.ceil(step / scale) * scale * divisions
    }
    function runName(index) { return qsTr("Run %1").arg(index + 1) }
    function ink(side) {
        if (side === "read") return bench.app.ink.readable(bench.accent, bench.surface, 3.2)
        if (side === "write") {
            // Breeze blue would otherwise give both traces the same hue.
            const hue = bench.accent.hslHue
            if (hue >= 0.45 && hue <= 0.72) return bench.dark ? "#ff9275" : "#b94426"
            return bench.dark ? "#5dc9f6" : "#0873ac"
        }
        return bench.dark ? "#efbf60" : "#976300"
    }
    function at(side) {
        const score = measurements[side]
        if (!score) return undefined
        if (plot.pointer < 0) return passes.currentIndex > 0 ? score.runs[firstRun] : score
        return score.runs[plot.pointerRun]?.samples[plot.pointer % pointsPerRun]
    }
    function restart() {
        passes.currentIndex = 0
        metric.currentIndex = row?.metric ?? bench.unitIndex
        plot.pointer = -1
        plot.requestPaint()
    }
    spacing: graph.bench.shortView ? 5 : 12

    RowLayout {
        Layout.fillWidth: true
        Label {
            Layout.fillWidth: true
            font.bold: true
            font.pixelSize: graph.bench.compact ? 15 : 18
            text: graph.row ? graph.row.label + "  " + graph.row.queue : ""
        }
        DriveComboBox {
            id: passes
            objectName: "graphRun"
            Accessible.name: qsTr("Measured run")
            visible: graph.runCount > 1
            model: [qsTr("All runs"), ...Array.from({length:graph.runCount}, (_,i)=>graph.runName(i))]
            onCurrentIndexChanged: plot.pointer = -1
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
                    Layout.fillWidth: true
                    Layout.minimumWidth: 0
                    Rectangle {
                        implicitWidth: 10; implicitHeight: 10; radius: 5
                        color: graph.ink(key.modelData)
                    }
                    Label {
                        Layout.fillWidth: true
                        Layout.minimumWidth: 0
                        text: graph.bench.heading(key.modelData)
                        font.bold: true
                        wrapMode: Text.Wrap
                    }
                }
                Item {
                    Layout.fillWidth: true
                    Layout.minimumWidth: 0
                    implicitHeight: pair.implicitHeight
                    RowLayout {
                        id: pair
                        width: Math.min(implicitWidth, parent.width)
                        x: graph.bench.app.rtl ? parent.width - width : 0
                        LayoutMirroring.enabled: false
                        spacing: graph.bench.compact ? 4 : 6
                        Label {
                            objectName: "graphValue-" + key.modelData
                            Layout.alignment: Qt.AlignBaseline
                            Layout.minimumWidth: 0
                            Layout.fillWidth: true
                            font.pixelSize: graph.bench.compact ? 17 : 25
                            fontSizeMode: Text.Fit
                            minimumPixelSize: 10
                            font.bold: true
                            text: graph.bench.displayValue(graph.at(key.modelData), metric.currentIndex) || "-"
                        }
                        Label {
                            objectName: "graphUnit-" + key.modelData
                            Layout.alignment: Qt.AlignBaseline
                            font.pixelSize: graph.bench.compact ? 11 : 14
                            opacity: 0.78
                            text: metric.currentText
                        }
                    }
                }
            }
        }
    }
    Rectangle {
        Layout.fillWidth: true
        Layout.fillHeight: true
        Layout.minimumHeight: 96
        Layout.preferredHeight: 96
        radius: 8
        color: graph.bench.surface
        Canvas {
            id: plot
            objectName: "benchmarkPlot"
            anchors.fill: parent
            anchors.margins: 10
            property int pointer: -1
            readonly property int pointerRun: graph.firstRun + Math.floor(pointer / graph.pointsPerRun)
            FontMetrics {
                id: metrics
                font.family: "sans-serif"
                font.pixelSize: 11
            }
            function tickLabel(value) {
                if (value >= 1e6) return (value/1e6).toLocaleString(Qt.locale(),"g",3) + "M"
                if (value >= 1e4) return (value/1e3).toLocaleString(Qt.locale(),"g",3) + "k"
                return value.toLocaleString(Qt.locale(),"g",4)
            }
            readonly property var labels: Array.from({length:graph.divisions+1},
                (_,i)=>tickLabel(i*graph.upper/graph.divisions))
            readonly property real plotLeft: Math.ceil(Math.max(...labels.map(t=>metrics.advanceWidth(t)))) + 10
            readonly property real span: Math.max(1,width-plotLeft-13)
            readonly property real runWidth: span / graph.visibleRuns
            readonly property real plotTop: Math.ceil(metrics.height) + 9
            readonly property real innerHeight: Math.max(1, height - plotTop - metrics.height - 7)
            readonly property real plotBottom: plotTop + innerHeight
            readonly property var series: graph.sides.map(side => {
                const values = []
                const runs = graph.measurements[side].runs
                for (const run of runs.slice(graph.firstRun, graph.firstRun + graph.visibleRuns)) {
                    for (const sample of run.samples)
                        values.push(graph.bench.value(sample, metric.currentIndex))
                }
                return {color: graph.ink(side), values: values}
            })
            Repeater {
                model: graph.visibleRuns
                Label {
                    required property int index
                    objectName: "graphRunLabel-" + index
                    x: plot.plotLeft + index * plot.runWidth + 6
                    width: Math.max(0, plot.runWidth - 9)
                    font.pixelSize: 12
                    font.bold: true
                    fontSizeMode: Text.HorizontalFit
                    minimumPixelSize: 10
                    horizontalAlignment: Text.AlignLeft
                    LayoutMirroring.enabled: false
                    readonly property int runIndex: graph.firstRun + index
                    FontMetrics { id: runMetrics; font.pixelSize: 12; font.bold: true }
                    readonly property string fullName: graph.runName(runIndex)
                    text: runMetrics.advanceWidth(fullName) > width ? String(runIndex + 1) : fullName
                    Accessible.name: fullName
                }
            }
            onLabelsChanged: requestPaint()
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
                for(let i=0;i<=graph.divisions;i++){
                    const value=i*graph.upper/graph.divisions
                    const y=yPos(value)
                    ctx.strokeStyle=Qt.alpha(text,0.14)
                    ctx.beginPath();ctx.moveTo(plotLeft,y);ctx.lineTo(plotLeft+span,y);ctx.stroke()
                    ctx.fillText(labels[i],plotLeft-8,y)
                }
                ctx.strokeStyle=Qt.alpha(text,0.45)
                ctx.lineWidth=1.5
                for(let i=0;i<graph.visibleRuns;i++){
                    const x=Math.round(plotLeft+i*runWidth)+0.5
                    ctx.beginPath();ctx.moveTo(x,2);ctx.lineTo(x,plotBottom);ctx.stroke()
                }
                ctx.textAlign="center"
                const ticks=graph.visibleRuns * (runWidth >= 190 ? 5 : 1)
                const seconds=graph.visibleRuns * graph.bench.duration
                for(let i=0;i<=ticks;i++)
                    ctx.fillText((i*seconds/ticks).toLocaleString(Qt.locale(),"g",3)+"s",plotLeft+i*span/ticks,height-7)
                if(pointer>=0) {
                    ctx.lineWidth=1
                    ctx.strokeStyle=Qt.alpha(text,0.55)
                    ctx.beginPath();ctx.moveTo(xPos(pointer),plotTop);ctx.lineTo(xPos(pointer),plotBottom);ctx.stroke()
                }
                for(const s of series) {
                    if(!s.values.length) continue
                    ctx.strokeStyle=s.color
                    ctx.lineWidth=2.5
                    ctx.lineJoin="round"
                    ctx.beginPath()
                    // Connect sample centers across runs without adding points at the dividers.
                    ctx.moveTo(plotLeft,yPos(s.values[0]))
                    s.values.forEach((v,i)=>ctx.lineTo(xPos(i),yPos(v)))
                    ctx.lineTo(xPos(s.values.length-0.5),yPos(s.values[s.values.length-1]))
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
                qsTr("Run %1, %2 to %3 s").arg(plot.pointerRun+1).arg(graph.bench.decimal(plot.pointer/5,1)).arg(graph.bench.decimal((plot.pointer+1)/5,1))
        }
        DriveComboBox {
            id: metric
            objectName: "graphUnit"
            model: graph.bench.units
            Accessible.name: qsTr("Graph unit")
        }
    }
}
