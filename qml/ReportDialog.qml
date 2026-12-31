import QtQuick
import QtQuick.Layouts
import QtQuick.Controls
import org.kde.kirigami as Kirigami

DriveDialog {
    id: result
    required property var app
    owner: app
    independent: true
    required property var driveView
    required property var drive
    readonly property var d: app.currentDrive(drive)
    readonly property var view: driveView.healthFor(d)
    readonly property var stats: d.nvmeStats || {}
    readonly property var issues: d.healthIssues || []
    readonly property bool narrow: width < 700
    title: qsTr("Drive Health Status")
    windowTitle: title + " - " + app.ltr(drive.dev)
    font.pixelSize: app.bodyPixels
    width: dialogWindow.width
    height: dialogWindow.height
    standardButtons: Dialog.Close
    onAboutToHide: app.cancelDeferred(result)
    function begin() {
        dialogWindow.width = Math.min(app.scaled(850), app.width - 24)
        dialogWindow.height = Math.min(app.scaled(730), app.height - 28)
        open()
    }
    readonly property bool testing: d.testStatus === "inprogress"
    readonly property bool requesting: app.jobFor(drive)?.tool === result
    readonly property string badSectorCount: view.hasSmartData && !d.nvme && Number.isInteger(d.badSectors)
        && d.badSectors >= 0 ? number(d.badSectors) : ""
    readonly property int badSectorLevel: badSectorCount && d.badSectors > 0 ? d.badSectorLevel || 0 : 0
    readonly property string tolerance: view.hasLife ? qsTr("%1% left").arg(d.lifeRemaining) : ""
    property string testMessage: ""
    function requestTest() {
        if (app.busyFor(result.drive)) return
        const op = testing ? "abortTest" : "selftest"
        if (app.deferUntilScanned(result, () => {
            if (result.d.smartEnabled && result.testing === (op === "abortTest"))
                result.requestTest()
        })) return
        if (app.submit({op:op, disk:d.id, token:d.token, whole:true, kind:testType.currentIndex ? "extended" : "short"},
                       testing ? qsTr("Stop SMART Self-Test") : qsTr("Start SMART Self-Test"), result))
            testMessage = ""
    }
    onTestingChanged: testMessage = ""

    function tone(level) {
        return level === 2 ? app.ink.negative
             : level === 1 ? app.ink.warning
             : level === 0 ? app.ink.positive : palette.text
    }
    function number(v) {
        if (v == null || v < 0) return "-"
        return Number.isSafeInteger(Number(v)) ? Number(v).toLocaleString(Qt.locale(),"f",0) : String(v)
    }
    function degrees(k) {
        return k > 0 && k < 65535 ? qsTr("%1 °C").arg(Math.round(k - 273.15)) : ""
    }
    function attributeValue(row) {
        if (row.value == null) return "-"
        if (row.unit === 4) return degrees(row.value / 1000) || "-"
        if (row.unit === 2) return qsTr("%1 h").arg((row.value / 3600000).toLocaleString(Qt.locale(),"f",1))
        if (row.unit === 3 || row.unit === 1) return number(row.value)
        return "-"
    }
    function attributeName(row) {
        const name = row.name.replace(/[-_]+/g, " ")
        if (!name) return qsTr("Vendor specific")
        const key = name.toLowerCase()
        const translated = qsTranslate("Storage", key)
        return translated === key ? name[0].toUpperCase() + name.slice(1) : translated
    }
    readonly property string lastTest: {
        const test = d.testStatus
        if (requesting) return testing ? qsTr("Stopping…") : qsTr("Starting…")
        if (testMessage) return testMessage
        if (testing) return Number.isInteger(d.testRemaining) && d.testRemaining >= 0 && d.testRemaining <= 100
            ? qsTr("In progress, %1% complete").arg(100 - d.testRemaining) : qsTr("In progress")
        if (!test || test === "never" || (test === "success" && !d.testObserved))
            return qsTr("No result recorded by Drives")
        const outcome = test === "success" ? qsTr("Passed") : issues.includes("selftest") ? qsTr("Failed")
            : test.startsWith("abort") ? qsTr("Aborted") : qsTr("Interrupted")
        if (!d.testObserved) return qsTr("Last result: %1").arg(outcome)
        const date = new Date(d.testObserved * 1000).toLocaleDateString(Qt.locale(), Locale.ShortFormat)
        return qsTr("Last observed: %1 (%2)").arg(outcome).arg(date)
    }
    readonly property var explanations: {
        if (!visible || !view.hasSmartData) return []
        const info = {
            failure: qsTr("SMART predicts drive failure."),
            critical: qsTr("The controller reports a critical fault."),
            degraded: qsTr("The controller reports reduced reliability due to media or internal errors."),
            readonly: qsTr("The controller has switched the drive to read-only mode."),
            spare: qsTr("Spare capacity is below the drive's limit."),
            volatile_mem: qsTr("The drive's memory backup failed. A power loss can erase pending writes."),
            pmr_readonly: qsTr("The persistent memory region is read-only or unreliable."),
            sectors: qsTr("SMART reports bad sectors. The drive did not identify how many were remapped."),
            pending: qsTr("The drive could not read some sectors and will retry or remap them (%1 pending).").arg(number(d.pendingSectors)),
            uncorrectable: qsTr("The drive recorded uncorrectable sectors (%1). Data in those sectors may be lost.").arg(number(d.uncorrectable)),
            prefail: qsTr("A SMART pre-failure attribute has reached its failure threshold."),
            attributes: qsTr("One or more SMART attributes have reached their thresholds."),
            media: qsTr("The controller recorded unrecovered media or data integrity errors (%1).").arg(number(stats.media_errors)),
            selftest: qsTr("The last drive self-test failed."),
            wear: qsTr("The SSD has used %1% of its rated endurance.").arg(100 - d.lifeRemaining),
            exhausted: qsTr("The SSD has reached the end of its rated write life.")
        }
        let lines = issues.map(key => info[key] || info.critical)
        if (view.heat) {
            lines.unshift((d.criticalWarnings || []).includes("temperature")
                ? qsTr("The controller reports a temperature outside its safe range. Check cooling and ambient temperature.")
                : qsTr("The temperature has reached the %1 °C limit. Pause heavy use and check cooling.").arg(view.heat === 2 ? d.criticalC : d.warningC))
        }
        if (view.health === 2) lines.push(qsTr("Back up important files now and arrange a replacement."))
        else if (view.health === 1) lines.push(issues.includes("wear")
            ? qsTr("Check your backup and plan a replacement.")
            : qsTr("Back up important files and run an extended SMART self-test."))
        if (!view.health && d.reallocated > 0)
            lines.push(qsTr("The drive remapped %1 sectors. Keep a backup and watch for increases.").arg(number(d.reallocated)))
        return lines
    }
    readonly property var rows: {
        if (!visible || !view.hasSmartData) return []
        if (!d.nvme) {
            const attributes = (d.ataRows || []).map(a => ({
                level: a.unit === 4 ? Math.max(a.level, view.heat) : a.level,
                cells: [a.id, attributeName(a), number(a.current), number(a.worst), number(a.threshold), attributeValue(a)]
            }))
            // A total has no SMART ID or normalized scores of its own.
            if (badSectorCount && d.badSectors > 0)
                attributes.unshift({level: badSectorLevel,
                    cells: ["", qsTr("Bad sectors (total)"), "", "", "", badSectorCount]})
            return attributes
        }
        const out = []
        function add(id, name, value, level = 0) {
            if (value != null && value !== "") out.push({level:level, cells:[id, name, String(value)]})
        }
        const flags = d.criticalWarnings
        if (flags) add("01", qsTr("Critical warnings"), flags.length ? number(flags.length) : qsTr("None"), flags.length ? 2 : 0)
        add("02", qsTr("Composite temperature"), degrees(d.temperature), view.heat)
        if (stats.avail_spare != null) add("03", qsTr("Available spare"), stats.avail_spare + "%", issues.includes("spare") ? 2 : 0)
        if (stats.spare_thresh != null) add("04", qsTr("Spare threshold"), stats.spare_thresh + "%")
        if (stats.percent_used != null) add("05", qsTr("Life used"), stats.percent_used + "%", d.wearLevel || 0)
        if (stats.total_data_read != null) add("06", qsTr("Host reads"), app.size(Number(stats.total_data_read)))
        if (stats.total_data_written != null) add("07", qsTr("Host writes"), app.size(Number(stats.total_data_written)))
        if (stats.ctrl_busy_time != null) add("0A", qsTr("Controller busy time"), qsTr("%1 min").arg(number(stats.ctrl_busy_time)))
        if (stats.power_cycles != null) add("0B", qsTr("Power cycles"), number(stats.power_cycles))
        if (d.hours != null) add("0C", qsTr("Power-on hours"), number(d.hours))
        if (stats.unsafe_shutdowns != null) add("0D", qsTr("Unsafe shutdowns"), number(stats.unsafe_shutdowns))
        if (stats.media_errors != null) add("0E", qsTr("Media and data integrity errors"), number(stats.media_errors), issues.includes("media") ? 1 : 0)
        if (stats.num_err_log_entries != null) add("0F", qsTr("Error log entries"), number(stats.num_err_log_entries))
        if (stats.warning_temp_time != null) add("10", qsTr("Time at warning temperature"), qsTr("%1 min").arg(number(stats.warning_temp_time)))
        if (stats.critical_temp_time != null) add("11", qsTr("Time at critical temperature"), qsTr("%1 min").arg(number(stats.critical_temp_time)))
        const sensors = stats.sensors || []
        sensors.forEach((k,i) => add((18+i).toString(16),qsTr("Temperature sensor %1").arg(i+1),degrees(k)))
        return out
    }

    component Reading: Column {
        required property string caption
        required property string reading
        required property int level
        Layout.fillWidth: true
        Layout.preferredWidth: 1
        Layout.alignment: Qt.AlignTop
        leftPadding: 12
        rightPadding: 12
        topPadding: 9
        bottomPadding: 9
        spacing: 2
        Label {
            width: parent.width - parent.leftPadding - parent.rightPadding
            text: caption
            font.bold: true
            color: palette.text
            wrapMode: Text.Wrap
        }
        Label {
            width: parent.width - parent.leftPadding - parent.rightPadding
            text: reading
            font.bold: true
            font.pixelSize: 19 + result.app.textGrowth
            color: level > 0 ? result.tone(level) : palette.text
            wrapMode: Text.Wrap
        }
    }

    component AttributeRow: Rectangle {
        id: row
        required property var cells
        required property int level
        property bool heading: false
        property bool alternate: false
        width: parent.width
        implicitHeight: line.implicitHeight + 12
        color: level > 0 ? Qt.alpha(result.tone(level),0.10)
             : heading || alternate ? result.app.surface : "transparent"
        RowLayout {
            id: line
            anchors.verticalCenter: parent.verticalCenter
            x: 10
            width: parent.width - 20
            spacing: 8
            Kirigami.Icon {
                Layout.preferredWidth: 16
                Layout.preferredHeight: 16
                opacity: row.heading ? 0 : 1
                source: row.level === 2 ? "dialog-error" : row.level === 1 ? "dialog-warning" : "dialog-ok"
                isMask: true
                color: result.tone(row.level)
                Accessible.name: row.level === 2 ? qsTr("Critical") : row.level === 1 ? qsTr("Warning") : ""
            }
            Repeater {
                model: row.cells
                Label {
                    required property int index
                    required property string modelData
                    visible: !result.narrow || index < 2 || index === row.cells.length-1
                    Layout.fillWidth: index === 1
                    Layout.preferredWidth: index === 0 ? 42 : index === 1 ? 1 : index === row.cells.length-1 ? (result.narrow ? 94 : 146) : 86
                    Layout.minimumWidth: 0
                    text: index === 1 || row.heading ? modelData : result.app.ltr(modelData)
                    textFormat: Text.PlainText
                    font.bold: row.heading || row.level > 0
                    color: row.level > 0 ? result.tone(row.level) : palette.text
                    horizontalAlignment: index < 2 ? Text.AlignLeft : Text.AlignRight
                    wrapMode: Text.Wrap
                }
            }
        }
    }
    contentItem: PaneScroll {
        id: scroll
        objectName: "healthScroll"
        contentHeight: reportLayout.implicitHeight + 10
        ColumnLayout {
            id: reportLayout
            width: scroll.width - 40
            x: result.app.rtl ? 28 : 12
            spacing: 12
            RowLayout {
                spacing: 12
                DiskIcon {
                    objectName: "reportIcon"
                    inDialog: true
                    drive: result.d
                    Layout.preferredWidth: 44
                    Layout.preferredHeight: 44
                }
                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: 2
                    Label {
                        text: result.app.ltr(result.app.title(result.d))
                        textFormat: Text.PlainText
                        Layout.fillWidth: true
                        wrapMode: Text.Wrap
                        font.pixelSize: 19 + result.app.textGrowth
                        font.bold: true
                    }
                    Label { text: result.app.ltr(result.app.subtitle(result.d)); opacity: 0.75 }
                }
            }
            GridLayout {
                Layout.fillWidth: true
                columns: result.narrow ? 1 : (result.tolerance ? 3 : 2)
                columnSpacing: 12
                rowSpacing: 8
                Reading {
                    caption: qsTr("Health:")
                    reading: result.view.displayStatus
                    level: result.view.hasSmartData ? result.view.severity : -1
                }
                Reading {
                    caption: qsTr("Temperature:")
                    reading: result.view.hasSmartData && result.degrees(result.d.temperature) || qsTr("Unknown")
                    level: reading === qsTr("Unknown") ? -1 : result.view.heat
                }
                Reading {
                    visible: !!result.tolerance
                    caption: qsTr("Tolerance:")
                    reading: result.tolerance
                    level: result.d.wearLevel || 0
                }
            }
            Label {
                Layout.fillWidth: true
                visible: !!text
                text: result.explanations.join("\n")
                textFormat: Text.PlainText
                wrapMode: Text.Wrap
                lineHeight: 1.18
            }
            GridLayout {
                Layout.fillWidth: true
                columns: result.narrow ? 1 : 2
                columnSpacing: 20
                rowSpacing: 5
                Repeater {
                    model: [
                        [qsTr("Firmware:"), result.d.revision],
                        [qsTr("Power-on hours:"), result.view.hasSmartData && result.d.hours != null ? result.number(result.d.hours) : ""],
                        [qsTr("Serial number:"), result.d.serial],
                        [qsTr("Power cycles:"), (result.stats.power_cycles ?? result.d.cycles) != null ? result.number(result.stats.power_cycles ?? result.d.cycles) : ""],
                        [qsTr("WWN:"), result.d.wwn],
                        [qsTr("Interface:"), result.driveView.interfaceFor(result.d)],
                        [qsTr("Host reads:"), result.stats.total_data_read != null ? result.app.size(Number(result.stats.total_data_read)) : ""],
                        [qsTr("Host writes:"), result.stats.total_data_written != null ? result.app.size(Number(result.stats.total_data_written)) : ""],
                        [qsTr("Bad sectors:"), result.badSectorCount, result.badSectorLevel]
                    ]
                    RowLayout {
                        required property var modelData
                        visible: !!modelData[1]
                        Layout.fillWidth: true
                        Layout.preferredWidth: 1
                        spacing: 10
                        Label { Layout.preferredWidth: 124; text: modelData[0]; opacity: 0.72; wrapMode: Text.Wrap }
                        Label {
                            readonly property int level: modelData[2] || 0
                            objectName: modelData.length === 3 ? "badSectorValue" : ""
                            font.bold: level > 0
                            color: level > 0 ? result.tone(level) : palette.text
                            Layout.fillWidth: true
                            Layout.minimumWidth: 0
                            text: result.app.ltr(modelData[1])
                            textFormat: Text.PlainText
                            wrapMode: Text.Wrap
                        }
                    }
                }
            }
            GridLayout {
                visible: !!result.d.smartEnabled && !!(result.d.ata || result.d.nvme)
                columns: result.narrow ? 2 : 3
                Layout.fillWidth: true
                Layout.topMargin: 5
                Layout.bottomMargin: 5
                columnSpacing: 10
                rowSpacing: 6
                ColumnLayout {
                    Layout.columnSpan: result.narrow ? 2 : 1
                    Layout.fillWidth: true
                    spacing: 3
                    Label {
                        Layout.fillWidth: true
                        text: qsTr("SMART self-test:")
                        wrapMode: Text.Wrap
                        font.bold: true
                        font.pixelSize: 16 + result.app.textGrowth
                    }
                    Label {
                        Layout.fillWidth: true
                        Layout.minimumWidth: 0
                        text: result.lastTest
                        textFormat: Text.PlainText
                        opacity: 0.8
                        wrapMode: Text.Wrap
                    }
                }
                DriveComboBox {
                    id: testType
                    objectName: "selfTestType"
                    Accessible.name: qsTr("Self-test type")
                    visible: !result.testing
                    enabled: !result.app.busyFor(result.drive)
                    model: [qsTr("Short"), qsTr("Extended")]
                    Layout.fillWidth: result.narrow
                    Layout.minimumWidth: 0
                    Layout.preferredWidth: 142
                }
                Button {
                    objectName: "selfTestButton"
                    Layout.alignment: Qt.AlignRight
                    text: result.testing ? qsTr("Stop Test") : qsTr("Start Test")
                    icon.name: result.testing ? "media-playback-stop" : "media-playback-start"
                    enabled: !result.app.busyFor(result.drive)
                    onClicked: result.requestTest()
                }
            }
            Label { text: qsTr("SMART attributes:"); font.bold: true; font.pixelSize: 16 + result.app.textGrowth }
            Label {
                visible: !result.rows.length
                Layout.fillWidth: true
                wrapMode: Text.Wrap
                text: !result.d.smartEnabled ? qsTr("SMART is disabled") : qsTr("No SMART attributes available")
            }
            Column {
                visible: result.rows.length > 0
                Layout.fillWidth: true
                AttributeRow {
                    heading: true
                    level: -1
                    cells: result.d.nvme ? [qsTr("ID"), qsTr("Attribute"), qsTr("Value")]
                        : [qsTr("ID"), qsTr("Attribute"), qsTr("Current"), qsTr("Worst"), qsTr("Threshold"), qsTr("Value")]
                }
                Repeater {
                    model: result.rows
                    AttributeRow {
                        required property var modelData
                        required property int index
                        cells: modelData.cells
                        level: modelData.level
                        alternate: index % 2 === 1
                    }
                }
            }
        }
    }
}
