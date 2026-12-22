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
        const connection = [bus.toUpperCase(), speed].filter(Boolean).join(" ")
        return d.rotation > 0 ? connection + ", " + d.rotation + " RPM" : connection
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
    readonly property var issueText: ({
        failure: qsTr("Drive failure predicted"),
        critical: qsTr("Drive reports a critical warning"),
        degraded: qsTr("Drive reliability is degraded"),
        readonly: qsTr("Drive has switched to read-only mode"),
        spare: qsTr("Spare capacity is below the drive's limit"),
        volatile_mem: qsTr("Drive memory backup has failed"),
        pmr_readonly: qsTr("Persistent memory is read-only or unreliable"),
        sectors: qsTr("Drive has bad sectors"),
        attributes: qsTr("SMART attributes are failing"),
        media: qsTr("Drive has recorded media errors"),
        selftest: qsTr("Last drive self-test failed")
    })
    readonly property string assessment: {
        if (!d.smart) return ""
        if (!d.smartEnabled) return qsTr("SMART is disabled")
        if (!d.updated) return qsTr("No SMART data")
        const messages = []
        let wearShown = false
        for (const issue of d.healthIssues || []) {
            if (issue === "wear" || issue === "exhausted") {
                messages.push(issue === "wear" ? qsTr("Drive endurance is low (%1% remaining)").arg(d.lifeRemaining)
                                               : qsTr("Drive has reached its rated endurance (0% remaining)"))
                wearShown = true
            } else {
                messages.push(issueText[issue] || issueText.critical)
            }
        }
        if (!messages.length && heat) messages.push(qsTr("Drive needs attention"))
        if (messages.length) {
            if (hasLife && !wearShown)
                messages[0] = qsTr("%1 (%2% endurance remaining)").arg(messages[0]).arg(d.lifeRemaining)
            return messages.join("\n")
        }
        if (!hasLife) return qsTr("Drive is OK")
        return qsTr("Drive is healthy (%1%)").arg(d.lifeRemaining)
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

    function partitionType(t) {
        return ({"c12a7328-f81f-11d2-ba4b-00a0c93ec93b":"EFI System",
                 "0fc63daf-8483-4772-8e79-3d69d8477de4":"Linux filesystem",
                 "0657fd6d-a4ab-43c4-84e5-0933c84b4f4f":"Linux swap",
                 "e6d6d379-f507-44c2-a23c-238f2a3df928":"Linux LVM",
                 "ca7d7ccb-63ed-4c53-861c-1742536059cc":"Linux LUKS",
                 "ebd0a0a2-b9e5-4433-87c0-68b6b72699c7":"Microsoft basic data",
                 "4f68bce3-e8cd-4db1-96e7-fbcaf984b709":"Linux root (x86-64)"})[t] || t
    }
    spacing: 16
    Facts {
        Layout.fillWidth: true
        rows: [
            [qsTr("Image file"),view.d.file],
            [qsTr("Serial number"),view.d.serial],
            [qsTr("Firmware revision"),view.d.revision],
            [qsTr("World Wide Name"),view.d.wwn],
            [qsTr("Capacity"),view.hasMedia ? view.app.size(view.d.size) + " (" + Number(view.d.size).toLocaleString(Qt.locale(),"f",0) + qsTr(" bytes)") : ""],
            [qsTr("Partitioning"),view.table],
            [qsTr("Interface"),view.interfaceText],
            [qsTr("Assessment"),view.assessment,view.health],
            [qsTr("Temperature"),view.temperatureText,view.heat,
                view.d.warningC && view.d.criticalC ? qsTr("High at %1 °C, critical at %2 °C").arg(view.d.warningC).arg(view.d.criticalC) : ""]
        ]
    }
    Rectangle { Layout.fillWidth: true; height: 1; color: view.app.line }
    Label { text: qsTr("Volumes"); font.bold: true; font.pixelSize: 17 }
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
            readonly property int minimumSegment: 102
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
                        readonly property color ink: selected ? view.accentText : Kirigami.Theme.textColor
                        readonly property string name: modelData.free ? qsTr("Free space") : modelData.label || modelData.name || (modelData.number ? qsTr("Partition %1").arg(modelData.number) : qsTr("Volume"))
                        readonly property bool first: index === 0
                        readonly property bool last: index === view.app.volumes.length - 1
                        width: map.segmentWidths[index] ?? map.minimumSegment
                        height: strip.height
                        focusPolicy: Qt.StrongFocus
                        Accessible.name: name + " " + view.app.size(modelData.size) + " " + view.app.format(modelData)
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
                            Label {
                                objectName: "partitionSize" + tile.index
                                Layout.alignment: Qt.AlignHCenter
                                color: tile.ink
                                text: view.app.size(tile.modelData.size)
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
            Layout.fillWidth: true
            Layout.topMargin: 6
            rows: [
                [qsTr("Size"),view.v.available != null
                    ? qsTr("%1 (%2 available)").arg(view.app.size(view.v.size)).arg(view.app.size(view.v.available))
                    : view.app.size(view.v.size)],
                [qsTr("Device"),view.v.display || view.v.dev],
                [qsTr("UUID"),view.v.uuid],
                [qsTr("Partition type"),view.partitionType(view.v.partType)],
                [qsTr("Contents"),view.app.format(view.v)],
                [qsTr("Mounted at"),(view.v.mounts || []).join(", ")],
                [qsTr("Access"),view.v.ro ? qsTr("Read-only") : ""]
            ]
        }
    }
}
