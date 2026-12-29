pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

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
        ? (available(label) || available(useManufacturer ? maker : modelFolder)) : point.currentText
    readonly property var selectedId: identifiers[identity.currentIndex]
    readonly property string source: creating ? (passwordMount ? "mapper" : "auto") : selectedId?.source || ""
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
    readonly property var points: {
        if (form.op !== "fstab") return []
        const names = [saved?.dir, available(label), available(maker), available(modelFolder)]
        if (volume.uuid) names.push(available(volume.uuid))
        return names.filter((p,i) => p && names.indexOf(p) === i)
    }
    // Both hardware names refer to the same unique by-id link. Remember
    // which one was chosen without using a vendor name as a device path.
    readonly property string manufacturerOption: "X-flufflinux-drives.manufacturer"
    readonly property bool savedManufacturer: !!saved?.options?.split(",").includes(manufacturerOption)
    readonly property var identifiers: {
        if (form.op !== "fstab") return []
        const unique = label.trim() && !otherLabels.includes(label.trim().toLowerCase()) && !/[\x00-\x1f\x7f]/.test(label)
        const ids = []
        if (unique) ids.push({source:"LABEL=" + label})
        const hardware = volume.modelSource
        if (hardware) {
            if (separateNames)
                ids.push({source:hardware, manufacturer:true, text:manufacturerText})
            ids.push({source:hardware, text:modelText})
        }
        if (volume.uuid) ids.push({source:"UUID=" + volume.uuid})
        if (saved?.source && !ids.some(id => id.source === saved.source)) ids.unshift({source:saved.source})
        if (!ids.length && volume.dev) ids.push({source:volume.dev})
        return ids
    }
    readonly property string options: {
        let opts = saved ? (saved.options || "defaults").split(",")
                         : [volume.mountDefaults,"nosuid","nodev","nofail","x-gvfs-show"].filter(Boolean)
        if (saved && active !== configured) {
            opts = opts.filter(t => !["auto","noauto","x-systemd.automount"].includes(t))
            if (!active) opts.push("noauto")
        }
        if (active && !!selectedId?.manufacturer !== savedManufacturer) {
            if (selectedId?.manufacturer) opts.push(manufacturerOption)
            else opts = opts.filter(t => t !== manufacturerOption)
        }
        return opts.join(",") || "defaults"
    }
    readonly property bool unchanged: active === configured && (!active ||
        (directory === saved?.dir && identity.currentIndex === savedIndex))
    readonly property string issue: {
        if (form.op === "label" && volume.fstab?.multiple) {
            if (!entries.length || entries.some(e => !e.source || e.source.startsWith("LABEL=")
                    || e.source.startsWith("/dev/disk/by-label/")))
                return qsTr("Change label-based mount entries to use the UUID before renaming this filesystem.")
            return ""
        }
        if (form.op === "fstab" && volume.fstab?.multiple &&
                (!saved?.dir || entries.filter(e => e.dir === saved.dir).length !== 1))
            return qsTr("More than one entry uses this mount point. Choose a different entry.")
        if (active && !creating && (!directory || !source)) return qsTr("Choose a mount point and device identifier.")
        return ""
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
    readonly property int savedIndex: {
        if (!saved) return 0
        const index = identifiers.findIndex(id => id.source === saved.source && !!id.manufacturer === savedManufacturer)
        return index >= 0 ? index : Math.max(0, identifiers.findIndex(id => id.source === saved.source))
    }
    function selectEntry(index) {
        saved = creating ? null : entries[index] || volume.fstab || null
        enable.checked = creating || configured
        point.currentIndex = 0
        identity.currentIndex = savedIndex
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
            model: editor.points
        }
        Label { visible: fields.editing; text: qsTr("Identify As:") }
        DriveComboBox {
            id: identity
            visible: fields.editing
            objectName: "mountSource"
            Accessible.name: qsTr("Identify As")
            Layout.fillWidth: true
            Layout.minimumWidth: 0
            LayoutMirroring.enabled: false
            model: editor.identifiers.map(id => id.text || id.source)
        }
    }
    Label {
        visible: editor.active && editor.passwordMount
        text: qsTr("You’ll be asked for the password at startup.")
        Layout.fillWidth: true
        wrapMode: Text.Wrap
    }
}
