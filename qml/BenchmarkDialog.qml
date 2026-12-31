pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

DriveDialog {
    id: bench
    required property var app
    owner: app
    independent: true
    required property var drive
    property var scores: ({})
    property var chart: null
    property bool report: false
    property string selected: "all"
    property bool failed: false
    readonly property bool dark: palette.window.hslLightness < 0.5
    readonly property color surface: Qt.tint(palette.window, Qt.alpha(palette.windowText,0.055))
    readonly property color accent: {
        const base = app.palette.highlight
        return dark && base.hslLightness < 0.48 ? Qt.hsla(base.hslHue,base.hslSaturation*0.74,0.52,1) : base
    }
    readonly property var units: ["MB/s","GB/s","IOPS","µs"]
    property alias unitIndex: unit.currentIndex
    readonly property bool multiMetric: profile === "peak" || profile === "real"
    readonly property var reportRows: {
        const enabled = rows.filter(r => selected==="all" || selected===r.key)
        if (!multiMetric) return enabled
        const metrics = []
        for (const row of enabled) {
            for (const metric of (row.label === "RND4K" ? [0,2,3] : [0]))
                metrics.push(Object.assign({}, row, {metric:metric}))
        }
        return metrics
    }
    property string status: ""
    property string current: ""
    property bool rawRead: false
    property bool stopping: false
    property string preset: "default"
    property string profile: "default"
    property string mode: "both"
    property bool mixed: false
    property bool zero: false
    property int mixWrite: 30
    readonly property var job: app.jobFor(drive)
    readonly property bool running: job?.tool === bench
    readonly property bool compact: width < 510
    readonly property bool tightSetup: compact && shortView
    readonly property bool shortView: report ? height < 570 : height < 330
    readonly property bool temporary: mode !== "read" && !drive.ro && !drive.busy && !drive.system && !drive.optical && !drive.autoclear
        && !drive.filesystem && !drive.encrypted && !drive.swap && !drive.fs
        && ["gpt","dos"].includes(drive.table)
        && !!drive.volumes?.some(v => v.free && v.size >= (mib + Math.max(128,mib/8))*1048576)
    readonly property bool canStart: !app.benchmarking && !app.busyFor(drive) && !!drive.dev && !!drive.size && !!size.currentText
    readonly property int runs: count.currentIndex + 1
    readonly property int mib: 16 * Math.pow(2, size.currentIndex)
    readonly property int duration: preset === "flash" ? 1 : 5
    readonly property string sampleSize: size.currentText
    readonly property string summary: runs === 1 ? qsTr("1 run, %1 sample size").arg(sampleSize)
                                                : qsTr("%1 runs, %2 sample size").arg(runs).arg(sampleSize)
    readonly property bool sharedUnit: compact && mixed && !multiMetric
    readonly property var modes: mode === "read" || rawRead ? ["read"] : mode === "write" ? ["write"] : mixed ? ["read","write","mix"] : ["read","write"]
    readonly property var rows: {
        const seq = {key:"seq8", label:"SEQ1M", queue:"Q8T1"}
        const single = {key:"seq1", label:"SEQ1M", queue:"Q1T1"}
        const parallel = {key:"rnd32", label:"RND4K", queue:preset === "nvme" ? "Q32T16" : "Q32T1"}
        const random = {key:"rnd1", label:"RND4K", queue:"Q1T1"}
        if (profile === "peak") return [seq, parallel]
        if (profile === "real") return [single, random]
        if (profile === "demo") return [seq]
        return [seq, preset === "nvme" ? {key:"seq128", label:"SEQ128K", queue:"Q32T1"} : single, parallel, random]
    }
    readonly property bool hasResults: Object.keys(scores).length > 0
    readonly property bool longLabel: reportRows.some(row => row.label === "SEQ128K" || row.queue === "Q32T16")
    readonly property int columnWidth: Math.max(longLabel ? (compact ? 56 : 68) : (compact ? 44 : 54),
                                                Math.ceil(testHeading.implicitWidth))
    readonly property int columnGap: compact ? 9 : 12
    readonly property int rowHeight: shortView ? Math.min(58,Math.max(39,Math.floor((height - 259)/4))) : app.scaled(66)

    title: qsTr("Benchmark Drive")
    font.pixelSize: app.bodyPixels
    width: dialogWindow.width
    height: dialogWindow.height
    readonly property bool compactWindow: width < 516 || shortView
    property size automaticSize
    // Give results and graphs more room by default, but respect a manual resize.
    function fitPage() {
        if (visible && (dialogWindow.visibility !== Window.Windowed ||
                        width !== automaticSize.width || height !== automaticSize.height)) return
        const margin = app.width < 540 || app.height < 590 ? 12 : 24
        const w = Math.min(app.scaled(chart ? 880 : report ? 744 : 544), app.width - margin)
        dialogWindow.width = w
        const desired = chart ? Math.min(app.scaled(810), app.scaled(450) + w * 0.43)
            : report ? app.scaled(590)
            : pageHeight(body) + hiddenSetupHeight + pageHeight(footer) + 50
        const h = Math.ceil(Math.min(app.height - margin, desired))
        dialogWindow.height = h
        // Window geometry changes are delivered asynchronously on Wayland.
        automaticSize = Qt.size(w, h)
    }
    onReportChanged: if (visible) Qt.callLater(fitPage)
    onChartChanged: if (visible) Qt.callLater(fitPage)
    readonly property real hiddenSetupHeight: report || advanced.checked ? 0
        : presets.implicitHeight + extras.implicitHeight + 2 * setup.spacing
    topPadding: shortView ? 4 : 16
    bottomPadding: shortView ? 4 : 12
    leftPadding: compactWindow ? 10 : 18
    rightPadding: leftPadding
    spacing: shortView ? 2 : 6
    windowTitle: (chart ? qsTr("Performance Graph") : report && !running ? qsTr("Benchmark Results") : title)
                 + " - " + app.ltr(drive.dev)
    closePolicy: running ? Popup.NoAutoClose : Popup.CloseOnEscape
    onAboutToHide: app.cancelDeferred(bench)

    function begin() {
        size.currentIndex = Math.max(0, Math.min(6, Math.floor(Math.log2(drive.size / 16777216))))
        fitPage()
        open()
    }
    function clearResults() {
        failed = false
        scores = {}
        status = ""
        current = ""
        rawRead = false
        stopping = false
    }
    function start(key) {
        if (!canStart) return
        if (app.deferUntilScanned(bench, () => bench.start(key))) return
        if (mib * 1048576 > drive.size) {
            status = qsTr("Choose a smaller test size for this drive.")
            return
        }
        const request = {op:"benchmark", disk:drive.id, token:drive.token, temporary:temporary,
            whole:true, automatic:true, runs:runs, rangeMiB:mib,
            test:key, preset:preset, profile:profile, mode:mode, mix:mixed, mixWrite:mixWrite, zero:zero}
        if (!app.submit(request,title,bench)) return
        selected = key
        report = true
        failed = false
        scores = {}
        stopping = false
        status = qsTr("Preparing test…")
        scroll.contentY = 0
    }
    function stop() {
        if (!running || stopping) return
        stopping = true
        status = qsTr("Stopping…")
        job.cancel()
    }
    function merge(event) {
        if (event.scratch !== undefined) rawRead = !event.scratch
        if (event.scores) scores = Object.assign({},scores,event.scores)
    }
    function update(event) {
        merge(event)
        if (stopping) return
        current = event.test ? event.test + event.mode : ""
        if (event.stage === "create") status = qsTr("Creating temporary partition…")
        else if (event.stage === "cleanup") status = qsTr("Removing temporary partition…")
        else if (event.stage === "mount") status = qsTr("Checking available space…")
        else if (event.preparing) {
            status = qsTr("Preparing temporary file…")
            if (event.prepared) status += " " + Math.floor(100*event.prepared/mib) + "%"
        } else if (event.interval) {
            status = qsTr("Next test in %1 s").arg(event.interval)
        } else {
            const row = rows.find(r => r.key === event.test)
            if (!row) return
            const step = event.pass ? qsTr("Run %1 of %2").arg(event.pass).arg(runs) : qsTr("Warm-up")
            status = qsTr("%1, %2 %3").arg(step).arg(heading(event.mode)).arg(app.ltr(row.label + " " + row.queue))
        }
    }
    function complete(event) {
        merge(event)
        current = ""
        stopping = false
        failed = !!event.error
        status = event.error || (event.cancelled ? qsTr("Stopped") : qsTr("Completed"))
    }
    function heading(side) {
        return side === "read" ? qsTr("Read") : side === "write" ? qsTr("Write") : qsTr("Mix")
    }
    function value(cell, metric = unit.currentIndex) {
        if (!cell) return 0
        return [cell.bytesPerSecond / 1e6, cell.bytesPerSecond / 1e9, cell.iops, cell.micros][metric] || 0
    }
    function displayValue(cell, metric = unit.currentIndex) {
        if (!cell) return ""
        const number = value(cell,metric)
        return number.toLocaleString(Qt.locale(),"f",metric===1 ? 3 : number>=1000000 ? 0 : 2)
    }
    function meter(cell,metric) {
        if (!cell) return 0
        const ratio = metric===3 ? 1 - Math.log10(cell.micros)/6 : Math.log10(cell.bytesPerSecond/100000)/6
        return Math.max(0,Math.min(1,ratio))
    }
    function showGraph(row) {
        chart = row
        chartView.restart()
        scroll.contentY=0
    }
    function back() {
        chart = null
        scroll.contentY = 0
    }
    function decimal(number, places) {
        return number.toLocaleString(Qt.locale(),"f",places)
    }
    function copyResults() {
        let lines = [qsTr("Drives") + " " + Qt.application.version, [app.title(drive),app.subtitle(drive)].filter(Boolean).join("  "), summary]
        for (const side of modes) {
            for (const row of rows) {
                const c = scores[row.key]?.[side]
                if (!c) continue
                lines.push([heading(side),row.label,row.queue,decimal(c.bytesPerSecond/1e6,3)+" MB/s",
                    decimal(c.iops,1)+" IOPS",decimal(c.micros,2)+" µs"].join("\t"))
            }
        }
        clipboard.text = lines.join("\n")
        clipboard.selectAll()
        clipboard.copy()
        clipboard.deselect()
        status = qsTr("Results copied")
    }

    component Picker: DriveComboBox {
        Layout.fillWidth: true
        Layout.minimumWidth: 0
        enabled: !bench.running
        onActivated: bench.clearResults()
    }
    component Caption: Label {
        opacity: 0.78
        Layout.fillWidth: true
        Layout.minimumWidth: 0
        wrapMode: Text.Wrap
    }
    component Score: Rectangle {
        id: cell
        required property string side
        required property var row
        readonly property var score: bench.scores[row.key]?.[side]
        readonly property int metric: row.metric ?? bench.unitIndex
        readonly property bool active: bench.current === row.key + side
        Layout.fillWidth: true
        Layout.preferredWidth: 1
        Layout.minimumWidth: 0
        Layout.fillHeight: true
        color: bench.surface
        radius: 7
        clip: true
        Accessible.role: Accessible.StaticText
        Accessible.name: row.label + " " + row.queue + " " + bench.heading(side) + " " + number.text + " " + bench.units[metric]
        Rectangle {
            height: parent.height
            anchors.left: parent.left
            width: parent.width * bench.meter(cell.score,cell.metric)
            color: Qt.alpha(bench.accent,bench.dark ? 0.24 : 0.15)
            radius: 6
        }
        Label {
            id: number
            anchors.fill: parent
            anchors.margins: bench.compact ? 4 : 12
            text: cell.score ? bench.displayValue(cell.score,cell.metric) : cell.active ? "…" : "-"
            opacity: cell.score || cell.active ? 1 : 0.45
            horizontalAlignment: cell.score ? Text.AlignRight : Text.AlignHCenter
            verticalAlignment: Text.AlignVCenter
            font.bold: true
            font.pixelSize: bench.app.scaled(bench.compact ? 21 : bench.mixed ? 24 : 29)
            fontSizeMode: Text.Fit
            minimumPixelSize: 9
        }
        Rectangle {
            visible: cell.active || !!cell.score
            height: 3
            radius: 1.5
            anchors.left: parent.left
            anchors.bottom: parent.bottom
            width: parent.width * (cell.active ? 1 : bench.meter(cell.score,cell.metric))
            color: bench.accent
        }
        ToolTip.visible: hover.hovered && !!cell.score
        ToolTip.text: cell.score ? bench.decimal(cell.score.bytesPerSecond/1e6,3)+" MB/s\n"+bench.decimal(cell.score.iops,1)+" IOPS\n"+bench.decimal(cell.score.micros,2)+" µs" : ""
        HoverHandler { id: hover }
    }
    contentItem: PaneScroll {
        id: scroll
        objectName: "benchmarkScroll"
        enabled: !bench.app.queued(bench)
        contentHeight: body.implicitHeight + 4
        ColumnLayout {
            id: body
            width: scroll.width - scroll.gutter
            height: bench.chart ? Math.max(implicitHeight, scroll.height - 4) : implicitHeight
            x: bench.app.rtl ? scroll.width - width : 0
            spacing: bench.shortView ? 4 : 9
            RowLayout {
                Layout.fillWidth: true
                spacing: 10
                DiskIcon {
                    objectName: "benchmarkIcon"
                    inDialog: true
                    drive: bench.app.currentDrive(bench.drive)
                    Layout.preferredWidth: bench.shortView ? 38 : 48
                    Layout.preferredHeight: Layout.preferredWidth
                }
                ColumnLayout {
                    Layout.fillWidth: true
                    Layout.minimumWidth: 0
                    spacing: 2
                    Label {
                        text: bench.app.title(bench.drive)
                        textFormat: Text.PlainText
                        Layout.fillWidth: true
                        Layout.minimumWidth: 0
                        font.pixelSize: 17 + bench.app.textGrowth
                        font.bold: true
                        wrapMode: Text.Wrap
                        maximumLineCount: 2
                        elide: Text.ElideRight
                    }
                    Caption {
                        objectName: "benchmarkSubtitle"
                        text: bench.app.subtitle(bench.drive)
                        visible: !!text
                    }
                    Caption {
                        objectName: "benchmarkSummary"
                        visible: bench.report && !bench.chart
                        text: bench.summary
                    }
                }
            }
            Rectangle { Layout.fillWidth: true; implicitHeight: 1; color: bench.app.line }
            ColumnLayout {
                id: setup
                visible: !bench.report
                Layout.fillWidth: true
                spacing: bench.tightSetup ? 3 : 10
                GridLayout {
                    columns: bench.compact ? 3 : 4
                    columnSpacing: 10
                    rowSpacing: bench.tightSetup ? 3 : 6
                    Layout.fillWidth: true
                    Caption { text: qsTr("Runs:") }
                    Caption { text: qsTr("Test size:") }
                    Caption { text: qsTr("Unit:") }
                    Caption { visible: !bench.compact; text: qsTr("Workload:") }
                    Picker {
                        id: count
                        objectName: "benchmarkRuns"
                        Accessible.name: qsTr("Runs")
                        Layout.preferredWidth: 70
                        model: ["1","2","3","4","5","6","7","8","9"]
                        currentIndex: 2
                    }
                    Picker {
                        id: size
                        objectName: "benchmarkSize"
                        Accessible.name: qsTr("Test size")
                        Layout.preferredWidth: 124
                        model: ["16 MiB","32 MiB","64 MiB","128 MiB","256 MiB","512 MiB","1 GiB","2 GiB","4 GiB","8 GiB","16 GiB","32 GiB","64 GiB"]
                            .map(label => bench.app.rtl ? bench.app.ltr(label) : label)
                        currentIndex: 6

                        // The full size list is taller than the room below this field.
                        // Keep the popup attached below the field.
                        property real roomBelow: 0
                        function measurePopup() {
                            roomBelow = bench.dialogWindow.height - mapToItem(bench.dialogWindow.contentItem, 0, height).y - 8
                        }
                        popup.width: size.width
                        popup.focus: false
                        popup.y: size.height
                        popup.height: {
                            const padding = size.popup.topPadding + size.popup.bottomPadding
                            const row = size.popup.contentItem.contentHeight / size.count || size.height
                            const rows = Math.max(1, Math.min(9, Math.floor((size.roomBelow - padding) / row)))
                            // An odd number of rows keeps the selection centered without clipping either edge.
                            return padding + (rows % 2 ? rows : rows - 1) * row
                        }
                        popup.onAboutToShow: size.measurePopup()
                        popup.onOpened: size.popup.contentItem.positionViewAtIndex(size.currentIndex, ListView.Center)
                        Connections {
                            target: bench.dialogWindow
                            function onHeightChanged() {
                                if (size.popup.visible) Qt.callLater(size.measurePopup)
                            }
                        }
                    }
                    DriveComboBox {
                        id: unit
                        objectName: "benchmarkUnit"
                        Accessible.name: qsTr("Unit")
                        Layout.fillWidth: true
                        Layout.preferredWidth: 99
                        Layout.minimumWidth: 0
                        enabled: !bench.multiMetric
                        model: bench.units
                    }
                    Caption { visible: bench.compact; text: qsTr("Workload:") }
                    DriveComboBox {
                        id: workload
                        objectName: "benchmarkWorkload"
                        Layout.fillWidth: true
                        Layout.preferredWidth: 170
                        Layout.columnSpan: bench.compact ? 2 : 1
                        Layout.minimumWidth: 0
                        Accessible.name: qsTr("Workload")
                        model: [qsTr("All tests")].concat(bench.rows.map(r => r.label+"  "+r.queue))
                    }
                }
                AbstractButton {
                    id: advanced
                    objectName: "benchmarkAdvanced"
                    text: qsTr("Advanced")
                    checkable: true
                    hoverEnabled: true
                    Layout.alignment: Qt.AlignLeft
                    implicitHeight: bench.tightSetup ? 24 : 30
                    contentItem: RowLayout {
                        spacing: 5
                        Kirigami.Icon {
                            Layout.preferredWidth: 16
                            Layout.preferredHeight: 16
                            source: advanced.checked ? "arrow-down" : bench.app.rtl ? "arrow-left" : "arrow-right"
                            isMask: true
                            color: bench.palette.windowText
                        }
                        Label {
                            text: advanced.text
                            font.underline: advanced.visualFocus || advanced.hovered
                        }
                    }
                }
                GridLayout {
                    id: presets
                    visible: advanced.checked
                    Layout.fillWidth: true
                    columns: bench.compact ? 2 : 3
                    columnSpacing: 10
                    rowSpacing: bench.tightSetup ? 3 : 6
                    Caption { text: qsTr("Preset:") }
                    Caption { visible: !bench.compact; text: qsTr("Profile:") }
                    Caption { visible: !bench.compact; text: qsTr("Mode:") }
                    Picker {
                        objectName: "benchmarkPreset"
                        Accessible.name: qsTr("Preset")
                        Layout.preferredWidth: 130
                        model: [qsTr("Default"),qsTr("NVMe SSD"),qsTr("Flash memory")]
                        onActivated: {
                            bench.preset = ["default","nvme","flash"][currentIndex]
                            workload.currentIndex = 0
                        }
                    }
                    Caption { visible: bench.compact; text: qsTr("Profile:") }
                    Picker {
                        objectName: "benchmarkProfile"
                        Accessible.name: qsTr("Profile")
                        Layout.preferredWidth: 195
                        model: [qsTr("Default"),qsTr("Peak performance"),qsTr("Real world performance"),qsTr("Demo")]
                        onActivated: {
                            bench.profile = ["default","peak","real","demo"][currentIndex]
                            if (bench.profile === "demo") bench.mixed = false
                            workload.currentIndex = 0
                        }
                    }
                    Caption { visible: bench.compact; text: qsTr("Mode:") }
                    Picker {
                        objectName: "benchmarkMode"
                        Accessible.name: qsTr("Mode")
                        Layout.preferredWidth: 151
                        model: [qsTr("Read and write"),qsTr("Read only"),qsTr("Write only")]
                        onActivated: {
                            bench.mode = ["both","read","write"][currentIndex]
                            if (bench.mode !== "both") bench.mixed = false
                        }
                    }
                }
                GridLayout {
                    id: extras
                    visible: advanced.checked
                    Layout.fillWidth: true
                    columnSpacing: 8
                    rowSpacing: 6
                    readonly property bool stacked: mixedToggle.implicitWidth + zeroToggle.implicitWidth
                        + (bench.mixed ? 102 : 0) + 3 * columnSpacing > scroll.width - scroll.gutter
                    columns: stacked ? 1 : 4
                    CheckBox {
                        id: mixedToggle
                        objectName: "benchmarkMixed"
                        text: qsTr("Add mixed test")
                        enabled: bench.mode === "both" && bench.profile !== "demo"
                        checked: bench.mixed
                        onToggled: { bench.mixed = checked; bench.clearResults() }
                    }
                    Picker {
                        objectName: "benchmarkRatio"
                        visible: bench.mixed
                        Accessible.name: qsTr("Read/write ratio")
                        Layout.preferredWidth: 94
                        Layout.maximumWidth: 102
                        model: ["90/10","80/20","70/30","60/40","50/50","40/60","30/70","20/80","10/90"]
                        currentIndex: 2
                        onCurrentIndexChanged: bench.mixWrite=(currentIndex+1)*10
                    }
                    Item { visible: !extras.stacked; Layout.fillWidth: true }
                    CheckBox {
                        id: zeroToggle
                        objectName: "benchmarkZero"
                        text: qsTr("Zero fill")
                        checked: bench.zero
                        onToggled: { bench.zero = checked; bench.clearResults() }
                    }
                }
                Label {
                    Layout.fillWidth: true
                    wrapMode: Text.Wrap
                    opacity: 0.8
                    objectName: "benchmarkNotice"
                    visible: !!bench.drive.ro
                    text: qsTr("This drive is read-only.")
                }
            }
            ColumnLayout {
                visible: bench.report && !bench.chart
                Layout.fillWidth: true
                spacing: bench.shortView ? 3 : 7
                RowLayout {
                    Layout.fillWidth: true
                    Layout.preferredHeight: Math.max(implicitHeight, bench.shortView ? 20 : 28)
                    spacing: bench.columnGap
                    Label {
                        id: testHeading
                        Layout.preferredWidth: bench.columnWidth
                        text: bench.sharedUnit ? unit.currentText : qsTr("Test")
                        font.bold: true
                    }
                    Item { Layout.preferredWidth: 36 }
                    Repeater {
                        model: bench.modes
                        Label {
                            required property string modelData
                            Layout.fillWidth: true
                            Layout.minimumWidth: 0
                            Layout.preferredWidth: 1
                            horizontalAlignment: Text.AlignHCenter
                            font.bold: true
                            fontSizeMode: Text.HorizontalFit
                            minimumPixelSize: 11
                            wrapMode: Text.Wrap
                            text: bench.heading(modelData) + (bench.sharedUnit || bench.multiMetric ? "" : " (" + unit.currentText + ")")
                        }
                    }
                }
                Repeater {
                    model: bench.reportRows
                    RowLayout {
                        id: line
                        required property var modelData
                        Layout.fillWidth: true
                        Layout.preferredHeight: bench.rowHeight
                        spacing: bench.columnGap
                        ColumnLayout {
                            objectName: "workload-" + line.modelData.key
                            Layout.preferredWidth: bench.columnWidth
                            Layout.minimumWidth: bench.columnWidth
                            Layout.maximumWidth: bench.columnWidth
                            spacing: 3
                            Label { text: line.modelData.label; font.bold: true; font.pixelSize: bench.compact ? 12 : 15 }
                            Label { text: line.modelData.queue; opacity: 0.76 }
                            Label {
                                visible: bench.multiMetric
                                text: bench.units[line.modelData.metric ?? 0]
                                font.pixelSize: 11
                            }
                        }
                        ActionButton {
                            objectName: "graph-" + line.modelData.key
                            symbol: "office-chart-line"
                            hint: qsTr("Graph for %1 %2").arg(line.modelData.label).arg(line.modelData.queue)
                            enabled: !bench.running && !!bench.scores[line.modelData.key]
                            onClicked: bench.showGraph(line.modelData)
                        }
                        Score { side:"read"; visible:bench.modes.includes("read"); row:line.modelData; objectName:"read-" + row.key }
                        Score { side:"write"; visible:bench.modes.includes("write"); row:line.modelData; objectName:"write-" + row.key }
                        Score { side:"mix"; row:line.modelData; visible:bench.modes.includes("mix") }
                    }
                }
                Label {
                    Layout.fillWidth: true
                    wrapMode: Text.Wrap
                    opacity: 0.77
                    visible: bench.rawRead && bench.mode !== "read" && !bench.drive.ro
                    text: qsTr("Read only. No writable test folder with enough free space was available.")
                }
            }
            BenchmarkGraph {
                id: chartView
                objectName: "benchmarkGraph"
                Layout.fillWidth: true
                Layout.fillHeight: true
                visible: !!bench.chart
                bench: bench
            }
        }
    }
    footer: ColumnLayout {
        spacing: 4
        Label {
            objectName: "benchmarkStatus"
            visible: !bench.chart && text.length>0 && (bench.running || bench.failed || !bench.hasResults || text!==qsTr("Completed"))
            Layout.fillWidth: true
            Layout.leftMargin: 14; Layout.rightMargin: 14
            text: bench.status
            textFormat: Text.PlainText
            wrapMode: Text.Wrap
        }
        DriveProgressBar {
            Layout.fillWidth: true
            Layout.leftMargin: 14; Layout.rightMargin: 14
            visible: bench.running
            value: Math.max(0,bench.job?.progress ?? 0)
        }
        RowLayout {
            Layout.fillWidth: true
            Layout.leftMargin: 12; Layout.rightMargin: 12; Layout.bottomMargin: bench.shortView ? 6 : 12
            // Keep the graph's return action at the left edge in both directions.
            layoutDirection: bench.chart && bench.app.rtl ? Qt.RightToLeft : Qt.LeftToRight
            Button {
                visible: bench.report && !bench.running && !bench.chart && bench.hasResults
                icon.name: "edit-copy"
                text: qsTr("Copy Results")
                onClicked: bench.copyResults()
            }
            Button {
                objectName: "graphBack"
                visible: !!bench.chart
                LayoutMirroring.enabled: false
                LayoutMirroring.childrenInherit: true
                icon.name: "go-previous"
                text: qsTr("Back")
                onClicked: bench.back()
            }
            Item { Layout.fillWidth: true }
            Button {
                objectName: "benchmarkClose"
                icon.name: bench.running ? "dialog-cancel" : "window-close"
                text: bench.running ? qsTr("Stop") : qsTr("Close")
                enabled: !bench.stopping
                onClicked: bench.running ? bench.stop() : bench.close()
            }
            Button {
                objectName: "benchmarkStart"
                visible: !bench.report
                enabled: bench.canStart
                text: qsTr("Start Benchmark")
                icon.name: "media-playback-start"
                onClicked: bench.start(workload.currentIndex > 0 ? bench.rows[workload.currentIndex-1].key : "all")
            }
        }
    }
    TextEdit { id: clipboard; visible: false; textFormat: TextEdit.PlainText }
}
