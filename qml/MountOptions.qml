pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

ColumnLayout {
    id: editor
    required property var form
    required property string newLabel
    Layout.fillWidth: true
    spacing: 8
    readonly property bool creating: form.creating
    readonly property bool eligible: creating && !form.portable && !form.physicalDrive.file
        && !form.physicalDrive.optical && ["ext4","btrfs"].includes(form.selectedFilesystem)
    visible: form.op === "fstab" || eligible
    readonly property var volume: form.v
    property var entries: []
    property var saved: null
    readonly property bool configured: !!saved && (!saved.options?.split(",").includes("noauto")
        || saved.options?.split(",").includes("x-systemd.automount"))
    readonly property bool passwordMount: creating && form.encrypting && form.encryptionDialog.mode === "password"
    readonly property bool active: enable.checked && (eligible || form.op === "fstab")
    readonly property bool separateNames: !!maker && maker !== modelFolder
    readonly property bool chooseHardwareName: creating && active && !pathName(label) && separateNames
    readonly property bool useManufacturer: separateNames && (!chooseHardwareName || naming.currentIndex !== 1)
    readonly property string directory: creating
        ? (available(label) || available(useManufacturer ? maker : modelFolder)) : (selectedPoint?.dir || "")
    readonly property var selectedPoint: points[point.currentIndex]
    readonly property string source: creating ? (passwordMount ? "mapper" : "auto") : (selectedPoint?.source || "")
    readonly property string filesystem: saved?.type || "auto"
    readonly property string label: creating ? newLabel : (volume.label || "")
    function compactModel(name) {
        const compact = (name || "").replace(/[\s\/\\\x00-\x1f\x7f-\x9f]/g, "")
        return compact === "." || compact === ".." ? "" : compact
    }
    readonly property string modelName: compactModel(form.physicalDrive.model) || compactModel(form.physicalDrive.vendor)
    readonly property string modelFolder: modelName.toLowerCase()
    readonly property string manufacturer: {
        const d = form.physicalDrive
        const vendor = (d.vendor || "").trim()
        const name = vendor && !/^(ata|nvme|generic|usb)$/i.test(vendor) ? vendor : (d.model || "").trim()
        return compactModel(name.split(/\s+/)[0])
    }
    readonly property string maker: manufacturer.toLowerCase()
    readonly property string manufacturerText: qsTr("Manufacturer (%1)").arg(form.app.ltr(manufacturer))
    readonly property string modelText: modelName ? qsTr("Model (%1)").arg(form.app.ltr(modelName)) : qsTr("Model")
    property var otherLabels: []
    property var used: new Set()
    function labelsInUse() {
        const labels = []
        for (const drive of form.app.drives) {
            for (const part of drive.volumes || []) {
                const fs = part.cleartext || part
                if (!part.free && fs.label && (creating || fs.dev !== volume.dev))
                    labels.push(fs.label.trim().toLowerCase())
            }
        }
        return labels
    }
    function pathName(name) {
        const base = name.trim().replace(/[\/\\\x00-\x1f\x7f]/g,"_")
        return base === "." || base === ".." ? "" : base
    }
    function available(name) {
        const base = pathName(name)
        if (!base) return ""
        let candidate = base
        for (let i=2; used.has(candidate.toLowerCase()); i++) candidate = base + i
        return "/mnt/" + candidate
    }
    readonly property bool labelAutoMount: configured && !saved.multiple && !!volume.filesystem
        && !!saved.source && (saved.source.startsWith("LABEL=") || saved.source.startsWith("/dev/disk/by-label/"))
    readonly property string renamedPoint: {
        if (form.op !== "label" || !saved) return ""
        const old = saved.dir || ""
        if (!labelAutoMount || old === "/mnt/" + volume.uuid) return old
        // Only follow generated paths, including /mnt/Projects2 and the
        // manufacturer fallback for an initially unnamed filesystem.
        const base = "/mnt/" + (pathName(volume.label || "") || pathName(maker) || "drive")
        if (!old.startsWith(base) || (old !== base && !/^(?:[2-9]|[1-9][0-9]+)$/.test(old.slice(base.length))))
            return old
        const next = pathName(newLabel) || pathName(maker) || "drive"
        if ("/mnt/" + next === base || "/mnt/" + next === old) return old
        return available(next)
    }
    readonly property string renameWarning: {
        if (form.op !== "label" || !labelAutoMount) return ""
        if (renamedPoint === saved.dir)
            return qsTr("The mount path will stay at %1.").arg(form.app.ltr(renamedPoint))
        return qsTr("The mount path will change from %1 to %2 the next time you mount this partition.")
            .arg(form.app.ltr(saved.dir)).arg(form.app.ltr(renamedPoint))
    }
    readonly property string manufacturerOption: "X-flufflinux-drives.manufacturer"
    readonly property bool savedManufacturer: !!saved?.options?.split(",").includes(manufacturerOption)
    // Pair the folder with its source before adding any numeric suffix.
    // A saved entry may have a custom path or be needed to unlock the device.
    readonly property bool duplicateLabel: !!label.trim() && otherLabels.includes(label.trim().toLowerCase())
    readonly property var points: {
        if (form.op !== "fstab") return []
        const choices = []
        const mapper = saved?.source?.startsWith("/dev/mapper/") ? saved.source : ""
        const uuid = volume.uuid ? "UUID=" + volume.uuid : ""
        if (saved?.dir)
            choices.push({dir:saved.dir, source:mapper || (duplicateLabel ? uuid : saved.source), manufacturer:savedManufacturer})
        const hardware = volume.modelSource || ""
        const fallback = hardware || uuid || saved?.source || volume.dev
        function add(name, source, manufacturer = false) {
            const dir = available(name)
            if (dir && !choices.some(p => p.dir === dir))
                choices.push({dir, source:mapper || (duplicateLabel ? uuid : source), manufacturer:manufacturer && !mapper && !duplicateLabel && !!hardware})
        }
        const unique = label.trim() && !duplicateLabel && !/[\x00-\x1f\x7f]/.test(label)
        add(label, unique ? "LABEL=" + label : fallback)
        if (separateNames) add(maker, fallback, true)
        add(modelFolder, fallback)
        if (uuid) add(volume.uuid, uuid)
        return choices
    }
    function internalFlag(flag) {
        return flag === "x-flufflinux-drives" || flag.startsWith("X-flufflinux-drives.")
            || flag.startsWith("x-udisks-")
    }
    readonly property var baseOptions: {
        if (saved) {
            const opts = (saved.options || "defaults").split(",")
            return configured ? opts : opts.filter(t => !["auto","noauto","x-systemd.automount"].includes(t))
        }
        const defaults = form.physicalDrive.autoMountFlags
        const kind = creating ? form.selectedFilesystem : volume.fs
        if (defaults) return (kind === "btrfs" ? defaults.btrfs : defaults.standard).split(",")
        return [volume.mountDefaults,"nosuid","nodev","nofail","x-gvfs-show"].filter(Boolean)
    }
    readonly property string initialFlags: baseOptions.filter(o => !internalFlag(o)).join(",") || "defaults"
    readonly property string editedFlags: flags.text || "defaults"
    readonly property bool flagsChanged: active && editedFlags !== initialFlags
    readonly property string flagsIssue: {
        if (!flagsChanged) return ""
        const items = editedFlags.split(",")
        if (items.some(o => !o || /[\s\x00-\x1f\x7f-\x9f]/.test(o)))
            return qsTr("Separate mount flags with commas and no spaces.")
        if (items.some(internalFlag))
            return qsTr("Drives manages internal mount flags automatically.")
        if (items.includes("noauto") && (creating || !items.includes("x-systemd.automount")))
            return qsTr("Turn off Auto mount to disable mounting at startup.")
        return ""
    }
    function resetFlags() {
        flags.deselect()
        flags.text = initialFlags
        flags.cursorPosition = 0
    }
    onInitialFlagsChanged: resetFlags()
    readonly property string options: {
        if (!active && saved) {
            if (!configured) return saved.options || "defaults"
            return baseOptions.filter(t => !["auto","noauto","x-systemd.automount"].includes(t)).concat("noauto").join(",")
        }
        let opts = flagsChanged ? editedFlags.split(",").concat(baseOptions.filter(internalFlag)) : baseOptions.slice()
        if (active && !!selectedPoint?.manufacturer !== savedManufacturer) {
            if (selectedPoint?.manufacturer) opts.push(manufacturerOption)
            else opts = opts.filter(t => t !== manufacturerOption)
        }
        return opts.join(",") || "defaults"
    }
    readonly property bool unchanged: active === configured && (!active ||
        (directory === saved?.dir && source === saved?.source && !flagsChanged))
    readonly property string issue: {
        if (volume.ambiguousMount && (form.op === "fstab" || form.op === "label"))
            return qsTr("Drives cannot tell which partition owns this mount point. Disconnect the other drives with the same label first.")
        if (active && duplicateLabel && !creating && !source)
            return qsTr("This partition needs a unique filesystem UUID for auto mount.")
        if (form.op === "label" && volume.fstab?.multiple) {
            if (!entries.length || entries.some(e => !e.source || e.source.startsWith("LABEL=")
                    || e.source.startsWith("/dev/disk/by-label/")))
                return qsTr("Change label-based mount entries to use the UUID before renaming this filesystem.")
            return ""
        }
        if (form.op === "fstab" && volume.fstab?.multiple &&
                (!saved?.dir || entries.filter(e => e.dir === saved.dir).length !== 1))
            return qsTr("More than one entry uses this mount point. Choose a different entry.")
        if (active && !creating && (!directory || !source)) return qsTr("Choose a mount point.")
        return flagsIssue
    }
    function reset() {
        naming.currentIndex = 0
        entries = creating ? [] : volume.fstab?.entries || []
        otherLabels = labelsInUse()
        used = new Set(form.app.mountNames.concat(otherLabels, entries.filter(e => e.dir.startsWith("/mnt/"))
                       .map(e => e.dir.slice(5).toLowerCase())))
        const current = Math.max(0, entries.findIndex(e => e.dir === volume.mount))
        entry.currentIndex = current
        selectEntry(current)
    }
    function selectEntry(index) {
        saved = creating ? null : entries[index] || volume.fstab || null
        enable.checked = creating || configured
        point.currentIndex = 0
        disclosure.checked = false
        resetFlags()
    }
    GridLayout {
        id: fields
        readonly property bool multiple: form.op === "fstab" && editor.entries.length > 1
        readonly property bool editing: editor.active && !editor.creating
        Layout.fillWidth: true
        columns: 2
        columnSpacing: 12
        rowSpacing: 8
        Label { visible: fields.multiple; text: qsTr("Saved Mount:") }
        DriveComboBox {
            id: entry
            visible: fields.multiple
            objectName: "savedMount"
            Accessible.name: qsTr("Saved Mount")
            Layout.fillWidth: true
            Layout.minimumWidth: 0
            LayoutMirroring.enabled: false
            model: editor.entries.map(e => e.dir)
            displayText: editor.form.app.ltr(currentText)
            onActivated: index => editor.selectEntry(index)
        }
        CheckBox {
            id: enable
            Layout.columnSpan: editor.chooseHardwareName ? 1 : 2
            Layout.minimumHeight: editor.creating && editor.separateNames ? naming.implicitHeight : implicitHeight
            objectName: "autoMount"
            text: qsTr("Auto mount")
        }
        DriveComboBox {
            id: naming
            objectName: "autoMountNaming"
            visible: editor.chooseHardwareName
            Accessible.name: qsTr("Name the mount point and identify the partition by")
            Layout.fillWidth: true
            Layout.minimumWidth: 0
            model: [editor.manufacturerText, editor.modelText]
        }
        Label { visible: fields.editing; text: qsTr("Mount Point:") }
        DriveComboBox {
            id: point
            visible: fields.editing
            objectName: "mountPoint"
            Accessible.name: qsTr("Mount Point")
            Layout.fillWidth: true
            Layout.minimumWidth: 0
            LayoutMirroring.enabled: false
            model: editor.points.map(p => p.dir)
            displayText: editor.form.app.ltr(currentText)
        }
    }
    AbstractButton {
        id: disclosure
        objectName: "mountFlagsDisclosure"
        visible: editor.active
        text: qsTr("Mount flags")
        checkable: true
        hoverEnabled: true
        Layout.alignment: Qt.AlignLeft
        implicitHeight: 26
        contentItem: RowLayout {
            spacing: 5
            Kirigami.Icon {
                Layout.preferredWidth: 16
                Layout.preferredHeight: 16
                source: disclosure.checked ? "arrow-down" : editor.form.app.rtl ? "arrow-left" : "arrow-right"
                isMask: true
                color: editor.form.palette.windowText
            }
            Label {
                text: disclosure.text
                font.underline: disclosure.visualFocus || disclosure.hovered
            }
        }
    }
    TextArea {
        id: flags
        objectName: "mountFlags"
        visible: disclosure.visible && disclosure.checked
        Accessible.name: disclosure.text
        Layout.fillWidth: true
        Layout.minimumWidth: 0
        LayoutMirroring.enabled: false
        horizontalAlignment: TextEdit.AlignLeft
        textFormat: TextEdit.PlainText
        wrapMode: TextEdit.Wrap
        selectByMouse: true
        placeholderText: "defaults"
        onActiveFocusChanged: if (activeFocus) editor.form.revealField(this)
    }
    Label {
        visible: editor.creating && !!text
        text: editor.flagsIssue
        color: editor.form.app.ink.negative
        Layout.fillWidth: true
        wrapMode: Text.Wrap
    }
    Label {
        visible: editor.active && editor.passwordMount
        text: qsTr("You’ll be asked for the password at startup.")
        Layout.fillWidth: true
        wrapMode: Text.Wrap
    }
}
