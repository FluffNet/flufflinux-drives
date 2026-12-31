import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

ColumnLayout {
    id: view
    objectName: "driveView"
    required property var app
    required property var outerWheel
    readonly property var d: app.disk
    readonly property bool applying: app.applyingDisk && app.jobDriveId === d.id
    readonly property bool loadingPreview: applying && app.imagePreview === null
    readonly property bool previewing: applying && !!app.imagePreview?.length
    readonly property var shownParts: previewing ? app.imagePreview : app.volumes
    readonly property var v: applying ? ({}) : app.vol
    readonly property var fs: v.cleartext || v
    readonly property var mountPaths: fs.mounts?.length ? fs.mounts : fs.mount ? [fs.mount] : []
    function mountLink(path) {
        const parts = path.split("/")
        // Keep separators in filesystem order, even between two RTL names and a number.
        return {
            text: parts.map(name => name && "\u2068" + name + "\u2069").join("/"),
            path: path,
            url: "file://" + parts.map(encodeURIComponent).join("/")
        }
    }
    readonly property bool hasMedia: app.hasMedia(d)
    readonly property bool hasPartitions: !!d.size && (applying || shownParts.length > 0)
    function hasUsage(part) {
        return !!part.mount && !!part.filesystem && !part.free && !part.container
            && part.fsTotal > 0 && part.fsUsed != null && part.available != null
    }
    function linkMode(link) {
        const speed = link.generation ? "Gen " + link.generation
                    : link.rate ? qsTr("%1 GT/s").arg(link.rate) : ""
        return [speed, link.lanes ? "x" + link.lanes : ""].filter(Boolean).join(" ")
    }
    readonly property string interfaceText: interfaceFor(d)
    function interfaceFor(d) {
        const link = d.pcie
        if (link) {
            const current = ("PCIe " + linkMode(link)).trim()
            const max = link.maximum
            if (max && ((link.rate && max.rate > link.rate) || (link.lanes && max.lanes > link.lanes)))
                return qsTr("%1 (supports %2)").arg(current).arg(linkMode(max))
            return current
        }
        const bus = d.bus || (d.nvme ? "nvme" : "")
        if (bus === "nvme") return "NVMe"
        if (!["sata", "usb", "sas", "scsi", "ide"].includes(bus)) return ""
        const mbps = d.linkMbps
        const speed = mbps >= 1000 ? qsTr("%1 Gb/s").arg(mbps / 1000)
                    : mbps > 0 ? qsTr("%1 Mb/s").arg(mbps) : ""
        return [bus.toUpperCase(), speed].filter(Boolean).join(" ")
    }
    readonly property string table: d.table === "gpt" ? app.localizedPhrase(qsTr("GUID Partition Table (GPT)"))
        : d.table === "dos" ? app.localizedPhrase(qsTr("Master Boot Record (MBR)")) : d.table || ""
    readonly property string capacity: {
        if (!d.size) return ""
        const size = app.size(d.size)
        const bytes = Number(d.size).toLocaleString(Qt.locale(), "f", 0)
        const quantity = value => app.rtl ? app.ltr(value) : value
        return app.localizedPhrase(quantity(size) + " (" + quantity(bytes) + qsTr(" bytes)"))
    }
    // The health window can be showing a different drive from the sidebar.
    function healthFor(drive) {
        const hasSmartData = !!(drive.smart && drive.smartEnabled && drive.updated)
        const hasLife = hasSmartData && Number.isInteger(drive.lifeRemaining)
            && drive.lifeRemaining >= 0 && drive.lifeRemaining <= 100
        const heat = hasSmartData ? (drive.temperatureLevel || 0) : 0
        const health = hasSmartData ? (drive.healthLevel || 0) : 0
        const severity = Math.max(health, heat)
        const status = !hasSmartData ? qsTr("Unknown") : severity === 2 ? qsTr("Critical")
                     : severity === 1 ? qsTr("Warning") : qsTr("Healthy")
        const healthy = hasSmartData && severity === 0
        const displayStatus = healthy
            ? "<font color=\"" + app.ink.positive + "\">" + status + "</font>" : status
        return {hasSmartData, hasLife, heat, health, severity, status, healthy, displayStatus}
    }
    readonly property var readings: healthFor(d)
    readonly property string temperatureText: {
        if (!readings.hasSmartData) return ""
        const heat = readings.heat
        if (!(d.temperature > 0 && d.temperature < 65535))
            return heat ? qsTr("Drive reports a temperature warning") : ""
        const degrees = Math.round(d.temperature - 273.15)
        if (heat === 2) return degrees >= d.criticalC ? qsTr("%1 °C (critical)").arg(degrees)
                                                     : qsTr("%1 °C (drive temperature alert)").arg(degrees)
        if (heat === 1) return qsTr("%1 °C (high)").arg(degrees)
        return qsTr("%1 °C").arg(degrees)
    }
    readonly property string displayStatus: readings.displayStatus
    readonly property string assessment: assessmentText(readings.status)
    readonly property string displayAssessment: assessmentText(displayStatus)
    function assessmentText(state) {
        if (!d.smart) return ""
        if (!d.smartEnabled) return qsTr("SMART is disabled")
        if (!d.updated) return qsTr("No SMART data")
        return state
    }
    readonly property string selectedDrive: d.id || ""
    onSelectedDriveChanged: if (map) {
        map.expandedKey = ""
        Qt.callLater(map.revealCurrent)
    }
    readonly property var primary: (fs.filesystem || (v.encrypted && !v.unlocked)) ? (fs.mount ? ["unmount","media-playback-stop",qsTr("Unmount")] : ["mount","media-playback-start",qsTr("Mount")])
        : fs.swap ? (fs.active ? ["stopSwap","media-playback-stop",qsTr("Deactivate Swap")] : ["startSwap","media-playback-start",qsTr("Activate Swap")])
        : v.free ? ["create","list-add",qsTr("Create Partition")] : []
    readonly property color accent: app.palette.highlight
    spacing: 9
    Component {
        id: healthAction
        Button {
            objectName: "healthShortcut"
            icon.name: "help-about-symbolic"
            text: qsTr("Check Drive Health")
            display: driveFacts.width - driveFacts.labelWidth < 335 ? AbstractButton.IconOnly : AbstractButton.TextBesideIcon
            Accessible.name: text
            ToolTip.text: text
            ToolTip.visible: display === AbstractButton.IconOnly && (hovered || visualFocus)
            onClicked: view.app.ask("smart", "", true)
        }
    }
    Facts {
        id: driveFacts
        bodyPixels: view.app.bodyPixels
        ink: view.app.ink
        Layout.fillWidth: true
        rows: [
            [qsTr("Image file:"),view.d.archive || view.d.file],
            [qsTr("Serial number:"),view.d.serial],
            [qsTr("Firmware revision:"),view.d.revision],
            [qsTr("Capacity:"),view.capacity],
            [qsTr("Partitioning:"),view.table],
            [qsTr("Interface:"),view.interfaceText],
            [qsTr("Health:"),view.displayAssessment,view.readings.severity,"",view.readings.severity ? healthAction : null,view.readings.healthy],
            [qsTr("Temperature:"),view.temperatureText,view.readings.heat,
                view.d.warningC && view.d.criticalC ? qsTr("High at %1 °C, critical at %2 °C").arg(view.d.warningC).arg(view.d.criticalC) : ""]
        ]
    }
    Rectangle { objectName: "driveSeparator"; Layout.fillWidth: true; Layout.preferredHeight: 1; color: view.app.line }
    Label {
        objectName: "driveOverview"
        visible: view.hasPartitions
        text: qsTr("Drive overview:")
        font.bold: true
        font.pixelSize: 17 + view.app.textGrowth
    }
    Item {
        visible: !view.hasMedia
        Layout.fillWidth: true
        Layout.fillHeight: true
        implicitHeight: emptyMessage.implicitHeight
        Kirigami.PlaceholderMessage {
            id: emptyMessage
            objectName: "noMediaMessage"
            anchors.centerIn: parent
            width: parent.width
            icon.name: "media-optical"
            text: qsTr("No media")
            explanation: qsTr("Insert a disc to view its contents.")
        }
    }
    ColumnLayout {
        visible: view.hasPartitions
        Layout.fillWidth: true
        spacing: 8
        Item {
            objectName: "previewLoading"
            visible: view.loadingPreview
            Layout.fillWidth: true
            Layout.preferredHeight: 119
            Loader {
                anchors.centerIn: parent
                width: 28
                height: width
                active: view.loadingPreview
                sourceComponent: view.app.busySpinner
                Accessible.name: qsTr("Reading image layout")
            }
        }
        PartitionMap {
            id: map
            visible: !view.loadingPreview
            app: view.app
            outerWheel: view.outerWheel
            shownParts: view.shownParts
            v: view.v
            applying: view.applying
        }
        RowLayout {
            objectName: "partitionActions"
            visible: !!view.v.key
            Layout.fillWidth: true
            enabled: !view.app.working
            spacing: 6
            ActionButton {
                objectName: "deleteVolumeAction"
                // A whole device has no partition entry to delete. Always
                // route its trash action through the full drive confirmation.
                readonly property bool formatDrive: !!view.d.id && view.v.id === view.d.id
                    && !view.v.number && !view.v.free && !view.v.container
                    && (view.v.filesystem || view.app.unknownWholeDrive(view.v))
                    && !view.d.table && !view.d.optical && !view.d.file && !view.d.ro
                    && !view.d.system && !view.v.system && !view.v.ro && !view.v.held && !view.d.held
                    && !!view.d.size && view.d.volumes?.length === 1
                    && (!view.d.backing || view.d.backing === "/")
                visible: !!view.v.number || formatDrive
                iconColor: view.app.deleteIconColor
                symbol: view.app.deleteIcon
                hint: formatDrive ? qsTr("Format Drive") : qsTr("Delete Partition")
                enabled: formatDrive || view.app.canDeletePartition(view.d, view.v)
                onClicked: view.app.ask(formatDrive ? "initialize" : "delete", hint, formatDrive)
            }
            ActionButton {
                visible: !view.v.free && !view.app.unknownVolume(view.v)
                objectName: "partitionOptionsButton"
                hint: qsTr("Partition options"); symbol: "configure"
                onClicked: volumeMenu.popup()
                Operations { id: volumeMenu; objectName: "volumeMenu"; app: view.app; whole: false }
            }
            ActionButton {
                objectName: "primaryVolumeAction"
                visible: !!view.primary.length && !view.app.unknownVolume(view.v)
                symbol: view.primary[1] || "list-add"; hint: view.primary[2] || ""
                enabled: !(view.fs.system && view.fs.mount) && !(view.v.free && view.d.ro)
                    && !(view.v.encrypted && (view.v.system || view.fs.system))
                onClicked: view.app.ask(view.primary[0], hint)
            }
            Item { Layout.fillWidth: true }
        }
        RowLayout {
            id: usage
            objectName: "partitionUsage"
            visible: view.hasUsage(view.fs)
            // Account for bytes outside the filesystem's data area in the
            // partition view. A pooled filesystem can span multiple devices.
            readonly property real total: visible ? Math.max(view.v.size || 0, view.fs.fsTotal) : 0
            readonly property real used: visible ? total - view.fs.fsTotal + view.fs.fsUsed : 0
            Layout.fillWidth: true
            Layout.topMargin: 6
            spacing: 14
            Label {
                Layout.preferredWidth: volumeFacts.labelWidth
                font.pixelSize: view.app.bodyPixels
                Layout.alignment: Qt.AlignTop
                text: qsTr("Size:")
                horizontalAlignment: Text.AlignRight
                opacity: 0.72
            }
            ColumnLayout {
                Layout.fillWidth: true
                spacing: 2
                RowLayout {
                    Layout.fillWidth: true
                    Layout.maximumWidth: Math.round(usageCaption.contentWidth) + 5 + spacing + Math.ceil(usedPercent.implicitWidth)
                    Layout.alignment: Qt.AlignLeft
                    spacing: 8
                    DriveProgressBar {
                        id: usageBar
                        objectName: "usageTrack"
                        Layout.fillWidth: true
                        Layout.minimumWidth: 0
                        Layout.maximumWidth: Math.round(usageCaption.contentWidth) + 5
                        Layout.alignment: Qt.AlignLeft
                        Layout.preferredHeight: usageCaption.implicitHeight
                        palette.highlight: view.accent
                        value: usage.total > 0 ? usage.used / usage.total : 0
                        Accessible.name: qsTr("Used space")
                        Accessible.description: usageCaption.text
                    }
                    Label {
                        id: usedPercent
                        font.pixelSize: view.app.bodyPixels
                        objectName: "usedPercent"
                        text: view.app.ltr(qsTr("%1%").arg(Math.round(usageBar.position * 100).toLocaleString(Qt.locale(), "f", 0)))
                    }
                }
                Label {
                    id: usageCaption
                    font.pixelSize: view.app.bodyPixels
                    objectName: "usageCaption"
                    Layout.fillWidth: true
                    Layout.minimumWidth: 0
                    // Keep the slash and both quantities in one LTR isolate in RTL locales.
                    text: usage.visible ? qsTr("%1 (%2 free)")
                        .arg(view.app.ltr(view.app.compactSize(usage.used) + " / " + view.app.compactSize(usage.total)))
                        .arg(view.app.ltr(view.app.compactSize(view.fs.available))) : ""
                    textFormat: Text.PlainText
                    wrapMode: Text.WordWrap
                }
            }
        }
        Facts {
            id: volumeFacts
            bodyPixels: view.app.bodyPixels
            ink: view.app.ink
            visible: !!view.v.key && !view.v.free
            objectName: "volumeFacts"
            Layout.fillWidth: true
            Layout.topMargin: usage.visible ? 0 : 6
            onLinkActivated: url => { if (!view.app.working) view.app.openFolder(url) }
            rows: [
                [qsTr("Size:"),usage.visible ? "" : view.app.size(view.v.size)],
                ...view.mountPaths.map((path, index) => [index ? "" : qsTr("Mounted at:"), view.mountLink(path)]),
                [qsTr("Device:"),view.v.display || view.v.dev],
                [qsTr("Partition type:"),view.v.free || view.v.container || !view.v.size
                    || view.app.unknownWholeDrive(view.v) ? "" : view.app.format(view.v)],
                [qsTr("GPT Label:"),view.d.table === "gpt" && view.v.number && !view.v.free
                    ? (view.v.name || "").trim() : ""],
                [qsTr("Encryption:"),view.v.cleartext ? qsTr("%1 (unlocked)").arg(view.app.luksName(view.v)) : ""],
                [qsTr("Access:"),view.fs.ro ? qsTr("Read-only") : ""],
                [qsTr("UUID:"),view.fs.uuid]
            ]
        }
    }
}
