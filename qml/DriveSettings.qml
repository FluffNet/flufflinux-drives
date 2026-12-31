pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

DriveDialog {
    id: form
    required property var app
    owner: app
    property var drive: ({})
    property var original: ({})
    property var values: ({})
    property var enabledFields: ({})
    readonly property var pages: [
        {key:"standby", title:qsTr("Standby"), heading:qsTr("Set a standby timer")},
        {key:"apm", title:qsTr("APM"), heading:qsTr("Set advanced power management")},
        {key:"aam", title:qsTr("Acoustics"), heading:qsTr("Set acoustic management")},
        {key:"cache", title:qsTr("Write Cache"), heading:qsTr("Override write cache settings")}
    ].filter(page => original[page.key] !== undefined)
    readonly property var page: pages[tabs.currentIndex] || pages[0] || {}
    readonly property string field: page.key || ""
    readonly property bool overridden: !!enabledFields[field]
    readonly property int level: Number(values[field] ?? 0)
    readonly property var changes: {
        const patch = {}
        for (const key of Object.keys(original)) {
            const value = enabledFields[key] ? values[key] : null
            if (original[key] !== value) patch[key] = value
        }
        return patch
    }
    readonly property bool queued: app.queued(form)
    readonly property bool changed: Object.keys(changes).length > 0
    property real tallestPage: 0
    readonly property bool stale: visible && JSON.stringify(app.currentDrive(drive).settings) !== JSON.stringify(original)
    title: qsTr("Drive Settings")
    font.pixelSize: app.bodyPixels
    width: Math.min(app.scaled(544), app.width - 24)
    height: Math.min(app.height - 24, implicitHeaderHeight + implicitFooterHeight + topPadding + bottomPadding
                     + app.scaled(tallestPage) + 4 + 2 * spacing)
    padding: 18
    topPadding: 12
    bottomPadding: 10
    onAboutToHide: app.cancelDeferred(form)
    function begin() {
        const d = app.disk
        if (!d.ata || d.optical || !Object.keys(d.settings || {}).length) return
        drive = d
        original = d.settings
        const data = {standby:120, apm:127, aam:d.aamRecommended >= 128 && d.aamRecommended <= 254
                         ? d.aamRecommended : 128, cache:!!d.cacheEnabled}
        const flags = {}
        for (const key of Object.keys(original)) {
            flags[key] = original[key] !== null
            if (flags[key]) data[key] = original[key]
        }
        values = data
        enabledFields = flags
        let tallest = 0
        for (let i = 0; i < pages.length; ++i) {
            tabs.currentIndex = i
            tallest = Math.max(tallest, pageHeight(body))
        }
        tallestPage = tallest * app.basePixels / app.bodyPixels
        tabs.currentIndex = 0
        scroll.contentY = 0
        open()
    }
    function apply() {
        if (!opened || stale || !changed || app.busyFor(form.drive)) return
        if (app.deferUntilScanned(form, () => form.apply())) return
        if (app.submit({op:"settings", disk:drive.id, token:drive.token, whole:true,
                        original:original, changes:changes}, title)) close()
    }
    function setValue(value) {
        const next = Object.assign({}, values)
        next[field] = value
        values = next
    }
    // The last exact ATA timeout is code 251 (11 half-hours). Place the
    // two 21-minute codes before the half-hour steps.
    readonly property int lastStandbyPosition: 253
    function standbyCode(position) {
        if (position <= 240) return position
        if (position === 241) return 252
        if (position === 242) return 255
        return Math.min(position, lastStandbyPosition) - 2
    }
    function standbyPosition(code) {
        if (code <= 240) return code
        if (code === 252) return 241
        if (code === 255) return 242
        // Preserve a saved vendor timer until the user edits standby.
        return code === 253 ? lastStandbyPosition : code + 2
    }
    function duration(code) {
        if (!code) return qsTr("Never")
        if (code === 253) return qsTr("Manufacturer-defined")
        const total = code <= 240 ? code*5 : code === 252 ? 1260 : code === 255 ? 1275 : (code-240)*1800
        const hours = Math.floor(total/3600), minutes = Math.floor(total/60)%60, seconds = total%60
        const parts = []
        if (hours) parts.push(hours === 1 ? qsTr("1 hour") : qsTr("%1 hours").arg(hours))
        if (minutes) parts.push(minutes === 1 ? qsTr("1 minute") : qsTr("%1 minutes").arg(minutes))
        if (seconds) parts.push(seconds === 1 ? qsTr("1 second") : qsTr("%1 seconds").arg(seconds))
        return parts.join(" ")
    }
    readonly property string summary: {
        if (!overridden) return qsTr("Drive default")
        if (field === "standby") return duration(level)
        if ((field === "apm" && level === 255) || (field === "aam" && !level)) return qsTr("Disabled")
        if (field === "apm" && drive.rotational)
            return level < 128 ? qsTr("%1 (spin-down allowed)").arg(level) : qsTr("%1 (spin-down prevented)").arg(level)
        return String(level)
    }
    readonly property string explanation: {
        switch (field) {
        case "standby": return qsTr("After this much idle time, the drive spins down to save power. Waking it may take a few seconds.")
        case "apm": return drive.rotational
            ? qsTr("Lower levels save power. Levels below 128 allow the drive to spin down. Frequent stops and starts can increase wear.")
            : qsTr("Lower levels save power. Higher levels favor performance.")
        case "aam": return qsTr("Quieter head movements can slow down access to files.")
        case "cache": return qsTr("Write caching can speed up writes, but a power failure can cause data loss.")
        default: return ""
        }
    }
    component Note: Label {
        Layout.fillWidth: true
        Layout.minimumWidth: 0
        wrapMode: Text.Wrap
        textFormat: Text.PlainText
        opacity: 0.8
    }
    contentItem: PaneScroll {
        id: scroll
        objectName: "settingsScroll"
        enabled: !form.queued
        contentHeight: body.implicitHeight + 4
        ColumnLayout {
            id: body
            width: scroll.width - scroll.gutter
            x: form.app.rtl ? scroll.width - width : 0
            spacing: 12
            RowLayout {
                Layout.fillWidth: true
                spacing: 10
                DiskIcon {
                    Layout.preferredWidth: 48
                    Layout.preferredHeight: 48
                    inDialog: true
                    drive: form.app.currentDrive(form.drive)
                }
                ColumnLayout {
                    Layout.fillWidth: true
                    Layout.minimumWidth: 0
                    spacing: 1
                    Note { text: form.app.title(form.drive); font.pixelSize: 17 + form.app.textGrowth; font.bold: true; opacity: 1 }
                    Note { text: form.app.subtitle(form.drive) }
                    Note { text: form.app.ltr(form.drive.dev || "") }
                }
            }
            TabBar {
                id: tabs
                objectName: "settingsTabs"
                Layout.fillWidth: true
                Layout.minimumWidth: 0
                visible: count > 1
                onCurrentIndexChanged: scroll.contentY = 0
                // Breeze reads the first tab height even before the dialog opens.
                TabButton {
                    text: form.pages[0]?.title || ""
                    objectName: "settingsTab_" + (form.pages[0]?.key || "")
                }
                Repeater {
                    model: form.pages.slice(1)
                    TabButton {
                        required property var modelData
                        text: modelData.title
                        objectName: "settingsTab_" + modelData.key
                    }
                }
            }
            Kirigami.Separator { visible: tabs.count === 1; Layout.fillWidth: true }
            RowLayout {
                Layout.fillWidth: true
                Note { text: form.page.heading || ""; font.bold: true; font.pixelSize: 15 + form.app.textGrowth; opacity: 1 }
                Switch {
                    id: custom
                    objectName: "settingsOverride"
                    Accessible.name: form.page.heading || ""
                    checked: form.overridden
                    onToggled: {
                        const flags = Object.assign({}, form.enabledFields)
                        flags[form.field] = checked
                        form.enabledFields = flags
                    }
                }
            }
            RowLayout {
                Layout.fillWidth: true
                Note {
                    text: form.field === "standby" ? qsTr("Enter standby after:")
                        : form.field === "cache" ? qsTr("Write caching:") : qsTr("Level:")
                }
                Label {
                    objectName: "settingsValue"
                    visible: form.field !== "cache"
                    text: form.summary
                    font.bold: true
                    Layout.maximumWidth: body.width * 0.63
                    wrapMode: Text.Wrap
                }
                DriveComboBox {
                    objectName: "settingsCache"
                    visible: form.field === "cache"
                    enabled: form.overridden
                    model: [qsTr("Disabled"), qsTr("Enabled")]
                    currentIndex: form.values.cache ? 1 : 0
                    displayText: form.overridden ? currentText : qsTr("Drive default")
                    Layout.preferredWidth: Math.min(188,body.width * 0.55)
                    onActivated: index => form.setValue(index === 1)
                }
            }
            ColumnLayout {
                visible: form.field !== "cache"
                enabled: form.overridden
                Layout.fillWidth: true
                spacing: 2
                Slider {
                    id: slider
                    objectName: "settingsSlider"
                    Accessible.name: form.page.heading || ""
                    Accessible.description: form.summary
                    Layout.fillWidth: true
                    from: 0
                    to: form.field === "standby" ? form.lastStandbyPosition : form.field === "aam" ? 127 : 254
                    stepSize: 1
                    snapMode: Slider.SnapAlways
                    value: form.field === "standby" ? form.standbyPosition(form.level)
                         : form.field === "aam" ? (form.level ? form.level-127 : 0)
                         : Math.max(0,form.level-1)
                    Keys.onPressed: event => {
                        if (event.key === Qt.Key_Home || event.key === Qt.Key_End) {
                            choose(event.key === Qt.Key_Home ? from : to)
                            event.accepted = true
                        }
                    }
                    onMoved: choose(Math.round(value))
                    onPressedChanged: {
                        if (!pressed && form.field === "standby" && form.level === 253)
                            choose(Math.round(value))
                    }
                    function choose(pos) {
                        form.setValue(form.field === "standby" ? form.standbyCode(pos)
                                      : form.field === "aam" ? (pos ? pos+127 : 0) : pos+1)
                    }
                }
                RowLayout {
                    Layout.fillWidth: true
                    Label { text: form.field === "standby" ? qsTr("Never") : form.field === "aam" ? qsTr("Off") : qsTr("Save power") }
                    Item { Layout.fillWidth: true }
                    Label { text: form.field === "standby" ? qsTr("10 min") : form.field === "aam" ? qsTr("Quieter") : qsTr("128") }
                    Item { Layout.fillWidth: true }
                    Label { text: form.field === "standby" ? qsTr("5 h 30 min") : form.field === "aam" ? qsTr("Faster") : qsTr("APM off") }
                }
            }
            Note {
                visible: form.field === "cache"
                text: form.drive.cacheEnabled ? qsTr("Currently enabled on the drive.") : qsTr("Currently disabled on the drive.")
            }
            Note { text: form.explanation }
            Note {
                visible: form.stale
                color: form.app.ink.negative
                opacity: 1
                text: qsTr("Settings changed elsewhere. Reopen Drive Settings to see the new values.")
            }
        }
    }
    footer: RowLayout {
        Item { Layout.fillWidth: true }
        Button {
            objectName: "settingsCancel"
            text: qsTr("Cancel")
            icon.name: "dialog-cancel"
            Layout.bottomMargin: 12
            onClicked: form.close()
        }
        Button {
            objectName: "settingsApply"
            text: qsTr("Apply")
            icon.name: "dialog-ok-apply"
            Layout.rightMargin: 12
            Layout.bottomMargin: 12
            enabled: form.changed && !form.stale && !form.app.busyFor(form.drive)
            onClicked: form.apply()
        }
    }
}
