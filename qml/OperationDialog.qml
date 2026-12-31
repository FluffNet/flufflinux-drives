pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls
import QtQuick.Dialogs as Dialogs
import QtCore
import org.kde.kirigami as Kirigami

DriveDialog {
    id: form
    palette.window: Kirigami.Theme.backgroundColor
    palette.windowText: Kirigami.Theme.textColor
    palette.text: Kirigami.Theme.textColor
    required property var app
    owner: app
    property string op: ""
    property var tools: []
    property var partition: ({})
    readonly property var pages: {
        const groups = []
        for (const item of tools) {
            const last = groups[groups.length - 1]
            if (last && last.title === item.group) last.actions.push(item)
            else groups.push({title:item.group, actions:[item]})
        }
        return groups
    }
    function selectPage() {
        const group = pages[tabs.currentIndex]
        if (!group) return
        // Replacing the tabs can move the index through unrelated tools.
        toolTabs.switchingPage = true
        toolTabs.actions = group.actions
        toolTabs.currentIndex = 0
        toolTabs.switchingPage = false
        chooseTool(group.actions[0].op)
    }
    readonly property bool settingsMode: tools.length > 0
    property real settingsBodyHeight: 0
    readonly property var tool: tools.find(item => item.op === op)
    readonly property bool blocked: settingsMode && !tool?.enabled
    readonly property var toolTitles: ({
        type:qsTr("Partition Type"), flags:qsTr("Partition Flags"),
        label:qsTr("Filesystem Label"), check:qsTr("Check Filesystem"),
        repair:qsTr("Check and Repair Filesystem"), ownership:qsTr("Take Ownership"), fstab:qsTr("Mount Options"),
        decrypt:qsTr("Decrypt Partition"), encrypt:qsTr("Encrypt Partition"), passphrase:qsTr("Change Passphrase"),
        crypttab:qsTr("Unlock Options")
    })
    readonly property string actionTitle: settingsMode ? toolTitles[op] || "" : title
    readonly property string unavailable: {
        if (!blocked) return ""
        if (v.system || needsRecoverySession) return qsTr("Your system is using this partition. To make changes, restart in a recovery environment or a Fluff Linux Live session.")
        if (v.mount && op === "repair") return qsTr("Unmount this partition to check and repair filesystem errors.")
        if (v.mount && op === "check") return qsTr("Unmount this partition to check for filesystem errors.")
        if (op === "encrypt" && v.size < tool?.minMiB * 1024 ** 2) return qsTr("Encryption requires at least %1 MiB.").arg(tool.minMiB)
        if (op === "decrypt" && (v.crypttab?.multiple || v.crypttab?.keyfile)) return qsTr("Review this partition’s custom unlock settings before removing encryption.")
        if (op === "encrypt" && v.crypttab) return qsTr("This partition already has an encryption configuration.")
        if (op !== "check" && (v.ro || d.ro)) return qsTr("This partition is read only.")
        if ((op === "type" || op === "flags") && v.mount && !v.unlocked)
            return qsTr("Unmount this partition to make changes.")
        return usageHint(v)
    }
    function usageHint(volume) {
        if (volume.unlocked) return qsTr("Unmount and lock this partition before using this tool.")
        if (volume.active) return qsTr("Turn off swap before using this tool.")
        if (volume.mount) return qsTr("Unmount this partition before using this tool.")
        return qsTr("This partition is in use.")
    }
    readonly property var questions: ({
        type:qsTr("Change the partition type?"), flags:qsTr("Change the partition flags?"),
        ownership:qsTr("Take ownership of this filesystem?"),
        crypttab:remove.checked ? qsTr("Remove these unlock settings?") : qsTr("Save these unlock settings?")
    })
    readonly property string gptLabel: op === "label" && physicalDrive.table === "gpt" && partition.number
        ? (partition.name || "").trim() : ""
    readonly property string inputIssue: {
        if (!settingsMode || blocked) return ""
        const text = label.text
        if (gptLabel && text.length > 36)
            return qsTr("The GPT partition label is too long. Use a shorter name.")
        if (op === "label" && ["vfat","exfat"].includes(v.fs) && text.length > 11)
            return qsTr("Use up to 11 characters for the label.")
        if (op === "type" && !text) return qsTr("Enter a partition type.")
        if (op === "type" && d.table === "gpt" && !/^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i.test(text))
            return qsTr("Enter a valid GPT type identifier.")
        if (op === "type" && d.table === "dos" && !/^0x[0-9a-f]{2}$/i.test(text))
            return qsTr("Enter a type code such as 0x83.")
        if (op === "flags" && metadata.rawFlags && (!/^(0|[1-9][0-9]{0,19})$/.test(text)
                || (text.length === 20 && text > "18446744073709551615")))
            return qsTr("Enter a valid unsigned 64-bit number.")
        if (op === "fstab" || (op === "label" && (v.fstab?.multiple || v.ambiguousMount))) return mount.issue
        if (config && v[op]?.keyfile) return qsTr("This entry uses a managed key file and must be edited manually.")
        if (config && !remove.checked) {
            if (!v.uuid) return qsTr("This partition has no UUID.")
            if (!text || !options.text || /\s/.test(text + options.text)) return qsTr("Fill in both fields without spaces.")
            if (op === "crypttab" && text.includes("/")) return qsTr("The mapping name cannot contain a slash.")
        }
        return ""
    }
    readonly property bool unchanged: {
        switch (op) {
        case "label": return label.text === (v.label || "")
        case "type": return label.text.toLowerCase() === (v.partType || "").toLowerCase()
        case "flags": return metadata.rawFlags ? label.text === (v.flags || "0") : !Object.keys(metadata.changes).length
        case "resize": return partitionBytes === v.size
        case "fstab": return mount.unchanged
        case "crypttab":
            return !!v[op] && !remove.checked && label.text === v.crypttab.name
                    && options.text === v[op].options
        default: return false
        }
    }
    property var d: ({})
    property var physicalDrive: ({})
    property var v: ({})
    property bool whole: false
    readonly property string path: (v.free ? d.dev : v.dev) || ""
    readonly property bool destructive: ["delete","format","initialize","restore","resize","type","flags","ownership","crypttab","decrypt"].includes(op)
    readonly property bool creating: op === "create"
    readonly property string selectedFilesystem: kind.currentValue || ""
    readonly property bool formatting: formattingPartition || creating
    readonly property bool formattingPartition: op === "format"
    readonly property bool resizing: op === "resize"
    readonly property bool newImage: op === "newImage"
    readonly property bool attaching: op === "attach"
    readonly property bool loopImage: newImage || attaching
    readonly property bool detaching: op === "detach"
    readonly property bool imageHeader: loopImage || detaching
    readonly property string detachIssue: {
        if (!detaching) return ""
        const image = app.currentDrive(d)
        if (!image.busy) return ""
        const busy = image.volumes.filter(volume => volume.busy)
        if (!busy.length) return usageHint(image)
        return busy.map(volume => app.ltr(volume.dev) + "  " + usageHint(volume)).join("\n")
    }
    readonly property string imageName: loopImage ? backupPath(filePath.text).split("/").pop() : ""
    readonly property bool inspecting: applyingImage || loopImage
    readonly property bool sizing: creating || resizing || newImage
    readonly property real minimumMiB: resizing ? v.resize?.min || 1 : 1
    readonly property real maximumMiB: newImage ? imageInfo?.availableMiB || 0
        : resizing ? v.resize?.max || 0 : Math.floor((v.size || 0) / 1048576)
    readonly property bool sizeReady: !newImage || maximumMiB >= minimumMiB
    readonly property int largestUnit: maximumMiB >= 1048576 ? 2 : maximumMiB >= 1024 ? 1 : 0
    readonly property real partitionBytes: sizing ? createSize.mib * 1048576 : v.size || 0
    readonly property bool validSize: !sizing || (createSize.mib >= minimumMiB && createSize.mib <= maximumMiB)
    readonly property var resizeParts: {
        if (!resizing || !d.volumes) return []
        const parts = d.volumes.slice()
        const i = parts.findIndex(p => p.key === v.key)
        if (i < 0 || !validSize || unchanged) return parts
        const gap = parts[i + 1]?.free ? parts[i + 1] : null
        const remaining = v.size + (gap?.size || 0) - partitionBytes
        parts[i] = Object.assign({}, v, {size: partitionBytes})
        if (gap) parts.splice(i + 1, 1)
        if (remaining > 0)
            parts.splice(i + 1, 0, {key:"resizeGap", free:true, size:remaining,
                                    offset:(v.offset || 0) + partitionBytes})
        return parts
    }
    // 32 GiB is a default for portable media. FAT32 availability depends on the sector size.
    readonly property bool preferExfat: portable && partitionBytes > 32 * 1024 ** 3
    // Rebuild the menu only when a size limit is crossed during a drag.
    readonly property int formatRange: !validSize ? -1 : (partitionBytes >= d.fat32Min ? 1 : 0)
        + (partitionBytes > d.fat32Max ? 2 : 0) + (partitionBytes >= d.btrfsMin ? 4 : 0)
        + (preferExfat ? 8 : 0)
    onFormatRangeChanged: if (creating && visible && validSize) setupFormats()
    property string chosenFormat: ""
    readonly property bool initializing: op === "initialize"
    readonly property bool canOverwrite: formattingPartition || initializing
    readonly property bool deleting: op === "delete"
    readonly property bool unlocking: op === "mount"
    readonly property bool unmounting: op === "unmount"
    readonly property bool converting: op === "encrypt"
    readonly property bool decrypting: op === "decrypt" || op === "decryptKey"
    readonly property bool askKey: op === "decryptKey"
    property bool invalidKey: false
    readonly property bool needsRecoverySession: converting && (!!v.system || v.mount === "/")
    readonly property bool applyingImage: op === "restore"
    readonly property bool imageReady: !!imageInfo?.identity && !imageIssue && !!path && !!v.size
        && !v.busy && !v.free && !v.container && !v.ro && !d.ro && !v.system
    function backupPath(path) {
        if (!saving || !path.startsWith("/") || path.endsWith("/")) return path
        if (newImage) {
            const raw = path.replace(/\.xz(\.img)?$/i, "")
            return raw.toLowerCase().endsWith(".img") ? raw : raw + ".img"
        }
        if (path.toLowerCase().endsWith(".xz")) return path
        const base = path.substring(path.lastIndexOf("/") + 1)
        if (base.lastIndexOf(".") <= 0) path += ".img"
        return path + ".xz"
    }
    function backupFilename(date) {
        if (newImage) return qsTranslate("Workspace", "Disk image") + " - " + Qt.formatDate(date, "yyyy-MM-dd") + ".img"
        // The GPT name is not a filesystem label. Keep unlabeled images date-only.
        const label = (v.cleartext?.label || "").trim() || (v.label || "").trim()
        const source = whole ? app.driveModel(d) : label
        const name = source.replace(/[\u0000-\u001f\u007f\u202a-\u202e\u2066-\u2069]/g, "")
                           .replace(/[\\/:*?"<>|]+/g, "-").replace(/^[. ]+|[. ]+$/g, "").trim()
        return (name ? name + " - " : "") + Qt.formatDate(date, "yyyy-MM-dd") + ".img.xz"
    }
    function backupUrl(path) {
        if (path.startsWith("/")) {
            const target = path.endsWith("/") ? path + backupFilename(new Date()) : backupPath(path)
            return "file://" + target.split("/").map(encodeURIComponent).join("/")
        }
        const folder = chooser.currentFolder.toString()
            || StandardPaths.writableLocation(StandardPaths.HomeLocation).toString()
        const filename = path.trim() && !path.includes("/")
            ? backupPath("/" + path).slice(1) : backupFilename(new Date())
        return folder.replace(/\/$/, "") + "/" + encodeURIComponent(filename)
    }
    property int imageRequest: 0
    property var imageInfo: null
    readonly property string imageIssue: {
        if (!inspecting || !imageInfo) return ""
        if (newImage) {
            if (imageInfo.error) return qsTr("Choose a new image file")
            return sizeReady ? "" : qsTr("%1 free").arg(app.ltr(app.size(0)))
        }
        if (imageInfo.error) return app.storageMessage(imageInfo.error)
        if (!imageInfo.bytes) return qsTr("The image is empty.")
        if (attaching) {
            return imageInfo.bytes < 512 || (imageInfo.compressed && imageInfo.bytes % 512)
                ? qsTr("The image does not contain a whole number of sectors.") : ""
        }
        if (imageInfo.bytes > v.size) {
            const message = whole ? qsTr("This image is %1 too large for this drive.")
                                  : qsTr("This image is %1 too large for this partition.")
            return message.arg(app.ltr(app.size(imageInfo.bytes - v.size)))
        }
        if (imageInfo.bytes % Math.max(512, Number(d.sector) || 512))
            return qsTr("The image does not contain a whole number of sectors.")
        return ""
    }
    Timer {
        id: inspectDelay
        interval: 200
        onTriggered: if (form.visible && form.inspecting)
            form.app.backend.inspectImage(form.backupPath(filePath.text), form.imageRequest, form.newImage)
    }
    // Schedule the next check only after the last one returns. Path edits
    // invalidate outstanding requests without blocking the UI on slow mounts.
    Timer {
        id: refreshSpace
        interval: 4000
        onTriggered: if (form.visible && form.newImage) {
            ++form.imageRequest
            form.app.backend.inspectImage(form.backupPath(filePath.text), form.imageRequest, true)
        }
    }
    Connections {
        target: form.app.backend
        ignoreUnknownSignals: true
        function onImageInspected(request, result) {
            if (!form.visible || !form.inspecting || request !== form.imageRequest) return
            const firstCheck = !form.sizeReady
            form.imageInfo = JSON.parse(result)
            if (!form.newImage) return
            if (firstCheck && form.sizeReady) {
                sizeUnit.currentIndex = Math.min(form.largestUnit, 1)
                createSize.showMiB(Math.min(form.maximumMiB, createSize.mib || 1024))
            }
            refreshSpace.restart()
        }
    }
    readonly property bool imaging: applyingImage || op === "backup"
    readonly property bool tracksPartition: resizing || decrypting || settingsMode || unmounting || (imaging && !whole)
    readonly property bool partitionTarget: tracksPartition || deleting || formattingPartition || unlocking || converting
    readonly property bool targetHeader: imageHeader || initializing || partitionTarget || creating || imaging
    readonly property bool inlineConfirmation: {
        if (blocked) return false
        if (op === "label") return mount.labelAutoMount && !unchanged
        if (converting) return !needsRecoverySession
        return settingsMode ? destructive : resizing || initializing || deleting || formattingPartition || applyingImage
    }
    readonly property bool typedConfirmation: !settingsMode && destructive && !inlineConfirmation
    readonly property bool config: op === "crypttab"
    readonly property bool passwords: op === "passphrase"
    readonly property bool encrypting: (formatting || converting) && encryption.mode !== "off"
    function isPortable(drive) {
        return !!drive.removable || ["usb","usb_hdd","sd","removable"].includes(drive.mediaType)
            || ["usb","firewire","thunderbolt"].includes(drive.bus)
    }
    readonly property bool portable: isPortable(d)
    readonly property alias encryptionDialog: encryption
    readonly property bool picking: imaging || loopImage
    readonly property bool saving: ["newImage","backup"].includes(op)
    readonly property string partitionWarning: qsTr("All files on this partition will be removed.")
    readonly property string formatIssue: {
        if (!sizeReady || (!formatting && !sizing)) return ""
        if (!validSize) return qsTr("Enter a size between %1 and %2.")
            .arg(app.ltr(createSize.sizeText(minimumMiB) + " " + sizeUnit.currentText))
            .arg(app.ltr(createSize.sizeText(maximumMiB) + " " + sizeUnit.currentText))
        if (resizing || newImage) return ""
        const fs = kind.currentValue
        if (!fs) return qsTr("Choose a filesystem.")
        if (encrypting) {
            const usable = partitionBytes - 16 * 1024 ** 2
            if (usable <= 0) return qsTr("This partition is too small for LUKS2 encryption.")
            if (fs === "btrfs" && usable < d.btrfsMin)
                return qsTr("This partition is too small for encrypted BTRFS.")
            if (fs === "vfat" && partitionBytes >= d.fat32Min && usable < d.fat32Min)
                return qsTr("This partition is too small for encrypted FAT32.")
        }
        if (["vfat","exfat"].includes(fs) && label.length > 11)
            return qsTr("Use up to 11 characters for the name.")
        return ""
    }
    readonly property bool portableData: ["vfat","exfat","ntfs"].includes(v.fs)
    readonly property var descriptions: ({
        decrypt: v.cleartext?.mount
            ? qsTr("This removes encryption and keeps your files. Close open files first. Drives will unmount the partition before decryption.")
            : qsTr("This removes encryption and keeps your files."),
        encrypt: portableData
            ? qsTr("Windows and macOS need additional software to unlock this LUKS2 partition.")
            : v.fs === "xfs" ? qsTr("Encryption may need to shrink XFS. Shrinking is experimental and requires free space in the last allocation group.") : "",
        label: qsTr("This is the name shown in the file manager when you mount the partition."),
        check: qsTr("Scan the filesystem for errors without changing any files."),
        crypttab: qsTr("This changes /etc/crypttab. The system will prompt for the passphrase at startup."),
        type: qsTr("This changes how the partition is identified. The filesystem stays the same."),
        ownership: qsTr("Set your account as the owner of the filesystem’s top-level folder."),
        repair: qsTr("Drives will check this partition for errors and try to fix any it finds."),
        passphrase: qsTr("Enter the current passphrase and a new one for this encrypted partition.")
    })
    font.pixelSize: app.bodyPixels
    width: Math.min(app.scaled(resizing ? 612 : settingsMode ? 564 : targetHeader ? 520 : 490), app.width - 28)
    readonly property real heightLimit: app.height - 32
    height: Math.min(heightLimit, implicitHeight)

    function resetAnswer() {
        if ((inlineConfirmation || op === "label") && visible) confirmNo.checked = true
    }
    function setupFormats() {
        // Keep this selection stable when a background scan updates app.formats.
        if (!formatting) return
        formatChoices.clear()
        const aboveFatLimit = partitionBytes > d.fat32Max
        const groups = [
            [qsTr("Linux filesystems"), ["btrfs","ext4","xfs","ext3","ext2"]],
            [qsTr("Cross-platform filesystems"), ["vfat","exfat"]],
            [qsTr("Windows Filesystem"), ["ntfs"]],
            [qsTr("Other"), ["swap","empty"]]
        ]
        const names = {btrfs:"BTRFS", vfat:partitionBytes >= d.fat32Min ? "FAT32" : "FAT",
            exfat:"exFAT", ntfs:"NTFS", xfs:"XFS", swap:qsTr("Swap"), empty:qsTr("No filesystem")}
        for (const [category, codes] of groups) {
            let first = true
            for (const code of codes) {
                if (!app.formats.includes(code) || (code === "vfat" && aboveFatLimit)
                        || (code === "btrfs" && partitionBytes < d.btrfsMin)) continue
                formatChoices.append({code:code, name:names[code] || code, category:category, heading:first})
                first = false
            }
        }
        const defaults = portable
            ? (preferExfat ? ["exfat","vfat","ntfs"] : ["vfat","exfat"])
            : ["btrfs","ext4"]
        const preferred = [chosenFormat, ...defaults].find(code => kind.indexOfValue(code) >= 0)
        kind.currentIndex = preferred ? kind.indexOfValue(preferred)
            : (kind.count && !["swap","empty"].includes(kind.valueAt(0)) ? 0 : -1)
    }
    function partitionQuestion() {
        if (!kind.currentValue) return qsTr("Format this partition?")
        if (kind.currentValue === "empty") return qsTr("Remove the filesystem from this partition?")
        const name = app.ltr(kind.currentText)
        return encrypting ? qsTr("Format this partition as %1 with LUKS2 encryption?").arg(name)
                                  : qsTr("Format this partition as %1?").arg(name)
    }
    function matchesSelection(drives) {
        const drive = drives.find(item => item.id === physicalDrive.id && item.token === physicalDrive.token)
        const part = drive?.volumes?.find(item => item.key === partition.key)
        return !!part && app.disk.id === physicalDrive.id && app.vol.key === partition.key
            && part.cleartext?.id === partition.cleartext?.id && part.cleartext?.token === partition.cleartext?.token
    }
    function beginSettings(available) {
        tools = available
        physicalDrive = app.disk
        partition = app.vol
        title = qsTr("Partition Settings")
        // The tools share an editor. Measure only the available pages, before
        // the user can edit anything, then initialize the first page normally.
        let tallest = 0
        for (const group of pages) {
            toolTabs.actions = group.actions
            for (const item of group.actions) {
                prepare(item.op, false)
                tallest = Math.max(tallest, pageHeight(fields))
            }
        }
        settingsBodyHeight = tallest * app.basePixels / app.bodyPixels
        tabs.currentIndex = 0
        selectPage()
        open()
    }
    function chooseTool(operation) {
        if (app.working || !tools.some(item => item.op === operation) || (visible && op === operation)) return
        if (!matchesSelection(app.drives)) { close(); return }
        prepare(operation, false)
    }
    function begin(operation, caption, onDisk) {
        tools = []
        partition = onDisk ? ({}) : app.vol
        physicalDrive = app.disk
        title = caption
        prepare(operation, onDisk)
        open()
    }
    function requestDecryptKey(incorrect) {
        begin("decryptKey", qsTr("Decrypt Partition"), false)
        invalidKey = incorrect
        // Without TPM we switch directly from the open settings dialog.
        if (opened) password.forceActiveFocus()
    }
    function prepare(operation, onDisk) {
        inspectDelay.stop()
        refreshSpace.stop()
        ++imageRequest
        imageInfo = null
        invalidKey = false
        op = operation
        whole = onDisk
        const mapped = whole ? null : app.filesystemTarget(operation)
        d = mapped || physicalDrive
        v = whole ? d : (mapped || app.vol)
        filePath.clear()
        password.clear(); replacement.clear(); repeated.clear(); confirmation.clear()
        encryption.clearSettings()
        erase.checked = recursive.checked = remove.checked = false
        readonlyBox.rawReadOnly = true
        chosenFormat = ""
        if (sizing) {
            sizeUnit.currentIndex = 0
            createSize.showMiB(newImage ? 0 : resizing ? Math.floor(v.size / 1048576) : maximumMiB)
        }
        setupFormats()
        gpt.checked = true
        confirmNo.checked = true
        label.text = (op === "type" ? v.partType : op === "flags" ? (v.flags || "0")
            : (op === "label" || formattingPartition) ? v.label
            : op === "crypttab" ? (v.crypttab?.name || "luks-" + v.uuid) : "") || ""
        options.text = op === "crypttab" ? (v.crypttab?.options ?? "luks,nofail") : ""
        if (op === "fstab" || op === "label" || creating) mount.reset()
        if (op === "type" || op === "flags") metadata.reset()
        scroll.contentY = 0
    }
    onOpened: {
        if (initializing) gpt.forceActiveFocus()
        else if (unlocking || askKey) password.forceActiveFocus()
        else if (converting && !needsRecoverySession) encryptionOption.forceActiveFocus()
        else if (loopImage) filePath.forceActiveFocus()
        else if (sizing) sizeSlider.forceActiveFocus()
        else if (formattingPartition) kind.forceActiveFocus()
        else if (deleting) confirmNo.forceActiveFocus()
        else if (imaging) filePath.forceActiveFocus()
    }
    onAboutToHide: {
        app.cancelDeferred(form)
        inspectDelay.stop()
        refreshSpace.stop()
        ++imageRequest
        if (chooser.visible) chooser.close()
        encryption.clearSettings()
    }
    onClosed: { password.clear(); replacement.clear(); repeated.clear(); confirmation.clear() }
    function perform() {
        if (!opened || needsRecoverySession || !apply.enabled || blocked) return
        if (tracksPartition && !matchesSelection(app.drives)) { close(); return }
        if (app.deferUntilScanned(form, () => form.perform())) return
        if (op === "decrypt" && !app.backend.tpmAvailable()) {
            requestDecryptKey(false)
            return
        }
        if (decrypting) {
            if (app.submit({op:"decrypt",disk:d.id,key:v.key,token:d.token,confirm:path,
                    mappingId:v.cleartext?.id,mappingToken:v.cleartext?.token,
                    password:askKey ? password.text : ""},qsTr("Decrypt Partition"))) {
                password.clear()
                close()
            }
            return
        }
        if (unlocking) {
            if (app.submit({op:"mount", disk:d.id, key:v.key, token:d.token, password:password.text}, title)) {
                password.clear()
                close()
            }
            return
        }
        if (converting) {
            if (app.submit({op:"encrypt", disk:d.id, key:v.key, token:d.token, confirm:path,
                    encrypt:true,
                    encryptionMode:encryption.mode, newPassword:encryption.key, repeat:encryption.key},actionTitle))
                close()
            return
        }
        if (detaching) {
            if (app.submit({op, disk:d.id, token:d.token, whole:true}, actionTitle)) close()
            return
        }
        if (loopImage) {
            const request = {op, file:backupPath(filePath.text)}
            if (newImage) request.mib = createSize.mib
            else Object.assign(request, {imageIdentity:imageInfo.identity, readOnly:!!imageInfo.compressed || readonlyBox.checked})
            if (app.submit(request, actionTitle)) close()
            return
        }
        let payload = {op:op,disk:d.id,key:v.key,whole:whole,token:d.token,
            confirm:inlineConfirmation || creating || ["fstab","label","repair"].includes(op) ? path : confirmation.text,
            file:backupPath(filePath.text),kind:initializing ? tableGroup.checkedButton.scheme : kind.currentValue,
            label:label.visible || op === "type" ? label.text : "",mib:sizing ? createSize.mib : Math.floor((v.size || 0) / 1048576),
            password:password.text,newPassword:encrypting ? encryption.key : replacement.text,
            repeat:encrypting ? encryption.key : repeated.text,encrypt:encrypting,encryptionMode:encryption.mode,
            recursive:recursive.checked,options:options.text,remove:remove.checked}
        if (op === "label" && v.fstab) payload.mountPoint = mount.renamedPoint
        if (op === "label" && partition.cleartext) payload.backingToken = physicalDrive.token
        if (op === "flags" && !metadata.rawFlags) payload.flagChanges = metadata.changes
        if (op === "fstab") Object.assign(payload, {label:mount.active ? mount.directory : mount.saved.dir,
            mountEntry:mount.saved, options:mount.options,
            mountSource:mount.source,mountType:mount.filesystem})
        if (creating && mount.active) Object.assign(payload, {autoMount:true,mountPoint:mount.directory,
            mountSource:mount.source,mountByManufacturer:mount.useManufacturer})
        if (canOverwrite) payload.erase = erase.checked
        if (applyingImage) payload.imageIdentity = imageInfo.identity
        if (app.submit(payload,actionTitle)) close()
    }
    EncryptionDialog {
        id: encryption
        owner: form.contentItem
        sizeReference: form.app
        font.pixelSize: form.app.bodyPixels
        sizeFactor: form.app.bodyPixels / form.app.basePixels
        encryptionBackend: form.app.backend
        onAccepted: {
            form.resetAnswer()
            if (form.typedConfirmation) confirmation.clear()
        }
    }
    Dialogs.FileDialog {
        id: chooser
        objectName: "imageChooser"
        parentWindow: form.dialogWindow
        title: form.imaging && !form.whole
            ? (form.saving ? qsTr("Save Partition Image") : qsTr("Open Partition Image"))
            : (form.saving ? qsTr("Save Disk Image") : qsTr("Open Disk Image"))
        fileMode: form.saving ? Dialogs.FileDialog.SaveFile : Dialogs.FileDialog.OpenFile
        defaultSuffix: form.op === "backup" ? "img.xz" : form.newImage ? "img" : ""
        nameFilters: form.op === "backup"
            ? [form.whole ? qsTr("Compressed disk image (*.img.xz)") : qsTr("Compressed partition image (*.img.xz)")]
            : form.newImage ? [qsTr("Disk image (*.img)")]
            : form.attaching || form.applyingImage ? [qsTr("Disk images (*.img *.iso *.raw *.xz *.XZ)"), qsTr("All files (*)")] : []
        onAccepted: {
            const url = selectedFile.toString()
            let path = url.startsWith("file:///") ? decodeURIComponent(url.slice(7)) : ""
            // KDE can append the entire compound suffix to a name ending in .img.
            if (form.op === "backup") path = path.replace(/(\.img|\.xz)\.img\.xz$/i, "$1")
            filePath.text = form.backupPath(path)
        }
    }
    function revealField(field) {
        const top = field.mapToItem(fields, 0, 0).y
        if (top < scroll.contentY) scroll.contentY = top
        else if (top + field.height > scroll.contentY + scroll.height)
            scroll.contentY = top + field.height - scroll.height
    }
    component Field: TextField {
        Layout.fillWidth: true
        selectByMouse: true
        horizontalAlignment: TextInput.AlignLeft
        LayoutMirroring.enabled: false
        Accessible.name: placeholderText
        onActiveFocusChanged: if (activeFocus) form.revealField(this)
    }
    component SecretField: PasswordEntry {
        Layout.fillWidth: true
        selectByMouse: true
        Accessible.name: placeholderText
        onActiveFocusChanged: if (activeFocus) form.revealField(this)
    }
    component Prompt: Label {
        Layout.fillWidth: true
        horizontalAlignment: Text.AlignLeft
        wrapMode: Text.Wrap
        textFormat: Text.PlainText
    }
    ButtonGroup {
        id: tableGroup
        onCheckedButtonChanged: form.resetAnswer()
    }
    component TableChoice: RadioButton {
        id: choice
        ButtonGroup.group: tableGroup
        required property string scheme
        required property string detail
        Layout.fillWidth: true
        Layout.minimumHeight: Math.max(30, explanation.implicitHeight + 6)
        font.bold: true
        Accessible.description: detail
        Label {
            id: explanation
            anchors.left: parent.left
            anchors.leftMargin: tableChoices.descriptionOffset
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            text: choice.detail
            wrapMode: Text.Wrap
            font.bold: false
            opacity: 0.8
        }
    }
    contentItem: PaneScroll {
        id: scroll
        objectName: "dialogScroll"
        enabled: !form.app.queued(form)
        implicitWidth: 420
        implicitHeight: form.settingsMode ? form.app.scaled(form.settingsBodyHeight) + 6 : contentHeight
        contentHeight: fields.implicitHeight + 6
        ColumnLayout {
            id: fields
            // Compare against the window limit, not the changing viewport height.
            // Otherwise wrapping can toggle the gutter on every layout pass in RTL.
            width: scroll.width - (form.targetHeader && form.implicitHeight <= form.heightLimit ? 0 : 28)
            x: form.app.rtl ? scroll.width - width : 0
            spacing: 10
            RowLayout {
                visible: form.targetHeader
                spacing: 10
                DiskIcon {
                    objectName: "operationIcon"
                    inDialog: true
                    drive: form.loopImage ? ({file:true}) : form.app.currentDrive(form.physicalDrive)
                }
                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: 2
                    Prompt {
                        objectName: "targetTitle"
                        text: form.loopImage ? (form.imageName ? form.app.ltr(form.imageName) : qsTranslate("Workspace", "Disk image"))
                            : form.detaching ? form.app.ltr(form.app.title(form.d))
                            : form.partitionTarget ? form.app.partitionTitle(form.v) : form.app.title(form.d)
                        maximumLineCount: form.imageHeader ? 1 : 2147483647
                        elide: form.imageHeader ? Text.ElideMiddle : Text.ElideNone
                        wrapMode: form.imageHeader ? Text.NoWrap : Text.Wrap
                        font.bold: true
                        font.pixelSize: 17 + form.app.textGrowth
                    }
                    Prompt {
                        objectName: "targetSummary"
                        text: form.newImage ? (!form.sizeReady ? ".img" : form.app.ltr(form.app.size(form.partitionBytes))
                                + " (" + qsTr("%1 free").arg(form.app.ltr(form.app.size(form.maximumMiB * 1048576))) + ")")
                            : form.attaching ? form.app.ltr(form.imageInfo?.bytes && !form.imageIssue
                                ? form.app.size(form.imageInfo.bytes) : ".img, .img.xz, .iso, .raw")
                            : form.creating ? qsTr("%1 free").arg(form.app.ltr(form.app.size(form.v.size)))
                            : form.partitionTarget ? form.app.partitionSummary(form.v) : form.app.subtitle(form.d)
                        visible: !!text && (!form.partitionTarget || !!form.app.partitionLabel(form.v))
                        opacity: 0.9
                    }
                    Prompt {
                        objectName: "targetDevice"
                        visible: !form.loopImage
                        text: form.app.ltr(form.path)
                        opacity: 0.72
                    }
                }
            }
            TabBar {
                id: tabs
                objectName: "partitionTabs"
                Layout.fillWidth: true
                Layout.minimumWidth: 0
                visible: form.pages.length > 1
                onCurrentIndexChanged: if (form.visible && form.settingsMode) form.selectPage()
                TabButton {
                    objectName: "partitionTab0"
                    text: form.pages[0]?.title || ""
                }
                Repeater {
                    model: form.pages.slice(1)
                    TabButton {
                        required property int index
                        required property var modelData
                        objectName: "partitionTab" + (index + 1)
                        text: modelData.title
                    }
                }
            }
            Kirigami.Separator { visible: form.targetHeader && !form.deleting && form.pages.length <= 1; Layout.fillWidth: true }
            TabBar {
                id: toolTabs
                objectName: "partitionToolTabs"
                property var actions: []
                property bool switchingPage: false
                Layout.fillWidth: true
                Layout.minimumWidth: 0
                visible: form.settingsMode && actions.length > 1
                onCurrentIndexChanged: {
                    if (!switchingPage && form.visible && form.settingsMode && actions[currentIndex])
                        form.chooseTool(actions[currentIndex].op)
                }
                TabButton {
                    objectName: "tool_" + (toolTabs.actions[0]?.op || "")
                    text: toolTabs.actions[0]?.label || ""
                }
                Repeater {
                    model: toolTabs.actions.slice(1)
                    TabButton {
                        required property var modelData
                        objectName: "tool_" + modelData.op
                        text: modelData.label
                    }
                }
            }
            Prompt {
                visible: form.initializing
                text: qsTr("Partition table:")
                font.bold: true
            }
            ColumnLayout {
                id: tableChoices
                visible: form.initializing
                Layout.fillWidth: true
                spacing: 2
                readonly property int descriptionOffset: Math.max(gpt.implicitWidth, mbr.implicitWidth, none.implicitWidth) + 24
                TableChoice {
                    id: gpt
                    objectName: "tableGPT"
                    scheme: "gpt"
                    text: qsTr("GPT (Default)")
                    detail: qsTr("Recommended for modern systems")
                }
                TableChoice {
                    id: mbr
                    objectName: "tableMBR"
                    // UDisks calls the MBR partition table "dos".
                    scheme: "dos"
                    text: "MBR"
                    detail: qsTr("For older computers and devices")
                }
                TableChoice {
                    id: none
                    objectName: "tableNone"
                    scheme: "empty"
                    text: qsTr("None")
                    detail: form.d.file ? qsTranslate("Workspace", "No partition table") : qsTr("Leave the drive without a partition table")
                }
            }
            Prompt {
                visible: !form.targetHeader
                text: [form.app.ltr(form.path), form.app.ltr(form.app.size(form.v.size)), form.v.label].filter(Boolean).join(", ")
                font.bold: true
            }
            Prompt {
                objectName: "toolTitle"
                visible: form.settingsMode
                text: form.actionTitle
                font.bold: true
                font.pixelSize: 15 + form.app.textGrowth
            }
            Prompt {
                objectName: "toolDescription"
                visible: !!text
                text: form.blocked ? "" : form.descriptions[form.op] || ""
                opacity: 0.84
            }
            PartitionMetadata {
                id: metadata
                table: form.d.table || ""
                partition: form.v
                editingType: form.op === "type"
                editingFlags: form.op === "flags"
                readOnly: form.blocked
                onEdited: form.resetAnswer()
                onCodeSelected: code => {
                    label.text = code
                    form.resetAnswer()
                }
            }
            Prompt {
                objectName: "toolUnavailable"
                visible: !!text
                text: form.unavailable
                opacity: 0.84
            }
            ColumnLayout {
                visible: !form.blocked
                Layout.fillWidth: true
                spacing: form.settingsMode ? 8 : 10
                Prompt {
                    visible: form.unmounting
                    font.bold: true
                    text: qsTr("Mounted at:")
                }
                Prompt {
                    objectName: "unmountPath"
                    visible: form.unmounting
                    text: !form.unmounting ? "" : (form.v.mounts?.length ? form.v.mounts : [form.v.mount])
                        .map(path => form.app.ltr(path)).join("\n")
                }
                Prompt {
                    id: imageLabel
                    visible: form.picking || form.detaching
                    font.bold: true
                    text: form.saving ? qsTr("Save image to:") : qsTr("Image file:")
                }
                Prompt {
                    objectName: "detachPath"
                    visible: form.detaching
                    text: form.detaching ? form.app.ltr(form.d.archive || form.d.file) : ""
                }
                Prompt {
                    objectName: "detachInUse"
                    visible: !!text
                    text: form.detachIssue
                    opacity: 0.84
                }
                RowLayout {
                    visible: form.picking
                    Layout.fillWidth: true
                    spacing: 8
                    Field {
                        id: filePath
                        objectName: "imagePath"
                        Layout.minimumWidth: 0
                        placeholderText: form.attaching ? qsTr("Open Disk Image")
                            : form.saving ? qsTr("Choose a new image file")
                            : form.whole ? qsTr("Choose an image to apply to the drive")
                                         : qsTr("Choose an image to apply to the partition")
                        Accessible.name: imageLabel.text
                        onEditingFinished: if (form.op === "backup") text = form.backupPath(text)
                        onTextChanged: {
                            inspectDelay.stop()
                            refreshSpace.stop()
                            ++form.imageRequest
                            form.imageInfo = null
                            if (!form.inspecting) return
                            form.resetAnswer()
                            if (text.startsWith("/") && !text.endsWith("/")) inspectDelay.restart()
                        }
                    }
                    Button {
                        objectName: "browseImage"
                        icon.name: "folder-open"
                        text: qsTr("Browse...")
                        onClicked: {
                            if (form.saving) chooser.selectedFile = form.backupUrl(filePath.text)
                            chooser.open()
                        }
                    }
                }
                Prompt {
                    objectName: "liveImageNote"
                    visible: form.op === "backup" && !!form.v.busy
                    opacity: 0.84
                    text: form.v.system
                        ? qsTr("Save the image on another drive. To keep system files from changing during the backup, restart in a recovery environment or a Fluff Linux Live session first.")
                        : qsTr("Close apps using this %1 before copying. Changes during the copy can make the backup inconsistent.")
                            .arg(form.whole ? qsTr("drive") : qsTr("partition"))
                }
                Prompt {
                    objectName: "imageSize"
                    visible: form.inspecting && !form.newImage && filePath.text.startsWith("/") && !filePath.text.endsWith("/")
                        && !form.imageInfo && !inspectDelay.running
                    opacity: 0.8
                    text: qsTr("Checking image size...")
                }
                Prompt {
                    objectName: "imageIssue"
                    visible: !!text
                    color: form.app.ink.negative
                    text: form.imageIssue
                }
                CheckBox {
                    id: readonlyBox
                    objectName: "attachReadOnly"
                    visible: form.attaching
                    enabled: !form.imageInfo?.compressed
                    property bool rawReadOnly: true
                    checked: !enabled || rawReadOnly
                    onToggled: rawReadOnly = checked
                    text: qsTr("Attach read-only")
                }
                CheckBox { id: remove; objectName: "removeConfiguration"; onCheckedChanged: form.resetAnswer(); visible: form.config && !!form.v[form.op]; text: qsTr("Remove this configuration") }
                Prompt { visible: form.resizing; text: qsTr("Drive overview:"); font.bold: true }
                Loader {
                    active: form.resizing
                    visible: active
                    Layout.fillWidth: true
                    Layout.preferredHeight: 119
                    sourceComponent: PartitionMap {
                        objectName: "resizePreview"
                        app: form.app
                        outerWheel: scroll.wheel
                        preview: true
                        v: form.v
                        shownParts: form.resizeParts
                    }
                }
                GridLayout {
                    Layout.fillWidth: true
                    columns: form.formatting || form.sizing ? 2 : 1
                    columnSpacing: 14
                    rowSpacing: 8
                    visible: form.sizing || form.formatting || ["label","crypttab"].includes(form.op)
                        || (form.op === "type" && metadata.customType) || (form.op === "flags" && metadata.rawFlags)
                    Prompt {
                        visible: form.config || form.op === "type" || form.op === "flags"
                        text: form.op === "crypttab" ? qsTr("Mapping name:")
                            : form.op === "flags" ? qsTr("Flags (decimal):")
                            : form.d.table === "gpt" ? qsTr("Type GUID:") : qsTr("Type code:")
                    }
                    Label { visible: form.sizing; enabled: form.sizeReady; text: qsTr("Size:") }
                    RowLayout {
                        visible: form.sizing
                        enabled: form.sizeReady
                        opacity: enabled ? 1 : 0.5
                        Layout.fillWidth: true
                        spacing: 8
                        Slider {
                            id: sizeSlider
                            objectName: "partitionSlider"
                            Layout.fillWidth: true
                            from: form.minimumMiB
                            to: Math.max(from, form.maximumMiB)
                            enabled: to > from
                            stepSize: 1
                            // The scale below supplies the ticks independently of the MiB step.
                            Kirigami.StyleHints.tickMarkStepSize: -1
                            snapMode: Slider.SnapAlways
                            value: Math.max(from, Math.min(to, createSize.mib))
                            Accessible.name: form.newImage ? qsTr("Size:") + " " + form.app.size(form.partitionBytes)
                                                           : qsTr("Partition size in MiB")
                            onMoved: createSize.showMiB(Math.round(value))
                            Repeater {
                                model: sizeSlider.enabled ? 21 : 0
                                delegate: Rectangle {
                                    required property int index
                                    readonly property bool major: index % 5 === 0
                                    x: Math.round(sizeSlider.leftPadding + sizeSlider.handle.width / 2
                                        + (sizeSlider.availableWidth - sizeSlider.handle.width) * index / 20)
                                    y: Math.round(sizeSlider.handle.y + sizeSlider.handle.height + 1)
                                    width: 1
                                    height: major ? 7 : 4
                                    color: sizeSlider.palette.windowText
                                    opacity: major ? 0.55 : 0.3
                                }
                            }
                        }
                        Field {
                            id: createSize
                            objectName: "partitionMiB"
                            // Keep the slider, filesystem checks and storage request in whole MiB.
                            property real mib: 0
                            onMibChanged: if (form.resizing) form.resetAnswer()
                            property bool updating: false
                            // Enough decimal places to round-trip every 1 MiB slider position.
                            function digits(index) { return index === 2 ? 7 : index === 1 ? 4 : 0 }
                            readonly property var numberLocale: {
                                const loc = Qt.locale()
                                loc.numberOptions = Locale.OmitGroupSeparator | Locale.RejectGroupSeparator
                                return loc
                            }
                            function sizeText(value) {
                                const index = Math.max(0, sizeUnit.currentIndex)
                                const precision = digits(index)
                                let result = (value / (1024 ** index)).toLocaleString(numberLocale, "f", precision)
                                if (precision) {
                                    while (result.endsWith(numberLocale.zeroDigit)) result = result.slice(0, -1)
                                    if (result.endsWith(numberLocale.decimalPoint)) result = result.slice(0, -1)
                                }
                                return result
                            }
                            function showMiB(value) {
                                updating = true
                                mib = value
                                text = value > 0 ? sizeText(value) : ""
                                updating = false
                            }
                            onTextChanged: {
                                if (updating) return
                                try {
                                    mib = acceptableInput ? Math.round(Number.fromLocaleString(numberLocale, text)
                                        * (1024 ** sizeUnit.currentIndex)) : 0
                                } catch (error) {
                                    mib = 0
                                }
                            }
                            Layout.fillWidth: false
                            // Reserve room for the finest available unit display so the track stays still.
                            Layout.preferredWidth: {
                                const index = Math.max(0, sizeUnit.count - 1)
                                const widest = (form.maximumMiB / (1024 ** index)).toFixed(digits(index))
                                return Math.max(85, sizeMetrics.advanceWidth(widest) + 24)
                            }
                            horizontalAlignment: TextInput.AlignRight
                            Accessible.name: form.newImage ? qsTr("Size:") + " " + sizeUnit.currentText : qsTr("Partition size in %1").arg(sizeUnit.currentText)
                            inputMethodHints: Qt.ImhFormattedNumbersOnly
                            validator: DoubleValidator {
                                bottom: 0
                                decimals: createSize.digits(sizeUnit.currentIndex)
                                notation: DoubleValidator.StandardNotation
                            }
                            FontMetrics { id: sizeMetrics; font: createSize.font }
                        }
                        DriveComboBox {
                            id: sizeUnit
                            objectName: "partitionUnit"
                            Layout.preferredWidth: Math.max(76, sizeMetrics.advanceWidth("MiB") + 48)
                            Accessible.name: form.newImage ? qsTr("Size:") : qsTr("Partition size unit")
                            model: form.largestUnit === 2 ? ["MiB", "GiB", "TiB"]
                                 : form.largestUnit === 1 ? ["MiB", "GiB"] : ["MiB"]
                            enabled: count > 1
                            popup.width: width
                            onCurrentIndexChanged: if (currentIndex >= 0) createSize.showMiB(createSize.mib)
                        }
                    }
                    Item { visible: form.sizing && !form.newImage }
                    Prompt {
                        objectName: "allocationPreview"
                        visible: form.sizing && !form.newImage
                        opacity: 0.85
                        text: {
                            if (!visible || !form.validSize) return ""
                            const selected = form.app.ltr(form.app.size(form.partitionBytes))
                            if (form.resizing) return qsTr("Current size: %1").arg(form.app.ltr(form.app.size(form.v.size)))
                            if (form.partitionBytes === form.v.size) return qsTr("%1 selected").arg(selected)
                            return qsTr("%1 selected, %2 remaining").arg(selected)
                                .arg(form.app.ltr(form.app.size(form.v.size - form.partitionBytes)))
                        }
                    }
                    Label { visible: form.formatting; text: qsTr("Filesystem:") }
                    ComboBox {
                        id: kind
                        objectName: "filesystem"
                        Layout.fillWidth: true
                        visible: form.formatting
                        Accessible.name: qsTr("Filesystem")
                        textRole: "name"
                        valueRole: "code"
                        model: ListModel { id: formatChoices }
                        function highlightOption(index) {
                            if (!formatMenu.opened) return
                            // With the popup open these move the read-only highlightedIndex
                            // without committing a selection. Enter and arrows follow the pointer.
                            const delta = index - highlightedIndex
                            for (let i = 0; i < Math.abs(delta); ++i) {
                                if (delta > 0) incrementCurrentIndex()
                                else decrementCurrentIndex()
                            }
                        }
                        // KDE styles use different popup models. Keep the heading in
                        // the first row of each group, outside the clickable item.
                        popup: Popup {
                            id: formatMenu
                            y: kind.height
                            width: kind.width
                            padding: 4
                            leftPadding: kind.mirrored && formatBar.visible ? formatBar.gutter : padding
                            rightPadding: !kind.mirrored && formatBar.visible ? formatBar.gutter : padding
                            margins: 6
                            popupType: Popup.Item
                            focus: false // ComboBox handles the arrow keys.
                            implicitHeight: formatList.contentHeight + topPadding + bottomPadding
                            contentItem: ListView {
                                id: formatList
                                clip: true
                                model: formatChoices
                                currentIndex: kind.highlightedIndex
                                delegate: Column {
                                    id: choice
                                    required property int index
                                    required property string category
                                    required property bool heading
                                    required property string name
                                    width: formatList.width
                                    RowLayout {
                                        visible: choice.heading
                                        width: parent.width
                                        spacing: 10
                                        Label {
                                            objectName: "filesystemHeading"
                                            Layout.leftMargin: 10
                                            Layout.topMargin: 6
                                            Layout.bottomMargin: 5
                                            text: choice.category
                                            font.bold: true
                                            opacity: 0.8
                                        }
                                        Kirigami.Separator {
                                            Layout.fillWidth: true
                                            Layout.rightMargin: 10
                                        }
                                    }
                                    MenuItem {
                                        objectName: "filesystemOption"
                                        width: parent.width
                                        text: choice.name
                                        highlighted: kind.highlightedIndex === choice.index
                                        onHoveredChanged: if (hovered) kind.highlightOption(choice.index)
                                        onClicked: {
                                            kind.currentIndex = choice.index
                                            kind.activated(choice.index)
                                            formatMenu.close()
                                        }
                                    }
                                }
                                boundsBehavior: Flickable.StopAtBounds
                                ScrollBar.vertical: PageScrollBar {
                                    id: formatBar
                                    parent: formatList.parent
                                    anchors.top: parent.top
                                    anchors.bottom: parent.bottom
                                    anchors.right: parent.right
                                }
                                Kirigami.WheelHandler {
                                    target: formatList
                                    blockTargetWheel: true
                                    scrollFlickableTarget: true
                                    filterMouseEvents: false
                                }
                            }
                        }
                        onActivated: if (form.creating) form.chosenFormat = currentValue
                        onCurrentValueChanged: {
                            form.resetAnswer()
                            if (currentValue === "empty") encryption.clearSettings()
                        }
                    }
                    Label { visible: form.formatting && label.visible; text: qsTr("Name:") }
                    Field {
                        id: label
                        objectName: "volumeLabel"
                        // Names follow the interface. Paths and numeric fields keep their LTR alignment.
                        LayoutMirroring.enabled: form.app.rtl && (form.formatting || form.op === "label")
                        visible: !form.newImage && !form.resizing && (!form.formatting || kind.currentValue !== "empty")
                        enabled: !remove.checked
                        placeholderText: form.formatting ? qsTr("Optional")
                            : form.op === "crypttab" ? qsTr("Mapping name")
                            : form.gptLabel && !form.v.label ? form.gptLabel : form.actionTitle
                        Accessible.name: form.op === "label" ? form.actionTitle : form.formatting ? qsTr("Name") : placeholderText
                        Accessible.description: form.gptLabel ? qsTr("GPT Label: %1").arg(form.gptLabel) : ""
                        onTextChanged: form.resetAnswer()
                    }
                }
                Prompt {
                    visible: !!text
                    text: form.formatIssue
                    color: form.app.ink.negative
                }
                Prompt { visible: form.config; text: qsTr("Options:") }
                Field { id: options; objectName: "unlockOptions"; visible: form.config; enabled: !remove.checked; placeholderText: qsTr("Options"); onTextChanged: form.resetAnswer() }
                CheckBox { id: recursive; objectName: "recursive"; visible: form.op === "ownership"; text: qsTr("Include all files and folders"); onCheckedChanged: form.resetAnswer() }
                Prompt { visible: !!text; text: form.inputIssue; color: form.app.ink.negative }
                Prompt {
                    objectName: "conversionInfo"
                    visible: form.converting
                    text: form.needsRecoverySession
                        ? qsTr("Your system is using this partition. Restart in a recovery environment or a Fluff Linux Live session. Then open Drives and choose Encrypt Partition again.")
                        : qsTr("Drives will encrypt your existing files with LUKS2. Close any open files before continuing.")
                }
                Prompt {
                    visible: form.converting && !form.needsRecoverySession && !!form.v.fstab
                    text: qsTr("Drives will keep the existing mount point and configure unlocking at startup or on first access.")
                }
                Button {
                    id: encryptionOption
                    objectName: "encrypt"
                    visible: (form.formatting && kind.currentValue !== "empty") || (form.converting && !form.needsRecoverySession)
                    readonly property string caption: qsTr("Encryption:")
                    // KDE paints Button.text in its background, even with a custom contentItem.
                    Accessible.name: caption + " " + encryption.statusText
                    horizontalPadding: 8
                    verticalPadding: 7
                    contentItem: Row {
                        spacing: 5
                        PadlockIcon {
                            anchors.verticalCenter: parent.verticalCenter
                            unlocked: !form.encrypting
                            color: encryptionOption.palette.buttonText
                        }
                        Text {
                            anchors.verticalCenter: parent.verticalCenter
                            text: encryptionOption.caption
                            font: encryptionOption.font
                            color: encryptionOption.palette.buttonText
                        }
                        Text {
                            objectName: "encryptionState"
                            anchors.verticalCenter: parent.verticalCenter
                            text: form.encrypting ? qsTr("On") : qsTr("Off")
                            font.pixelSize: encryptionOption.font.pixelSize
                            font.bold: form.encrypting
                            color: form.encrypting ? form.app.ink.readable(Qt.color("#27ae60"), encryptionOption.palette.button)
                                                   : encryptionOption.palette.buttonText
                        }
                        Text {
                            anchors.verticalCenter: parent.verticalCenter
                            visible: form.encrypting
                            text: encryption.mode === "tpm" ? qsTr("(TPM)") : qsTr("(Password)")
                            font: encryptionOption.font
                            color: encryptionOption.palette.buttonText
                        }
                    }
                    onClicked: encryption.configure(form.portable || !!form.physicalDrive.file, form.converting)
                }
                MountOptions { id: mount; objectName: "mountEditor"; form: form; newLabel: label.text }
                ColumnLayout {
                    visible: form.canOverwrite
                    Layout.fillWidth: true
                    spacing: 2
                    CheckBox {
                        id: erase
                        objectName: "zeroDrive"
                        text: qsTr("Overwrite existing data with zeros")
                        Accessible.description: eraseHelp.text
                        onCheckedChanged: form.resetAnswer()
                    }
                    Prompt {
                        id: eraseHelp
                        objectName: "zeroDriveHelp"
                        Layout.leftMargin: 24
                        text: qsTr("Helps protect your privacy if you discard or transfer ownership of the drive. This process can take a long time.")
                        opacity: 0.8
                    }
                }
                Prompt {
                    visible: form.askKey
                    text: form.invalidKey ? qsTr("Incorrect password or recovery key. Try again.") : qsTr("Enter your password or recovery key to remove encryption.")
                    color: form.invalidKey ? form.app.ink.negative : form.palette.text
                }
                Prompt {
                    visible: form.unlocking || form.askKey
                    text: qsTr("Password or recovery key:")
                    font.bold: true
                }
                SecretField {
                    id: password
                    objectName: "currentPassword"
                    visible: form.passwords || form.unlocking || form.askKey
                    placeholderText: form.unlocking || form.askKey ? "" : qsTr("Current passphrase")
                    Accessible.name: form.unlocking || form.askKey ? qsTr("Password or recovery key") : placeholderText
                    onAccepted: if (form.unlocking || form.askKey) form.perform()
                }
                SecretField { id: replacement; objectName: "passphrase"; visible: form.passwords; placeholderText: qsTr("New passphrase"); onTextChanged: form.resetAnswer() }
                SecretField { id: repeated; objectName: "repeat"; visible: form.passwords; placeholderText: qsTr("Confirm passphrase"); onTextChanged: form.resetAnswer() }
                Prompt {
                    visible: form.passwords && repeated.length > 0 && repeated.text !== replacement.text
                    color: form.app.ink.negative
                    text: qsTr("Passphrases do not match.")
                }
                Kirigami.Separator { visible: form.inlineConfirmation; Layout.fillWidth: true }
                RowLayout {
                    visible: form.inlineConfirmation
                    spacing: 12
                    Kirigami.Icon {
                        source: "dialog-warning"
                        Layout.alignment: Qt.AlignTop
                        Layout.preferredWidth: 32
                        Layout.preferredHeight: 32
                    }
                    ColumnLayout {
                        spacing: 5
                        Prompt {
                            id: confirmQuestion
                            objectName: "confirmQuestion"
                            text: form.deleting ? qsTr("Delete this partition from %1?").arg(form.app.ltr(form.app.title(form.d)))
                                  : form.applyingImage ? (form.whole ? qsTr("Apply this image to the entire drive?") : qsTr("Apply this image to the selected partition?"))
                                  : form.decrypting ? qsTr("Remove encryption from this partition?")
                                  : form.converting ? qsTr("Encrypt this partition?")
                                  : form.resizing ? qsTr("Resize this partition?")
                                  : form.op === "label" ? qsTr("Change the filesystem label?")
                                  : form.settingsMode ? form.questions[form.op] || ""
                                  : form.formattingPartition ? form.partitionQuestion()
                                  : form.d.file ? qsTr("Format disk image (%1)?").arg(none.checked
                                      ? qsTranslate("Workspace", "No partition table") : form.app.ltr(mbr.checked ? "MBR" : "GPT"))
                                  : none.checked ? qsTr("Remove the partition table from this drive?")
                                  : qsTr("Format this drive using %1?").arg(form.app.ltr(mbr.checked ? "MBR" : "GPT"))
                            font.bold: true
                        }
                        Prompt {
                            objectName: "confirmWarning"
                            visible: !!text
                            text: form.decrypting ? qsTr("Decryption will take a long time and cannot be cancelled.\nBack up your files first. Keep the computer on and the drive connected until decryption finishes.")
                                : form.converting ? qsTr("Encryption will take a long time and cannot be cancelled.\nBack up your files first. Keep the computer on and the drive connected until encryption finishes.")
                                : form.applyingImage ? (form.whole
                                    ? qsTr("Applying this image will overwrite all existing data on this drive.")
                                    : qsTr("Applying this image will overwrite existing data on this partition."))
                                : form.resizing && form.v.fs === "xfs" && form.partitionBytes < form.v.size
                                    ? qsTr("Shrinking XFS is experimental. Only unused space in the last allocation group can be removed. Back up your files first.")
                                : form.resizing ? qsTr("Back up your files before resizing. Keep the drive connected until resizing finishes.")
                                : form.op === "label" ? mount.renameWarning
                                : form.settingsMode ? (["flags","type"].includes(form.op)
                                    ? qsTr("Changing boot settings can prevent the system from starting.") : "")
                                : form.partitionTarget ? form.partitionWarning
                                : form.d.file ? qsTr("All partitions and files in this disk image will be removed.")
                                : qsTr("All partitions and files on this drive will be removed.")
                        }
                        Prompt {
                            visible: form.converting && !form.v.fstab && !form.portableData
                            text: qsTr("Drives updates startup settings for supported Fluff Linux installations. Other systems may need manual setup to boot.")
                        }
                        RowLayout {
                            spacing: 20
                            Layout.topMargin: 4
                            enabled: !form.applyingImage || form.imageReady
                            RadioButton {
                                id: confirmYes
                                objectName: "confirmYes"
                                text: qsTr("Yes")
                                Accessible.description: confirmQuestion.text
                            }
                            RadioButton {
                                id: confirmNo
                                objectName: "confirmNo"
                                text: qsTr("No")
                                Accessible.description: confirmQuestion.text
                            }
                        }
                    }
                }
                Prompt {
                    visible: form.typedConfirmation
                    text: qsTr("Type %1 to confirm.").arg(form.app.ltr(form.path))
                    color: form.app.ink.negative
                }
                Field { id: confirmation; objectName: "confirmation"; visible: form.typedConfirmation; placeholderText: form.path }
            }
        }
    }
    footer: DialogButtonBox {
        Button {
            id: cancelButton
            objectName: "cancelOperation"
            text: form.needsRecoverySession || form.blocked ? qsTr("Close") : qsTr("Cancel")
            icon.name: "dialog-cancel"
            DialogButtonBox.buttonRole: DialogButtonBox.RejectRole
            onClicked: form.close()
        }
        Button {
            id: apply
            objectName: "apply"
            visible: !form.needsRecoverySession && !form.blocked
            width: visible ? implicitWidth : 0
            height: cancelButton.height
            icon.name: form.loopImage ? (form.newImage ? "document-new" : "document-open")
                : form.imaging ? (form.saving ? "document-save-as" : "dialog-ok-apply")
                : form.decrypting ? "document-decrypt"
                : form.settingsMode && !form.converting ? "dialog-ok-apply"
                : form.resizing ? "transform-scale"
                : form.detaching ? "media-eject"
                : form.unmounting ? "media-playback-stop"
                : form.unlocking ? "media-playback-start" : form.creating ? "list-add" : form.converting ? "document-encrypt" : form.deleting ? form.app.deleteIcon : form.inlineConfirmation ? "drive-harddisk" : ""
            icon.color: form.deleting ? form.app.deleteIconColor : "transparent"
            text: form.decrypting ? qsTr("Decrypt") : form.unmounting ? qsTr("Unmount") : form.unlocking ? qsTr("Mount") : form.converting ? qsTr("Encrypt") : form.deleting ? qsTr("Delete")
                : form.op === "check" ? qsTr("Check") : form.op === "repair" ? qsTr("Check and Repair")
                : form.op === "resize" ? qsTr("Resize") : form.op === "ownership" ? qsTr("Take Ownership")
                : form.settingsMode ? qsTr("Apply")
                : form.detaching ? qsTr("Detach")
                : form.attaching ? qsTranslate("Workspace", "Attach Disk Image")
                : form.op === "backup" && form.whole && form.d.file ? qsTr("Clone")
                : form.creating || form.saving ? qsTr("Create") : form.formatting || form.initializing ? qsTr("Format") : form.destructive ? qsTr("Apply") : qsTr("Continue")
            enabled: !(form.loopImage ? form.app.globalJob : form.app.working) && !encryption.visible && (!form.typedConfirmation || confirmation.text === form.path)
                && (!form.settingsMode || (!form.blocked && !form.inputIssue && !form.unchanged))
                && (!form.converting || (form.encrypting && !form.needsRecoverySession && !form.v.ro && !form.d.ro && !form.v.encrypted))
                && (form.op !== "repair" || !!form.path)
                && (!form.inlineConfirmation || (!!form.path && confirmYes.checked))
                && (!form.initializing || (form.whole && !!tableGroup.checkedButton))
                && (!form.detaching || (form.whole && !!form.d.file && !form.detachIssue))
                && (!form.unmounting || (!form.whole && !!form.v.mount && !form.v.system))
                && (!form.deleting || (!form.whole && form.app.canDeletePartition(form.d, form.v)))
                && (!form.resizing || (!form.whole && !!form.v.resize && form.validSize && !form.unchanged
                    && !form.d.ro && !form.v.ro && !form.v.system))
                && (!form.creating || (!mount.issue && !form.whole && !!form.path && !!form.v.free && !form.d.ro && !form.v.ro && !form.formatIssue))
                && (!form.formattingPartition || (!form.whole && !form.formatIssue && !!form.v.size
                    && !form.d.ro && !form.v.ro && !form.v.system && !form.v.free && !form.v.container))
                && (!form.picking || (filePath.text.startsWith("/") && !filePath.text.endsWith("/")))
                && (!form.applyingImage || form.imageReady)
                && (form.op !== "backup" || (!!form.v.size && !form.v.free && !form.v.container))
                && (!form.passwords || (replacement.length > 0 && replacement.text === repeated.text))
                && (!form.newImage || form.validSize)
                && (!form.attaching || (!!form.imageInfo?.identity && !form.imageIssue))
                && (!password.visible || password.length > 0)
            DialogButtonBox.buttonRole: DialogButtonBox.ActionRole
            onClicked: form.perform()
        }
    }
}
