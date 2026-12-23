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
    readonly property var v: app.vol
    readonly property bool hasMedia: !!d.size
    function compactSize(bytes) {
        const locale = Qt.locale()
        return app.size(bytes).replace(locale.decimalPoint + locale.zeroDigit, "").replace(/\s+(?=\S+$)/, "")
    }
    function hasUsage(part) {
        return !!part.mount && !!part.filesystem && !part.free && !part.container
            && part.fsTotal > 0 && part.fsUsed != null && part.available != null
    }
    function linkMode(link) {
        const speed = link.generation ? "Gen " + link.generation
                    : link.rate ? qsTr("%1 GT/s").arg(link.rate) : ""
        return [speed, link.lanes ? "x" + link.lanes : ""].filter(Boolean).join(" ")
    }
    readonly property string interfaceText: {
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
    readonly property string table: d.table === "gpt" ? qsTr("GUID Partition Table (GPT)") : d.table === "dos" ? qsTr("Master Boot Record (MBR)") : d.table || ""
    readonly property bool hasSmartData: !!(d.smart && d.smartEnabled && d.updated)
    readonly property bool hasLife: hasSmartData && Number.isInteger(d.lifeRemaining)
                                    && d.lifeRemaining >= 0 && d.lifeRemaining <= 100
    readonly property int heat: hasSmartData ? (d.temperatureLevel || 0) : 0
    readonly property int health: hasSmartData ? (d.healthLevel || 0) : 0
    readonly property string temperatureText: {
        if (!hasSmartData) return ""
        if (!(d.temperature > 0 && d.temperature < 65535))
            return heat ? qsTr("Drive reports a temperature warning") : ""
        const degrees = Math.round(d.temperature - 273.15)
        if (heat === 2) return degrees >= d.criticalC ? qsTr("%1 °C (critical)").arg(degrees)
                                                     : qsTr("%1 °C (drive temperature alert)").arg(degrees)
        if (heat === 1) return qsTr("%1 °C (high)").arg(degrees)
        return qsTr("%1 °C").arg(degrees)
    }
    readonly property int severity: Math.max(health, heat)
    readonly property string status: !hasSmartData ? qsTr("Unknown")
                                      : severity === 2 ? qsTr("Critical")
                                      : severity === 1 ? qsTr("Warning") : qsTr("Healthy")
    readonly property bool healthy: hasSmartData && severity === 0
    readonly property string displayStatus: healthy
        ? "<font color=\"" + Kirigami.Theme.positiveTextColor + "\">" + status + "</font>" : status
    readonly property string assessment: assessmentText(status)
    readonly property string displayAssessment: assessmentText(displayStatus)
    function assessmentText(state) {
        if (!d.smart) return ""
        if (!d.smartEnabled) return qsTr("SMART is disabled")
        if (!d.updated) return qsTr("No SMART data")
        return state
    }
    readonly property string selectedDrive: d.id || ""
    onSelectedDriveChanged: if (map) map.contentX = 0
    readonly property var primary: v.filesystem ? (v.mount ? ["unmount","media-playback-stop",qsTr("Unmount")] : ["mount","media-playback-start",qsTr("Mount")])
        : v.swap ? (v.active ? ["stopSwap","media-playback-stop",qsTr("Deactivate Swap")] : ["startSwap","media-playback-start",qsTr("Activate Swap")])
        : v.encrypted ? (v.unlocked ? ["lock","object-locked",qsTr("Lock")] : ["unlock","object-unlocked",qsTr("Unlock")])
        : v.free ? ["create","list-add",qsTr("Create Partition")] : []
    // Preserve the theme's selected text when it contrasts with the accent.
    // Bright accents such as Breeze blue need a darker foreground for small text.
    function luminance(color) {
        function linear(c) {
            return c <= 0.04045 ? c / 12.92 : Math.pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(color.r) + 0.7152 * linear(color.g) + 0.0722 * linear(color.b)
    }
    readonly property color accent: app.palette.highlight
    readonly property color accentText: {
        const a = luminance(accent) + 0.05
        const t = luminance(app.palette.highlightedText) + 0.05
        if (Math.max(a, t) / Math.min(a, t) >= 4.5) return app.palette.highlightedText
        return a > 0.229 ? "black" : "white"
    }

    spacing: 16
    Facts {
        Layout.fillWidth: true
        onActionRequested: view.app.ask("smart", "", true)
        rows: [
            [qsTr("Image file:"),view.d.file],
            [qsTr("Serial number:"),view.d.serial],
            [qsTr("Firmware revision:"),view.d.revision],
            [qsTr("World Wide Name:"),view.d.wwn],
            [qsTr("Capacity:"),view.hasMedia ? view.app.size(view.d.size) + " (" + Number(view.d.size).toLocaleString(Qt.locale(),"f",0) + qsTr(" bytes)") : ""],
            [qsTr("Partitioning:"),view.table],
            [qsTr("Interface:"),view.interfaceText],
            [qsTr("Health:"),view.displayAssessment,view.severity,"",view.severity ? qsTr("Check Drive Health") : "",view.healthy],
            [qsTr("Temperature:"),view.temperatureText,view.heat,
                view.d.warningC && view.d.criticalC ? qsTr("High at %1 °C, critical at %2 °C").arg(view.d.warningC).arg(view.d.criticalC) : ""]
        ]
    }
    Rectangle { Layout.fillWidth: true; height: 1; color: view.app.line }
    Label { text: qsTr("Volumes:"); font.bold: true; font.pixelSize: 17 }
    Kirigami.PlaceholderMessage {
        visible: !view.hasMedia
        Layout.fillWidth: true
        Layout.topMargin: 30
        icon.name: "media-optical"
        text: qsTr("No media")
        explanation: qsTr("Insert a disc to view its contents.")
    }
    ColumnLayout {
        visible: view.hasMedia && !!view.v.key
        Layout.fillWidth: true
        spacing: 8
        Flickable {
            id: map
            objectName: "volumeMap"
            Layout.fillWidth: true
            Layout.preferredHeight: 119
            readonly property int minimumSegment: view.app.volumes.some(part => view.hasUsage(part)) ? 126 : 102
            readonly property int cornerRadius: 6
            readonly property int frameWidth: 2
            contentWidth: Math.max(width, view.app.volumes.length * minimumSegment + 2 * frameWidth)
            // Round shared boundaries so reserved disk sectors and rounding never leave gaps.
            readonly property var segmentWidths: {
                const parts = view.app.volumes
                const total = parts.reduce((sum, part) => sum + part.size, 0)
                const extra = strip.width - parts.length * minimumSegment
                let used = 0
                let previous = 0
                return parts.map((part, i) => {
                    used += part.size
                    const fraction = total ? used / total : (i + 1) / parts.length
                    const end = i === parts.length - 1 ? strip.width
                        : (i + 1) * minimumSegment + Math.round(extra * fraction)
                    const size = end - previous
                    previous = end
                    return size
                })
            }
            contentHeight: height
            boundsBehavior: Flickable.StopAtBounds
            flickableDirection: Flickable.HorizontalFlick
            clip: true
            ScrollBar.horizontal: ScrollBar {}
            Kirigami.WheelHandler {
                target: map
                blockTargetWheel: true
                scrollFlickableTarget: true
                filterMouseEvents: false
                onWheel: event => {
                    // Hand vertical gestures back to the surrounding Kirigami handler.
                    const wheel = view.outerWheel
                    const delta = event.angleDelta.y ? event.angleDelta.y / 120 * wheel.verticalStepSize : event.pixelDelta.y
                    if (!delta || event.angleDelta.x || event.pixelDelta.x) return
                    event.accepted = delta > 0 ? wheel.scrollUp(delta) : wheel.scrollDown(-delta)
                }
            }
            Rectangle {
                id: frame
                objectName: "volumeFrame"
                width: map.contentWidth
                height: 108
                radius: map.cornerRadius + map.frameWidth
                color: Qt.tint(view.app.palette.window, Qt.alpha(view.app.palette.text, 0.36))
            }
            Row {
                id: strip
                anchors.fill: frame
                anchors.margins: map.frameWidth
                Repeater {
                    model: view.app.volumes
                    delegate: AbstractButton {
                        id: tile
                        objectName: "tile" + index
                        required property var modelData
                        required property int index
                        readonly property bool selected: view.v.key === modelData.key
                        readonly property bool hasUsage: view.hasUsage(modelData)
                        readonly property string capacity: hasUsage ? view.app.ltr(view.compactSize(modelData.fsUsed) + "/" + view.compactSize(modelData.fsTotal)) : view.app.size(modelData.size)
                        readonly property string freeText: hasUsage ? qsTr("(%1 free)").arg(view.app.ltr(view.compactSize(modelData.available))) : ""
                        readonly property color ink: selected ? view.accentText : Kirigami.Theme.textColor
                        readonly property string name: modelData.free ? qsTr("Free space") : modelData.label || modelData.name || (modelData.number ? qsTr("Partition %1").arg(modelData.number) : qsTr("Volume"))
                        readonly property bool first: index === 0
                        readonly property bool last: index === view.app.volumes.length - 1
                        width: map.segmentWidths[index] ?? map.minimumSegment
                        height: strip.height
                        focusPolicy: Qt.StrongFocus
                        Accessible.name: name + " " + capacity + " " + freeText + " " + view.app.format(modelData)
                        Accessible.selected: selected
                        onClicked: view.app.volumeKey = modelData.key
                        onActiveFocusChanged: {
                            if (!activeFocus) return
                            if (x < map.contentX) map.contentX = x
                            else if (x + width + 2 * map.frameWidth > map.contentX + map.width)
                                map.contentX = x + width + 2 * map.frameWidth - map.width
                        }
                        background: Rectangle {
                            Kirigami.Theme.inherit: false
                            Kirigami.Theme.colorSet: Kirigami.Theme.View
                            topLeftRadius: (view.app.rtl ? tile.last : tile.first) ? map.cornerRadius : 0
                            topRightRadius: (view.app.rtl ? tile.first : tile.last) ? map.cornerRadius : 0
                            bottomLeftRadius: topLeftRadius
                            bottomRightRadius: topRightRadius
                            color: tile.selected ? view.accent : Kirigami.Theme.backgroundColor
                            border.width: tile.visualFocus ? 2 : tile.hovered ? 1 : 0
                            border.color: Qt.alpha(tile.ink, tile.visualFocus ? 0.85 : 0.45)
                            Rectangle {
                                visible: !tile.first
                                anchors.left: parent.left
                                width: 1
                                height: parent.height
                                color: Qt.alpha(view.app.palette.text, 0.23)
                            }
                        }
                        contentItem: ColumnLayout {
                            spacing: 3
                            Item { Layout.fillHeight: true }
                            Label {
                                Layout.fillWidth: true; Layout.leftMargin: 6; Layout.rightMargin: 6
                                text: tile.name; color: tile.ink; font.bold: true; textFormat: Text.PlainText; elide: Text.ElideRight
                                horizontalAlignment: Text.AlignHCenter
                            }
                            Rectangle {
                                id: usage
                                objectName: "partitionUsage" + tile.index
                                visible: tile.hasUsage
                                Layout.alignment: Qt.AlignHCenter
                                Layout.preferredWidth: Math.min(228, tile.width - 24)
                                Layout.preferredHeight: 11
                                color: "#e5e5e5"
                                border.width: 1
                                border.color: "#aeaeae"
                                Rectangle {
                                    objectName: "partitionUsed" + tile.index
                                    anchors.left: parent.left
                                    anchors.leftMargin: 1
                                    anchors.verticalCenter: parent.verticalCenter
                                    height: parent.height - 2
                                    width: tile.hasUsage ? Math.round((parent.width - 2) * tile.modelData.fsUsed / tile.modelData.fsTotal) : 0
                                    color: "#0078cc"
                                }
                            }
                            Label {
                                id: sizeLabel
                                objectName: "partitionSize" + tile.index
                                Layout.fillWidth: true
                                Layout.minimumWidth: 0
                                Layout.leftMargin: 5
                                Layout.rightMargin: 5
                                horizontalAlignment: Text.AlignHCenter
                                textFormat: Text.PlainText
                                font.pixelSize: tile.hasUsage ? 12 : Qt.application.font.pixelSize
                                wrapMode: Text.WordWrap
                                color: tile.ink
                                text: tile.hasUsage ? tile.capacity + (width < captionMetrics.advanceWidth ? "\n" : " ") + tile.freeText : tile.capacity
                                TextMetrics {
                                    id: captionMetrics
                                    font: sizeLabel.font
                                    text: tile.capacity + " " + tile.freeText
                                }
                            }
                            RowLayout {
                                Layout.alignment: Qt.AlignHCenter
                                Kirigami.Icon {
                                    visible: !!(tile.modelData.mount || tile.modelData.active || tile.modelData.encrypted)
                                    isMask: true
                                    color: tile.ink
                                    source: tile.modelData.encrypted ? (tile.modelData.unlocked ? "object-unlocked" : "object-locked") : "media-playback-start"
                                    Layout.preferredWidth: 14; Layout.preferredHeight: 14
                                }
                                Label { text: tile.modelData.free ? "" : view.app.format(tile.modelData); font.pixelSize: 12; color: tile.ink; opacity: tile.selected ? 1 : 0.78 }
                            }
                            Item { Layout.fillHeight: true }
                        }
                        ToolTip.visible: hovered
                        ToolTip.delay: 600
                        ToolTip.text: modelData.dev || name
                    }
                }
            }
        }
        RowLayout {
            enabled: !view.app.working
            spacing: 6
            ActionButton {
                objectName: "primaryVolumeAction"
                visible: !!view.primary.length
                symbol: view.primary[1] || "list-add"; hint: view.primary[2] || ""
                enabled: !(view.v.system && view.v.mount) && !(view.v.free && view.d.ro)
                    && !(view.primary[0] === "mount" && view.app.pending === "scan")
                onClicked: view.app.ask(view.primary[0], hint)
            }
            ActionButton {
                objectName: "deleteVolumeAction"
                visible: !!view.v.number
                symbol: "user-trash-symbolic"; hint: qsTr("Delete Partition")
                enabled: !view.v.busy && !view.v.ro && !view.v.container
                onClicked: view.app.ask("delete",hint)
            }
            ActionButton {
                visible: !view.v.free
                hint: qsTr("Volume options"); symbol: "configure"
                onClicked: volumeMenu.popup()
                Operations { id: volumeMenu; objectName: "volumeMenu"; app: view.app; whole: false }
            }
            Item { Layout.fillWidth: true }
            Label {
                Layout.fillWidth: true
                horizontalAlignment: Text.AlignRight; elide: Text.ElideMiddle; opacity: 0.77
                text: view.v.free ? qsTr("Unallocated") : view.v.mount ? qsTr("Mounted") : view.v.filesystem ? qsTr("Not mounted")
                    : view.v.swap ? (view.v.active ? qsTr("Active") : qsTr("Inactive")) : view.v.encrypted ? (view.v.unlocked ? qsTr("Unlocked") : qsTr("Locked")) : ""
            }
            ActionButton {
                visible: !!view.v.mount; symbol: "folder-open"; hint: qsTr("Open Mount Folder")
                onClicked: Qt.openUrlExternally("file://" + view.v.mount.split("/").map(encodeURIComponent).join("/"))
            }
        }
        Facts {
            objectName: "volumeFacts"
            Layout.fillWidth: true
            Layout.topMargin: 6
            rows: [
                [qsTr("Size:"),view.v.available != null
                    ? qsTr("%1 (%2 available)").arg(view.app.size(view.v.size)).arg(view.app.size(view.v.available))
                    : view.app.size(view.v.size)],
                [qsTr("Device:"),view.v.display || view.v.dev],
                [qsTr("UUID:"),view.v.uuid],
                [qsTr("Partition type:"),view.v.free || view.v.container || !view.v.size ? "" : view.app.format(view.v)],
                [qsTr("Mounted at:"),(view.v.mounts || []).join(", ")],
                [qsTr("Access:"),view.v.ro ? qsTr("Read-only") : ""]
            ]
        }
    }
}
