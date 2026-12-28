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
    readonly property bool wholeIso: !applying && app.wholeDriveIso(d, v)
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
    function compactSize(bytes) {
        const locale = Qt.locale()
        return app.size(bytes).replace(locale.decimalPoint + locale.zeroDigit, "").replace(/\s+(?=\S+$)/, "")
    }
    function tileSummary(part) {
        if (part.free) return app.size(part.size)
        if (!previewing && app.wholeDriveIso(d, part)) return qsTr("ISO9660 disk image")
        if (!app.partitionLabel(part)) return ""
        return qsTr("%1 %2").arg(app.partitionDescription(part)).arg(app.ltr(compactSize(part.size)))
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
        ? "<font color=\"" + app.ink.positive + "\">" + status + "</font>" : status
    readonly property string assessment: assessmentText(status)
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
    // Preserve the theme's selected text when it contrasts with the accent.
    // Bright accents such as Breeze blue need a darker foreground for small text.
    readonly property color accent: app.palette.highlight
    readonly property color accentText: {
        const a = app.ink.luminance(accent) + 0.05
        const t = app.ink.luminance(app.palette.highlightedText) + 0.05
        if (Math.max(a, t) / Math.min(a, t) >= 4.5) return app.palette.highlightedText
        return a > 0.229 ? "black" : "white"
    }

    spacing: 16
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
        ink: view.app.ink
        Layout.fillWidth: true
        rows: [
            [qsTr("Image file:"),view.d.file],
            [qsTr("Serial number:"),view.d.serial],
            [qsTr("Firmware revision:"),view.d.revision],
            [qsTr("Capacity:"),view.d.size ? view.app.size(view.d.size) + " (" + Number(view.d.size).toLocaleString(Qt.locale(),"f",0) + qsTr(" bytes)") : ""],
            [qsTr("Partitioning:"),view.table],
            [qsTr("Interface:"),view.interfaceText],
            [qsTr("Health:"),view.displayAssessment,view.severity,"",view.severity ? healthAction : null,view.healthy],
            [qsTr("Temperature:"),view.temperatureText,view.heat,
                view.d.warningC && view.d.criticalC ? qsTr("High at %1 °C, critical at %2 °C").arg(view.d.warningC).arg(view.d.criticalC) : ""]
        ]
    }
    Rectangle { objectName: "driveSeparator"; Layout.fillWidth: true; Layout.preferredHeight: 1; color: view.app.line }
    Label {
        objectName: "driveOverview"
        visible: view.hasPartitions
        text: qsTr("Drive overview:")
        font.bold: true
        font.pixelSize: 17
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
        Flickable {
            id: map
            objectName: "volumeMap"
            visible: !view.loadingPreview
            opacity: view.applying ? 0.84 : 1
            Layout.fillWidth: true
            Layout.preferredHeight: frame.height + Math.max(11, partitionScroll.gutter)
            FontMetrics { id: detailMetrics; font.pixelSize: 12 }
            FontMetrics { id: titleMetrics; font.bold: true }
            readonly property int minimumSegment: 102
            readonly property int cornerRadius: 6
            readonly property int frameWidth: 2
            // Reserve enough space for each path and summary before distributing spare width.
            readonly property var minimumWidths: view.shownParts.map(part => {
                const path = part.free ? "" : part.dev || ""
                const textWidth = Math.max(detailMetrics.advanceWidth(path),
                                           detailMetrics.advanceWidth(view.tileSummary(part)))
                return Math.max(minimumSegment, Math.min(160, Math.ceil(textWidth) + 16))
            })
            readonly property int minimumTotal: minimumWidths.reduce((sum, w) => sum + w, 0)
            readonly property bool crowded: minimumTotal + 2 * frameWidth > width
            property string expandedKey: ""
            readonly property string currentKey: view.v.key || ""
            readonly property int expansion: {
                if (!expandedKey || expandedKey !== currentKey) return 0
                const index = view.shownParts.findIndex(part => part.key === expandedKey)
                if (index < 0) return 0
                const target = Math.max(176, titleMetrics.advanceWidth(view.app.partitionTitle(view.v)) + 16,
                                        detailMetrics.advanceWidth(view.v.dev || "") + 16)
                const increase = Math.max(0, Math.ceil(Math.min(target, width / 2)) - minimumWidths[index])
                // When the map already fits, use only the space above neighboring tiles' minima.
                return crowded ? increase : Math.min(increase, width - 2 * frameWidth - minimumTotal)
            }
            contentWidth: Math.max(width, minimumTotal + expansion + 2 * frameWidth)
            onCrowdedChanged: if (!crowded) expandedKey = ""
            onCurrentKeyChanged: {
                if (expandedKey !== currentKey) expandedKey = ""
                Qt.callLater(revealCurrent)
            }
            onWidthChanged: Qt.callLater(revealCurrent)
            onContentWidthChanged: Qt.callLater(revealCurrent)
            function reveal(tile) {
                const left = tile.x
                const right = left + tile.width + 2 * frameWidth
                if (left < contentX) contentX = left
                else if (right > contentX + width) contentX = right - width
            }
            function revealCurrent() {
                if (!crowded || !segments.count) return
                strip.forceLayout()
                let selected = null
                for (let i = 0; i < segments.count; ++i) {
                    const tile = segments.itemAt(i)
                    if (!tile) continue
                    if (tile.activeFocus) return reveal(tile)
                    if (tile.selected) selected = tile
                }
                if (selected) reveal(selected)
                else contentX = view.app.rtl ? contentWidth - width : 0
            }
            // Round shared boundaries so reserved disk sectors and rounding never leave gaps.
            readonly property var segmentWidths: {
                const parts = view.shownParts
                const total = parts.reduce((sum, part) => sum + part.size, 0)
                const extra = strip.width - minimumTotal - expansion
                let reserved = 0
                let used = 0
                let previous = 0
                return parts.map((part, i) => {
                    reserved += minimumWidths[i]
                    if (part.key === expandedKey) reserved += expansion
                    used += part.size
                    const fraction = total ? used / total : (i + 1) / parts.length
                    const end = i === parts.length - 1 ? strip.width
                        : reserved + Math.round(extra * fraction)
                    const size = end - previous
                    previous = end
                    return size
                })
            }
            contentHeight: height
            boundsBehavior: Flickable.StopAtBounds
            flickableDirection: Flickable.HorizontalFlick
            clip: true
            ScrollBar.horizontal: PageScrollBar {
                id: partitionScroll
                objectName: "partitionScroll"
                Accessible.name: qsTr("Scroll partitions")
            }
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
                    id: segments
                    model: view.shownParts
                    delegate: AbstractButton {
                        id: tile
                        objectName: "tile" + index
                        required property var modelData
                        required property int index
                        readonly property bool selected: view.v.key === modelData.key
                        readonly property color ink: view.applying ? view.app.palette.text
                            : selected ? view.accentText : Kirigami.Theme.textColor
                        readonly property var filesystem: modelData.cleartext || modelData
                        readonly property bool hasStatus: !!(filesystem.mount || filesystem.active)
                        readonly property string device: !modelData.free && modelData.dev ? view.app.ltr(modelData.dev) : ""
                        readonly property string name: !view.previewing && view.app.wholeDriveIso(view.d, modelData)
                            ? view.app.partitionLabel(modelData) || qsTr("Disk image")
                            : view.app.partitionTitle(modelData)
                        readonly property bool first: index === 0
                        readonly property bool last: index === view.shownParts.length - 1
                        enabled: !view.applying
                        width: map.segmentWidths[index] ?? map.minimumSegment
                        height: strip.height
                        focusPolicy: Qt.StrongFocus
                        Accessible.name: [name, partitionSize.text, device,
                            modelData.encrypted ? (modelData.unlocked ? qsTr("Unlocked") : qsTr("Locked")) : ""].filter(Boolean).join(" ")
                        Accessible.selected: selected
                        onClicked: {
                            view.app.volumeKey = modelData.key
                            const squeezed = map.crowded || titleLabel.truncated || deviceLabel.truncated
                            map.expandedKey = squeezed && map.expandedKey !== modelData.key ? modelData.key : ""
                            Qt.callLater(map.revealCurrent)
                        }
                        onActiveFocusChanged: if (activeFocus) map.reveal(tile)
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
                            Kirigami.Icon {
                                id: stateIcon
                                objectName: "partitionStatus" + tile.index
                                visible: tile.hasStatus
                                LayoutMirroring.enabled: false
                                anchors.right: parent.right
                                anchors.bottom: parent.bottom
                                anchors.rightMargin: lockIndicator.visible ? lockIndicator.width + 10 : 5
                                anchors.bottomMargin: 4
                                width: 16
                                height: width
                                isMask: true
                                color: tile.ink
                                source: "media-playback-start"
                            }
                        }
                        contentItem: ColumnLayout {
                            spacing: 3
                            Item { Layout.fillHeight: true; Layout.preferredHeight: 20 }
                            Label {
                                id: titleLabel
                                opacity: 1
                                objectName: "partitionTitle" + tile.index
                                Layout.fillWidth: true; Layout.leftMargin: 6; Layout.rightMargin: 6
                                text: tile.name; color: tile.ink; font.bold: true; textFormat: Text.PlainText; elide: Text.ElideRight
                                wrapMode: Text.WordWrap
                                maximumLineCount: partitionSize.visible && (tile.hasStatus || lockIndicator.visible) ? 2 : 3
                                fontSizeMode: Text.Fit
                                minimumPixelSize: detailMetrics.font.pixelSize
                                horizontalAlignment: Text.AlignHCenter
                            }
                            Label {
                                id: partitionSize
                                opacity: 1
                                objectName: "partitionSize" + tile.index
                                visible: !!text
                                Layout.fillWidth: true
                                Layout.leftMargin: 6
                                Layout.rightMargin: 6
                                text: view.tileSummary(tile.modelData)
                                textFormat: Text.PlainText
                                horizontalAlignment: Text.AlignHCenter
                                wrapMode: Text.WordWrap
                                maximumLineCount: 2
                                elide: Text.ElideRight
                                font.pixelSize: detailMetrics.font.pixelSize
                                color: tile.ink
                            }
                            Label {
                                id: deviceLabel
                                objectName: "partitionDetail" + tile.index
                                visible: !!tile.device
                                Layout.alignment: Qt.AlignHCenter
                                Layout.maximumWidth: tile.width - 12
                                text: tile.device
                                textFormat: Text.PlainText
                                elide: Text.ElideMiddle
                                font.pixelSize: detailMetrics.font.pixelSize
                                color: tile.ink
                                opacity: tile.selected ? 1 : 0.78
                            }
                            Item {
                                Layout.fillHeight: true
                                Layout.preferredHeight: 20
                                Layout.minimumHeight: lockIndicator.visible ? lockIndicator.height + 6
                                    : tile.hasStatus ? stateIcon.height + stateIcon.anchors.bottomMargin : 0
                            }
                        }
                        PadlockIcon {
                            id: lockIndicator
                            objectName: "partitionLock" + tile.index
                            visible: !!tile.modelData.encrypted
                            unlocked: !!tile.modelData.unlocked
                            color: tile.ink
                            LayoutMirroring.enabled: false
                            anchors.right: parent.right
                            anchors.bottom: parent.bottom
                            anchors.rightMargin: 5
                            anchors.bottomMargin: 3
                        }
                        ToolTip.visible: hovered
                        ToolTip.delay: 600
                        ToolTip.text: titleLabel.truncated ? name : modelData.dev || name
                    }
                }
            }
        }
        RowLayout {
            objectName: "partitionActions"
            visible: !!view.v.key
            Layout.fillWidth: true
            enabled: !view.app.working
            spacing: 6
            ActionButton {
                objectName: "deleteVolumeAction"
                visible: !!view.v.number
                iconColor: "#d84050" // App Center uninstall icon
                symbol: "user-trash-symbolic"; hint: qsTr("Delete Partition")
                enabled: view.app.canDeletePartition(view.d, view.v)
                onClicked: view.app.ask("delete",hint)
            }
            ActionButton {
                visible: !view.v.free
                objectName: "partitionOptionsButton"
                hint: view.wholeIso ? qsTr("Edit Mount Options") : qsTr("Partition options")
                symbol: "configure"
                enabled: !view.wholeIso || (!!view.fs.filesystem && !view.fs.ro && !view.fs.system)
                onClicked: if (view.wholeIso) view.app.ask("fstab", hint)
                           else volumeMenu.popup()
                Operations { id: volumeMenu; objectName: "volumeMenu"; app: view.app; whole: false }
            }
            ActionButton {
                objectName: "primaryVolumeAction"
                visible: !!view.primary.length
                symbol: view.primary[1] || "list-add"; hint: view.primary[2] || ""
                enabled: !(view.fs.system && view.fs.mount) && !(view.v.free && view.d.ro)
                    && !(view.v.encrypted && (view.v.system || view.fs.system))
                onClicked: view.app.ask(view.primary[0], hint)
            }
            Button {
                objectName: "formatImageDrive"
                visible: view.wholeIso && !view.d.ro && !view.d.system && !view.v.ro
                    && !view.v.system && !view.v.held && !!view.d.size
                text: qsTr("Format Drive...")
                icon.name: "drive-harddisk"
                onClicked: view.app.ask("initialize", qsTr("Format Drive"), true)
            }
            Item { Layout.fillWidth: true }
        }
        RowLayout {
            id: usage
            objectName: "partitionUsage"
            visible: !view.wholeIso && view.hasUsage(view.fs)
            Layout.fillWidth: true
            Layout.topMargin: 6
            spacing: 14
            Label {
                Layout.preferredWidth: volumeFacts.labelWidth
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
                    LayoutMirroring.enabled: false
                    spacing: 8
                    ProgressBar {
                        id: usageBar
                        objectName: "usageTrack"
                        LayoutMirroring.enabled: false
                        Layout.fillWidth: true
                        Layout.minimumWidth: 0
                        Layout.maximumWidth: Math.round(usageCaption.contentWidth) + 5
                        Layout.alignment: Qt.AlignLeft
                        Layout.preferredHeight: usageCaption.implicitHeight
                        palette.highlight: view.accent
                        value: usage.visible ? view.fs.fsUsed / view.fs.fsTotal : 0
                        // Breeze's native groove blends the fill with the track.
                        // Keep its rounded shape but paint the actual accent at full opacity.
                        padding: 0
                        background: null
                        contentItem: Item {
                            Rectangle {
                                anchors.verticalCenter: parent.verticalCenter
                                width: parent.width
                                height: 9
                                radius: height / 2
                                color: Qt.alpha(usageBar.palette.windowText, 0.12)
                                border.color: Qt.alpha(usageBar.palette.windowText, 0.09)
                                Rectangle {
                                    width: parent.width * usageBar.position
                                    height: parent.height
                                    radius: parent.radius
                                    color: usageBar.palette.highlight
                                }
                            }
                        }
                        Accessible.name: qsTr("Used space")
                        Accessible.description: usageCaption.text
                    }
                    Label {
                        id: usedPercent
                        objectName: "usedPercent"
                        text: view.app.ltr(qsTr("%1%").arg(Math.round(usageBar.position * 100).toLocaleString(Qt.locale(), "f", 0)))
                    }
                }
                Label {
                    id: usageCaption
                    objectName: "usageCaption"
                    Layout.fillWidth: true
                    Layout.minimumWidth: 0
                    // Keep the slash and both quantities in one LTR isolate in RTL locales.
                    text: usage.visible ? qsTr("%1 (%2 free)")
                        .arg(view.app.ltr(view.compactSize(view.fs.fsUsed) + " / " + view.compactSize(view.fs.fsTotal)))
                        .arg(view.app.ltr(view.compactSize(view.fs.available))) : ""
                    textFormat: Text.PlainText
                    wrapMode: Text.WordWrap
                }
            }
        }
        Facts {
            id: volumeFacts
            ink: view.app.ink
            visible: !!view.v.key
            objectName: "volumeFacts"
            Layout.fillWidth: true
            Layout.topMargin: usage.visible ? 0 : 6
            onLinkActivated: url => { if (!view.app.working) view.app.openFolder(url) }
            rows: [
                [view.wholeIso ? qsTr("Drive size:") : qsTr("Size:"),usage.visible ? "" : view.app.size(view.v.size)],
                ...view.mountPaths.map((path, index) => [index ? "" : qsTr("Mounted at:"), view.mountLink(path)]),
                [qsTr("Device:"),view.v.display || view.v.dev],
                [view.wholeIso ? qsTr("Filesystem:") : qsTr("Partition type:"),
                    view.wholeIso ? qsTr("ISO9660 (read-only)") : view.v.free || view.v.container || !view.v.size ? "" : view.app.format(view.v)],
                [qsTr("Encryption:"),view.v.cleartext ? qsTr("%1 (unlocked)").arg(view.app.luksName(view.v)) : ""],
                [qsTr("Access:"),view.fs.ro && !view.wholeIso ? qsTr("Read-only") : ""],
                [qsTr("UUID:"),view.fs.uuid]
            ]
        }
    }
}
