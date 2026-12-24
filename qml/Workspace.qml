import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import org.kde.coreaddons as KCoreAddons

Rectangle {
    color: Kirigami.Theme.backgroundColor
    palette.text: Kirigami.Theme.textColor
    palette.windowText: Kirigami.Theme.textColor
    palette.window: Kirigami.Theme.backgroundColor
    palette.base: Kirigami.Theme.alternateBackgroundColor
    id: root
    // At 100% scale the sidebar fits "999.5 GiB HDD (7200RPM)" and the
    // details pane fits a single-line NVMe title and six mounted EFI rows.
    readonly property int minimumSidebarWidth: 252
    implicitWidth: minimumSidebarWidth + 1 + 565
    implicitHeight: 666
    required property var backend
    signal openFolder(string url)
    property var drives: []
    property var formats: ["ext4","btrfs","vfat","exfat","ntfs","xfs","ext3","ext2","swap","empty"]
    property string diskId: ""
    property string volumeKey: ""
    readonly property var disk: drives.find(d => d.id === diskId) || drives[0] || ({})
    readonly property var volumes: disk.volumes || []
    readonly property var vol: volumes.find(v => v.key === volumeKey) || volumes[0] || ({})
    readonly property bool rtl: Qt.locale().textDirection === Qt.RightToLeft
    readonly property string windowTitle: {
        const name = driveModel(disk) || disk.display || disk.dev
        if (!name) return qsTr("Drives")
        return qsTr("Drives - %1").arg(rtl ? ltr(name) : name)
    }
    LayoutMirroring.enabled: rtl
    LayoutMirroring.childrenInherit: true
    readonly property color line: Qt.alpha(palette.text, 0.14)
    readonly property color surface: Qt.tint(palette.window, Qt.alpha(palette.text, 0.045))
    property string pending: ""
    readonly property bool working: pending !== "" && pending !== "scan"
    property real progress: -1
    property bool loaded: false
    property string errorText: ""
    property var activeMenu: null
    property string jobTitle: ""
    property string preferred: ""
    property string preferredVolume: ""

    function ltr(text) { return "\u2066" + (text || "") + "\u2069" }
    // KDE applies the user's binary unit dialect and number locale to raw bytes.
    function size(bytes) {
        return bytes == null ? qsTr("No media") : KCoreAddons.Format.formatByteSize(bytes, 1)
    }
    function partitionLabel(v) {
        if (v.free) return qsTr("Free space")
        return (v.cleartext?.label || "").trim() || (v.label || "").trim() || (v.name || "").trim()
    }
    function partitionSummary(v) {
        return qsTr("%1 %2").arg(ltr(size(v.size))).arg(partitionDescription(v))
    }
    function partitionDescription(v) {
        return v.encrypted && !v.cleartext ? qsTr("Encrypted") : ltr(format(v))
    }
    function partitionTitle(v) {
        return partitionLabel(v) || qsTr("%1 Partition").arg(partitionSummary(v))
    }
    function canDeletePartition(d, v) {
        return !!v.number && !!v.dev && !v.free && !v.container && !d.ro && !v.ro && !v.system
            && (!v.held || !!v.unlocked)
    }
    function luksName(v) {
        const name = "LUKS" + (v.version || "")
        return rtl ? ltr(name) : name
    }
    function format(v) {
        if (v.free) return qsTr("Free space")
        if (v.cleartext) return format(v.cleartext)
        if (v.encrypted) return qsTr("%1 (Encrypted Partition)").arg(luksName(v))
        if (v.fs === "vfat") return v.version || "FAT"
        if (v.fs === "swap") return qsTr("Swap")
        if (v.container) return qsTr("Extended partition")
        if (v.fs) return v.fs.startsWith("ext") ? v.fs : v.fs.toUpperCase()
        return v.size ? qsTr("Unknown") : qsTr("No media")
    }
    function driveModel(d) {
        if (d.file) return d.file.split("/").pop()
        const vendor = (d.vendor || "").trim()
        const model = (d.model || "").trim()
        return model.toLowerCase().startsWith(vendor.toLowerCase()) ? model : (vendor + " " + model).trim()
    }
    function driveSummary(d) {
        if (!d.size) return qsTr("No media")
        function hardDrive(name) {
            return d.rotation > 0 ? qsTr("%1 (%2RPM)").arg(name).arg(d.rotation) : name
        }
        const type = d.optical ? qsTr("Optical drive")
                 : d.file ? qsTr("Disk image")
                 : d.backing && d.backing !== "/" ? qsTr("Unlocked partition")
                 : d.mediaType === "sd" ? qsTr("SD card")
                 : d.mediaType === "mmc" ? qsTr("MMC")
                 : d.mediaType === "removable" ? qsTr("Removable drive")
                 : d.mediaType === "usb_hdd" ? hardDrive(qsTr("USB HDD"))
                 : d.mediaType === "usb" ? qsTr("USB drive")
                 : d.nvme || d.bus === "nvme" || d.dev?.startsWith("/dev/nvme") ? qsTr("NVMe SSD")
                 : d.mediaType === "ssd" ? qsTr("SSD")
                 : d.mediaType === "hdd" || d.rotation > 0 ? hardDrive(qsTr("HDD")) : qsTr("Disk")
        return size(d.size) + " " + type
    }
    function title(d) {
        const model = driveModel(d)
        if (model) return model
        if (d.optical) return qsTr("Optical drive")
        if (!d.size) return qsTr("Drive")
        return driveSummary(d)
    }
    function subtitle(d) {
        const summary = driveSummary(d)
        return summary === title(d) ? "" : summary
    }
    function notice(message, failure) {
        // Escape device-provided text before adding explicit line breaks.
        const escapeText = text => text.replace(/&/g,"&amp;").replace(/</g,"&lt;").replace(/>/g,"&gt;")
        banner.text = Array.isArray(message) ? message.map(escapeText).join("<br>") : escapeText(message)
        banner.type = failure ? Kirigami.MessageType.Error : Kirigami.MessageType.Positive
        banner.visible = true
        if (!failure) dismiss.restart()
        else dismiss.stop()
    }
    function selectDrive(d) {
        diskId = d.id
        volumeKey = ""
        details.contentY = 0
    }
    function submit(q, title) {
        if (pending !== "" || !backend.submit(JSON.stringify(q))) return false
        pending = q.op
        progress = -1
        jobTitle = title || ""
        if (working) banner.visible = false
        return true
    }
    property bool scanQueued: false
    function refresh() {
        scanQueued = false
        submit({op:"scan"}, "")
    }
    // Only filesystem actions belong to the unlocked mapping. Partition
    // operations and encryption always address the original device.
    function filesystemTarget(op) {
        return ["mount","unmount","startSwap","stopSwap","label","check","repair","ownership","fstab"].includes(op)
            ? vol.cleartext : null
    }
    function ask(op, title, whole = false) {
        if (working) return
        if ((op === "unmount" || op === "stopSwap") && vol.encrypted && vol.cleartext) {
            submit({op:op, disk:disk.id, token:disk.token, key:vol.key,
                    mappingId:vol.cleartext.id, mappingToken:vol.cleartext.token}, title)
        } else if (op === "mount") {
            const target = filesystemTarget(op)
            const device = target || disk
            submit({op:op, disk:device.id, token:device.token, key:(target || vol).key, whole:false}, title)
        } else if (op === "smart") results.open()
        else if (op === "benchmark") benchmark.begin()
        else editor.begin(op,title,whole)
    }
    function finish(msg) {
        if (msg.progress !== undefined) {
            progress = msg.progress
            if (pending === "benchmark") benchmark.update(msg)
            return
        }
        let was = pending
        pending = ""
        if (was === "scan") {
            loaded = true
            errorText = msg.error || ""
            if (msg.error) {
                if (drives.length) notice(msg.error, true)
                return
            }
            const stillCurrent = previous => msg.drives.some(d =>
                (d.id === previous.id && d.token === previous.token)
                || d.volumes?.some(v => v.cleartext && v.cleartext.id === previous.id && v.cleartext.token === previous.token))
            // Dismiss controls for an obsolete target before replacing the selection.
            if (results.visible && !stillCurrent(disk)) results.close()
            if (activeMenu && !stillCurrent(disk)) activeMenu.close()
            if (editor.visible && !["attach", "newImage"].includes(editor.op) && !stillCurrent(editor.d))
                editor.close()
            if (benchmark.visible && !benchmark.report && !stillCurrent(benchmark.drive)) benchmark.close()
            if (msg.formats) formats = msg.formats
            if (JSON.stringify(drives) !== JSON.stringify(msg.drives || [])) drives = msg.drives || []
            if (preferred && drives.some(d => d.id === preferred)) { diskId = preferred; preferred = ""; volumeKey = "" }
            if (preferredVolume && volumes.some(v => v.key === preferredVolume)) { volumeKey = preferredVolume; preferredVolume = "" }
            diskId = disk.id || ""
            volumeKey = vol.key || ""
            return
        }
        if (was === "benchmark" && benchmark.visible) {
            if (msg.staleTarget) benchmark.close()
            else benchmark.complete(msg)
            refresh()
            return
        }
        if (was === "selftest" || was === "abortTest") {
            if (msg.staleTarget) results.close()
            else {
                const text = msg.error || (was === "selftest" ? qsTr("Self-test requested.") : qsTr("Stop requested."))
                if (results.visible) results.testMessage = text
                else notice(text, !!msg.error)
            }
            refresh()
            return
        }
        if (msg.staleTarget) {
            refresh()
            return
        }
        if (was === "mount" && msg.passwordRequired) {
            if (disk.id === msg.disk && disk.token === msg.token && vol.key === msg.key
                    && vol.encrypted && !vol.unlocked)
                editor.begin("mount",qsTr("Mount Partition"),false)
            else refresh()
            return
        }
        if (was === "mount" && (msg.mountCancelled || msg.mountDenied)) {
            if (msg.mountDenied) notice(qsTr("You don’t have permission to mount this partition."), true)
            refresh()
            return
        }
        if (was === "mount" && msg.incorrectPassphrase) {
            // Use the submitted partition even if the selection has since changed.
            const part = msg.partition
            const type = part.fs === "crypto_LUKS" ? luksName(part) : part.fs
            const model = driveModel(msg.drive)
            const label = partitionLabel(part)
            const details = [label && "\u2068" + label + "\u2069", ltr(part.dev), ltr(size(part.size)), type]
                .filter(Boolean).join(qsTr(", "))
            notice([
                qsTr("Unable to mount encrypted partition."),
                model && "\u2068" + model + "\u2069",
                details,
                qsTr("Incorrect password or recovery key.")
            ].filter(Boolean), true)
            refresh()
            return
        }
        if (msg.error) notice(msg.error, true)
        else {
            preferred = msg.select || ""
            preferredVolume = msg.volume || ""
            notice(msg.message || qsTr("%1 completed.").arg(jobTitle), false)
        }
        refresh()
    }

    Component.onCompleted: refresh()
    Connections {
        target: root.backend
        function onInventoryChanged() { root.scanQueued = true }
    }
    // Batch related signals and retain changes arriving during a scan or an operation.
    Timer {
        interval: 120
        running: root.scanQueued && !root.pending
        onTriggered: root.refresh()
    }
    // Free space can change without a UDisks signal. Also recover from lost notifications.
    Timer { interval: 15000; repeat: true; running: true; onTriggered: root.scanQueued = true }
    Timer {
        interval: 40; repeat: true; running: !!root.pending
        onTriggered: {
            for (let i = 0; i < 128; ++i) {
                let packet = root.backend.poll()
                if (!packet) break
                root.finish(JSON.parse(packet))
            }
        }
    }
    Timer { id: dismiss; interval: 4500; onTriggered: banner.visible = false }
    Shortcut { sequences: [StandardKey.Open]; enabled: !editor.visible && !benchmark.visible && !results.visible; onActivated: root.ask("attach", qsTr("Attach Disk Image")) }
    Shortcut { sequences: [StandardKey.New]; enabled: !editor.visible && !benchmark.visible && !results.visible; onActivated: root.ask("newImage", qsTr("New Disk Image")) }

    RowLayout {
        anchors.fill: parent
        spacing: 0
        Rectangle {
            Layout.fillWidth: !drivePane.visible
            Layout.preferredWidth: Math.max(root.minimumSidebarWidth, Math.min(310, root.width * 0.29))
            Layout.fillHeight: true
            color: root.surface
            ColumnLayout {
                id: sidebar
                anchors.fill: parent
                spacing: 0
                RowLayout {
                    Layout.fillWidth: true
                    Layout.preferredHeight: 60
                    Layout.leftMargin: 19
                    Layout.rightMargin: 10
                    spacing: 8
                    Label { text: qsTr("Drives"); font.pixelSize: 19; font.bold: true }
                    ActionButton {
                        objectName: "aboutButton"
                        flat: true
                        symbol: "help-about"
                        hint: qsTr("About Drives")
                        onClicked: about.open()
                    }
                    Item { Layout.fillWidth: true }
                    ActionButton {
                        objectName: "imageMenuButton"
                        flat: true
                        symbol: "list-add"; hint: qsTr("Disk images"); enabled: !root.working
                        onClicked: imageMenu.popup(root.rtl ? 0 : width - imageMenu.width, height)
                        Menu {
                            id: imageMenu
                            objectName: "imageMenu"
                            MenuItem { text: qsTr("New Disk Image..."); icon.name: "document-new"; onTriggered: root.ask("newImage", text.slice(0,-3)) }
                            MenuItem { text: qsTr("Attach Disk Image..."); icon.name: "document-open"; onTriggered: root.ask("attach", text.slice(0,-3)) }
                        }
                    }
                }
                ListView {
                    id: list
                    objectName: "driveList"
                    Layout.fillHeight: true
                    Layout.fillWidth: true
                    clip: true
                    spacing: 4
                    boundsBehavior: Flickable.StopAtBounds
                    ScrollBar.vertical: ScrollBar {}
                    Kirigami.WheelHandler { target: list; blockTargetWheel: true; scrollFlickableTarget: true; filterMouseEvents: false }
                    model: root.drives
                    currentIndex: root.drives.indexOf(root.disk)
                    Keys.onUpPressed: if (currentIndex > 0) root.selectDrive(root.drives[currentIndex-1])
                    Keys.onDownPressed: if (currentIndex+1 < count) root.selectDrive(root.drives[currentIndex+1])
                    delegate: ItemDelegate {
                        id: entry
                        objectName: "drive" + index
                        required property var modelData
                        required property int index
                        width: list.width
                        leftInset: 10; rightInset: 10
                        leftPadding: 19; rightPadding: 19
                        readonly property string device: root.ltr(modelData.display || modelData.dev)
                        readonly property int alertLevel: Math.max(modelData.healthLevel || 0, modelData.temperatureLevel || 0)
                        readonly property string alertText: alertLevel === 2 ? qsTr("Critical drive warning")
                                                           : alertLevel === 1 ? qsTr("Drive needs attention") : ""
                        height: Math.max(68, labels.implicitHeight + 20)
                        highlighted: modelData.id === root.disk.id
                        Accessible.name: [modelLabel.text, summaryLabel.text, device,
                            modelData.sleeping ? qsTr("Drive is in standby") : "", alertText].filter(Boolean).join(", ")
                        onClicked: root.selectDrive(modelData)
                        background: Rectangle {
                            color: entry.highlighted ? Qt.alpha(entry.palette.highlight,0.2)
                                   : entry.hovered ? Qt.alpha(entry.palette.text,0.06) : "transparent"
                            radius: 11
                            border.width: entry.highlighted || entry.visualFocus ? 1 : 0
                            border.color: Qt.alpha(entry.palette.highlight,0.72)
                        }
                        contentItem: RowLayout {
                            spacing: 12
                            DiskIcon {
                                objectName: "sidebarIcon" + entry.index
                                drive: entry.modelData
                                Layout.preferredWidth: 42
                                Layout.preferredHeight: 42
                                Rectangle {
                                    id: alertBadge
                                    objectName: "driveAlert" + entry.index
                                    visible: entry.alertLevel > 0
                                    anchors.top: parent.top
                                    anchors.right: parent.right
                                    anchors.topMargin: -2
                                    anchors.rightMargin: -3
                                    width: 20
                                    height: width
                                    radius: width / 2
                                    color: entry.alertLevel === 2 ? Kirigami.Theme.negativeTextColor : root.surface
                                    border.color: root.surface
                                    border.width: 2
                                    Accessible.ignored: true
                                    Kirigami.Icon {
                                        anchors.centerIn: parent
                                        width: entry.alertLevel === 2 ? 14 : 20
                                        height: width
                                        isMask: true
                                        source: entry.alertLevel === 2 ? "window-close-symbolic" : "dialog-warning-symbolic"
                                        color: entry.alertLevel === 2 ? "white" : Kirigami.Theme.neutralTextColor
                                    }
                                    HoverHandler { id: alertHover }
                                    ToolTip.visible: alertHover.hovered
                                    ToolTip.delay: 400
                                    ToolTip.text: entry.alertText
                                }
                                Item {
                                    objectName: "standbyIcon" + entry.index
                                    visible: !!entry.modelData.sleeping
                                    width: alertBadge.width
                                    height: alertBadge.height
                                    anchors.top: alertBadge.top
                                    anchors.topMargin: alertBadge.visible ? -9 : 0
                                    anchors.left: alertBadge.visible ? parent.left : undefined
                                    anchors.right: alertBadge.visible ? undefined : parent.right
                                    anchors.leftMargin: alertBadge.anchors.rightMargin
                                    anchors.rightMargin: alertBadge.anchors.rightMargin
                                    Repeater {
                                        model: 3
                                        Label {
                                            required property int index
                                            text: "Z"
                                            x: index * 7
                                            y: index * 5 - 3
                                            rotation: -10
                                            font.pixelSize: 13 - index * 2
                                            font.weight: Font.Bold
                                            color: entry.palette.window.hslLightness < 0.5 ? "#569fff" : "#2366c5"
                                            Accessible.ignored: true
                                        }
                                    }
                                    HoverHandler { id: standbyHover }
                                    ToolTip.visible: standbyHover.hovered
                                    ToolTip.delay: 400
                                    ToolTip.text: qsTr("Drive is in standby")
                                }
                            }
                            ColumnLayout {
                                id: labels
                                Layout.fillWidth: true
                                Layout.minimumWidth: 0
                                spacing: 2
                                Label {
                                    id: modelLabel
                                    objectName: "driveModel" + entry.index
                                    text: root.title(entry.modelData)
                                    textFormat: Text.PlainText; font.bold: true
                                    wrapMode: Text.Wrap; Layout.fillWidth: true
                                    Layout.minimumWidth: 0
                                }
                                Label {
                                    id: summaryLabel
                                    objectName: "driveSummary" + entry.index
                                    text: root.subtitle(entry.modelData)
                                    visible: text.length > 0
                                    textFormat: Text.PlainText; opacity: 0.9
                                    wrapMode: Text.Wrap; Layout.fillWidth: true
                                    Layout.minimumWidth: 0
                                }
                                Label {
                                    id: pathLabel
                                    objectName: "drivePath" + entry.index
                                    text: entry.device
                                    textFormat: Text.PlainText; opacity: 0.72
                                    wrapMode: Text.Wrap; Layout.fillWidth: true
                                    Layout.minimumWidth: 0
                                }
                            }
                        }
                    }
                }
                Label {
                    visible: !root.disk.id
                    text: root.errorText || (root.loaded ? qsTr("No drives found") : qsTr("Looking for drives..."))
                    wrapMode: Text.Wrap; textFormat: Text.PlainText; Layout.fillWidth: true; Layout.margins: 18
                }
            }
        }
        Rectangle { visible: !!root.disk.id; color: root.line; width: 1; Layout.fillHeight: true }
        ColumnLayout {
            id: drivePane
            visible: !!root.disk.id
            Layout.fillWidth: true; Layout.fillHeight: true
            spacing: 0
            readonly property real inset: Math.max(26, (width - 820) / 2)
            RowLayout {
                Layout.fillWidth: true
                Layout.topMargin: 22
                Layout.leftMargin: drivePane.inset
                Layout.rightMargin: drivePane.inset - 14
                spacing: 12
                DiskIcon {
                    objectName: "headerIcon"
                    drive: root.disk
                    Layout.preferredWidth: 58
                    Layout.preferredHeight: Layout.preferredWidth
                }
                ColumnLayout {
                    id: headerText
                    Layout.fillWidth: true
                    Layout.minimumWidth: 0
                    spacing: 3
                    Label {
                        id: headerModel
                        objectName: "headerModel"
                        Layout.fillWidth: true
                        Layout.minimumWidth: 0
                        text: root.title(root.disk)
                        font.pixelSize: 24
                        font.bold: true
                        maximumLineCount: 3
                        elide: Text.ElideRight
                        textFormat: Text.PlainText; wrapMode: Text.Wrap
                    }
                    Label {
                        objectName: "headerSummary"
                        Layout.fillWidth: true
                        Layout.minimumWidth: 0
                        text: root.subtitle(root.disk)
                        visible: text.length > 0
                        textFormat: Text.PlainText; wrapMode: Text.Wrap
                        opacity: 0.76
                    }
                }
                RowLayout {
                    Layout.alignment: Qt.AlignTop
                    // Center on the first model line, even when the name wraps.
                    Layout.topMargin: Math.round(headerText.y + (headerModel.height / Math.max(1, headerModel.lineCount) - implicitHeight) / 2)
                    spacing: 6
                    PadlockIcon {
                        visible: !!root.disk.ro
                        unlocked: false
                        color: Kirigami.Theme.textColor
                    }
                    ActionButton { visible: !!root.disk.file; symbol: "window-close"; hint: qsTr("Detach Disk Image"); onClicked: root.ask("detach",hint,true) }
                    ActionButton {
                        objectName: "ejectDrive"
                        flat: true
                        visible: !!root.disk.eject
                        enabled: !root.pending && !root.disk.system
                        symbol: "media-eject"
                        hint: qsTr("Eject")
                        onClicked: root.submit({op:"eject", disk:root.disk.id, token:root.disk.token, whole:true}, hint)
                    }
                    ActionButton {
                        objectName: "powerOffDrive"
                        flat: true
                        visible: !!root.disk.power
                        symbol: "system-shutdown"
                        hint: qsTr("Power Off")
                        onClicked: root.ask("power",hint,true)
                    }
                    ActionButton {
                        objectName: "driveOptionsButton"
                        flat: true
                        symbol: "application-menu"; hint: qsTr("Drive options"); enabled: !root.working
                        onClicked: driveMenu.open()
                        Operations {
                            id: driveMenu
                            objectName: "driveMenu"
                            app: root
                            whole: true
                            x: root.rtl ? 0 : parent.width - width
                            y: parent.height
                        }
                    }
                }
            }
            PaneScroll {
                id: details
                objectName: "details"
                Layout.fillWidth: true; Layout.fillHeight: true
                contentHeight: body.height + 2 * body.y
                DriveView {
                    id: body
                    outerWheel: details.wheel
                    app: root
                    width: Math.max(0, details.width - 2 * drivePane.inset)
                    anchors.horizontalCenter: parent.horizontalCenter
                    y: 16
                }
            }
        }
    }
    ColumnLayout {
        // Use the full-width sidebar for jobs when no drive is selected.
        parent: drivePane.visible ? drivePane : sidebar
        Layout.alignment: Qt.AlignHCenter
        Layout.fillWidth: true
        Layout.maximumWidth: 580
        Layout.maximumHeight: implicitHeight
        Layout.leftMargin: drivePane.visible ? drivePane.inset : 16
        Layout.rightMargin: Layout.leftMargin
        Layout.topMargin: implicitHeight > 0 ? 8 : 0
        Layout.bottomMargin: implicitHeight > 0 ? 14 : 0
        Kirigami.InlineMessage {
            id: banner
            objectName: "statusBanner"
            Layout.fillWidth: true
            showCloseButton: true
            visible: false
        }
        Pane {
            objectName: "jobPanel"
            visible: root.working && !benchmark.visible
            Layout.fillWidth: true
            background: Rectangle { radius: 10; color: root.palette.base; border.color: root.line }
            contentItem: RowLayout {
                ColumnLayout {
                    Layout.fillWidth: true
                    Layout.minimumWidth: 0
                    Label {
                        objectName: "jobLabel"
                        Layout.fillWidth: true
                        Layout.minimumWidth: 0
                        text: root.jobTitle
                        textFormat: Text.PlainText
                        wrapMode: Text.Wrap
                        font.bold: true
                    }
                    ProgressBar {
                        objectName: "jobProgress"
                        Layout.fillWidth: true
                        Layout.minimumWidth: 0
                        indeterminate: root.progress < 0
                        value: Math.max(0, root.progress)
                    }
                }
                Button {
                    objectName: "cancelJob"
                    visible: ["backup","restore"].includes(root.pending)
                    icon.name: "dialog-cancel"
                    text: qsTr("Cancel")
                    onClicked: root.backend.cancel()
                }
            }
        }
    }
    Dialog {
        id: about
        objectName: "aboutDialog"
        anchors.centerIn: parent
        modal: true
        focus: true
        title: qsTr("About Drives")
        width: Math.min(420, root.width - 28)
        standardButtons: Dialog.Close
        footer: DialogButtonBox { alignment: Qt.AlignHCenter }
        contentItem: ColumnLayout {
            spacing: Kirigami.Units.largeSpacing
            Kirigami.Icon {
                source: "drive-harddisk"
                Layout.alignment: Qt.AlignHCenter
                Layout.preferredWidth: 64
                Layout.preferredHeight: 64
            }
            Label {
                objectName: "aboutAppName"
                Layout.fillWidth: true
                horizontalAlignment: Text.AlignHCenter
                text: qsTr("Drives")
                font.bold: true
                font.pixelSize: 24
                wrapMode: Text.Wrap
            }
            Label {
                objectName: "releaseVersion"
                Layout.alignment: Qt.AlignHCenter
                text: qsTr("Version %1").arg(root.ltr(Qt.application.version))
                opacity: 0.8
            }
            Label {
                Layout.fillWidth: true
                horizontalAlignment: Text.AlignHCenter
                text: qsTr("Manage drives, partitions and encryption.")
                wrapMode: Text.Wrap
            }
            Label {
                objectName: "aboutCopyright"
                Layout.fillWidth: true
                horizontalAlignment: Text.AlignHCenter
                text: qsTr("Copyright © 2026 %1").arg(root.ltr(Qt.application.organization))
                textFormat: Text.PlainText
                wrapMode: Text.Wrap
            }
        }
    }
    OperationDialog { id: editor; objectName: "operation"; app: root }
    BenchmarkDialog { id: benchmark; objectName: "benchmark"; app: root }
    ReportDialog { id: results; objectName: "results"; app: root; view: body }
}
