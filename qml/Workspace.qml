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
    // Plasma lightens the selection background on light themes. The focus
    // color carries the original KDE accent chosen by the user.
    palette.highlight: color.hslLightness >= 0.5 ? Kirigami.Theme.focusColor : Kirigami.Theme.highlightColor
    id: root
    // At 100% scale the sidebar fits "999.5 GiB HDD (7200RPM)" and the
    // details pane fits a single-line NVMe title and six mounted EFI rows.
    TextMetrics { id: driveSummaryMetrics; text: qsTr("%1 (%2RPM)").arg("999.5 GiB HDD").arg(7200) }
    // Allow for the icon, row spacing and padding, even with larger desktop fonts.
    readonly property int minimumSidebarWidth: Math.max(276,
        Math.ceil(driveSummaryMetrics.advanceWidth) + 42 + 12 + 38 + list.scrollInset)
    implicitWidth: minimumSidebarWidth + 1 + 565
    FontMetrics { id: detailFont }
    // Qt supplies logical dimensions after desktop scaling. Grow only when
    // both axes have spare room, and stop after three extra logical pixels.
    readonly property int textGrowth: width >= 1380 && height >= 880 ? 3
                                    : width >= 1200 && height >= 800 ? 2
                                    : width >= 1020 && height >= 720 ? 1 : 0
    readonly property int basePixels: detailFont.font.pixelSize
    readonly property int bodyPixels: basePixels + textGrowth
    function scaled(pixels) { return Math.round(pixels * bodyPixels / basePixels) }
    // Allow taller fonts across seven drive rows, two usage lines and seven
    // partition rows. Keep the same starting size on larger desktops.
    implicitHeight: 649 + 16 * Math.max(0, Math.ceil(detailFont.height) - 16)
    function windowHeight(screenHeight) {
        return Math.min(implicitHeight, Math.floor(screenHeight * 0.9))
    }
    readonly property color deleteIconColor: "#d84050"
    readonly property string deleteIcon: "user-trash-symbolic"
    required property var backend
    signal openFolder(string url)
    property var drives: []
    property var mountNames: []
    property var formats: ["ext4","btrfs","vfat","exfat","ntfs","xfs","ext3","ext2","swap","empty"]
    property string diskId: ""
    property string volumeKey: ""
    readonly property var disk: drives.find(d => d.id === diskId) || drives[0] || ({})
    readonly property var volumes: disk.volumes || []
    readonly property var vol: volumes.find(v => v.key === volumeKey) || ({})
    property bool rtl: Qt.locale().textDirection === Qt.RightToLeft
    readonly property string windowTitle: {
        const name = driveModel(disk) || disk.display || disk.dev
        if (!name) return qsTr("Drives")
        return qsTr("Drives - %1").arg(rtl ? ltr(name) : name)
    }
    LayoutMirroring.enabled: rtl
    LayoutMirroring.childrenInherit: true
    readonly property color line: Qt.alpha(palette.text, 0.14)
    readonly property color surface: Qt.tint(palette.window, Qt.alpha(palette.text, 0.045))
    readonly property ReadableColors ink: ReadableColors { background: root.palette.window }
    // Jobs outlive the selected drive and any tool window that started them.
    // Never retain the request here - it can contain passwords.
    property int nextJob: 0
    property var jobs: []
    property var queuedActions: []
    readonly property bool scanning: jobs.some(j => j.op === "scan")
    readonly property bool benchmarking: jobs.some(j => j.op === "benchmark")
        || queuedActions.some(a => a.owner instanceof BenchmarkDialog)
    readonly property bool anyWorking: queuedActions.length > 0 || jobs.some(j => j.op !== "scan")
    readonly property var globalJob: jobs.find(j => !j.driveId && j.op !== "scan") || null
    readonly property var currentJob: jobFor(disk) || globalJob
    readonly property string pending: currentJob?.op || (scanning ? "scan" : "")
    readonly property bool jobActive: !!currentJob
    readonly property bool working: !!globalJob || busyFor(disk)
    readonly property real progress: currentJob?.progress ?? -1
    readonly property bool imaging: pending === "backup" || pending === "restore"
        || ((pending === "attach" || pending === "detach") && progress >= 0)
    readonly property bool measuredTransfer: imaging || pending === "encrypt" || pending === "decrypt"
    readonly property bool finishingEncryption: (pending === "encrypt" || pending === "decrypt") && progress >= 1
    readonly property bool checkingImage: !!currentJob?.checkingImage
    readonly property bool finishingImage: !!currentJob?.finishingImage
    readonly property bool cancelRequested: !!currentJob?.cancelRequested
    readonly property bool waitingForDrive: !!currentJob?.waitingForDrive
    readonly property real bytesPerSecond: currentJob?.bytesPerSecond || 0
    readonly property real secondsLeft: currentJob?.secondsLeft || 0
    readonly property bool showSpeed: measuredTransfer && !finishingEncryption && !waitingForDrive && !cancelRequested
        && !finishingImage && bytesPerSecond > 0
    function timeLeft(seconds) {
        const number = n => ltr(n.toLocaleString(Qt.locale(), "f", 0))
        if (seconds >= 3600) return qsTr("%1 h %2 min left").arg(number(Math.floor(seconds/3600))).arg(number(Math.floor(seconds/60)%60))
        if (seconds >= 60) return qsTr("%1 min %2 s left").arg(number(Math.floor(seconds/60))).arg(number(seconds%60))
        return qsTr("%1 s left").arg(number(seconds))
    }
    readonly property real unreadableSectors: currentJob?.unreadableSectors || 0
    Component {
        id: jobFactory
        QtObject {
            id: task
            required property string jobId
            required property string op
            required property string driveId
            required property string device
            required property string hardware
            required property string title
            required property bool applying
            required property bool cloning
            property var tool: null
            property var preview: null
            property real progress: -1
            property bool checkingImage: false
            property bool finishingImage: false
            property bool cancelRequested: false
            property bool waitingForDrive: false
            property real bytesPerSecond: 0
            property real secondsLeft: 0
            property real unreadableSectors: 0
            property Timer delay: Timer {
                interval: 4000
                onTriggered: task.waitingForDrive = true
            }
            function update(msg) {
                progress = msg.progress
                checkingImage = !!msg.checkingImage
                waitingForDrive = false
                finishingImage = !!msg.finishingImage
                bytesPerSecond = msg.bytesPerSecond || 0
                secondsLeft = msg.secondsLeft || 0
                unreadableSectors = msg.unreadableSectors || 0
                if (op === "benchmark") tool?.update(msg)
                if (["restore","backup","encrypt","decrypt"].includes(op)
                        && !finishingImage && progress < 1 && !cancelRequested) delay.restart()
                else delay.stop()
            }
            function cancel() {
                if (cancelRequested) return
                cancelRequested = true
                delay.stop()
                root.backend.cancel(jobId)
            }
        }
    }
    property bool loaded: false
    property string errorText: ""
    property var activeMenu: null
    readonly property string jobTitle: currentJob?.title || ""
    // Match FluffInstall's active step indicator.
    readonly property Component busySpinner: Canvas {
        id: spinner
        readonly property color stroke: root.surface.hslLightness < 0.5 ? "white" : "black"
        onStrokeChanged: requestPaint()
        onPaint: {
            const context = getContext("2d")
            context.reset()
            context.clearRect(0, 0, width, height)
            context.beginPath()
            context.arc(width / 2, height / 2, Math.min(width, height) / 2 - 3,
                        0, Math.PI * 1.45)
            context.lineWidth = 3
            context.lineCap = "round"
            context.strokeStyle = stroke
            context.stroke()
        }
        RotationAnimator on rotation {
            from: 0
            to: 360
            duration: 900
            loops: Animation.Infinite
            running: spinner.visible
        }
    }
    readonly property string jobDriveId: currentJob?.driveId || ""
    readonly property bool applyingDisk: !!currentJob?.applying
    // null while probing, [] when no reliable layout could be read.
    readonly property var imagePreview: currentJob?.preview ?? null
    property string preferred: ""
    property var createdSelection: null

    function ltr(text) { return "\u2066" + (text || "") + "\u2069" }
    // KDE applies the user's binary unit dialect and number locale to raw bytes.
    function size(bytes) {
        return bytes == null ? qsTr("No media") : KCoreAddons.Format.formatByteSize(bytes, 1)
    }
    function compactSize(bytes) {
        const locale = Qt.locale()
        return root.size(bytes).replace(locale.decimalPoint + locale.zeroDigit, "").replace(/\s+(?=\S+$)/, "")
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
    function unknownVolume(v) {
        return !!v.size && !v.free && !v.fs && !v.encrypted && !v.swap && !v.container
    }
    function unknownWholeDrive(v) {
        return !!disk.id && v.id === disk.id && !disk.table && !disk.optical && !v.number && unknownVolume(v)
    }
    function partitionTitle(v) {
        if (unknownWholeDrive(v)) return qsTr("No partition table")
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
        if (v.fs === "exfat") return "exFAT"
        if (v.fs === "swap") return qsTr("Swap")
        if (v.container) return qsTr("Extended partition")
        if (v.fs) return v.fs.startsWith("ext") ? v.fs : v.fs.toUpperCase()
        return v.size ? qsTr("Unknown") : qsTr("No media")
    }
    function driveModel(d) {
        if (d.file) return (d.archive || d.file).split("/").pop()
        const vendor = (d.vendor || "").trim()
        const model = (d.model || "").trim()
        return model.toLowerCase().startsWith(vendor.toLowerCase()) ? model : (vendor + " " + model).trim()
    }
    function hasMedia(d) {
        return !!d.size || !!(d.optical && d.mediaAvailable)
    }
    function driveSummary(d) {
        if (!hasMedia(d)) return qsTr("No media")
        // Keep the translated noun and its acronym together after an LTR capacity.
        function mediaName(name) {
            return rtl ? "\u2067" + name + "\u2069" : name
        }
        function hardDrive(name) {
            return d.rotation > 0 ? qsTr("%1 (%2RPM)").arg(name).arg(d.rotation) : name
        }
        const type = d.optical ? (d.discType || qsTr("Optical disc"))
                 : d.file ? qsTr("Disk image")
                 : d.backing && d.backing !== "/" ? qsTr("Unlocked partition")
                 : d.mediaType === "sd" ? mediaName(qsTr("SD card"))
                 : d.mediaType === "mmc" ? qsTr("MMC")
                 : d.mediaType === "removable" ? qsTr("Removable drive")
                 : d.mediaType === "usb" || d.mediaType === "usb_hdd" ? mediaName(qsTr("USB Drive"))
                 : d.nvme || d.bus === "nvme" || d.dev?.startsWith("/dev/nvme") ? qsTr("NVMe SSD")
                 : d.mediaType === "ssd" ? qsTr("SSD")
                 : d.mediaType === "hdd" || d.rotation > 0 ? hardDrive(qsTr("HDD")) : qsTr("Disk")
        const access = d.ro ? " " + qsTr("(read only)").replace(/ /g, "\u00a0") : ""
        return (d.size ? size(d.size) + " " : "") + type + access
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
    // Keep results from separate drives distinguishable even when the workers
    // finish in the same poll. A later success must not hide an earlier error.
    property var notices: []
    function nextNotice() {
        if (banner.visible || !notices.length) return
        const item = notices.shift()
        notice(item.message, item.failure, item.device, item.type)
    }
    function notice(message, failure, device = "", type = undefined) {
        if (!failure && !disk.id) return
        if (device && banner.visible && banner.device && banner.device !== device) {
            notices.push({message, failure, device, type})
            return
        }
        banner.device = device
        // Escape device-provided text before adding explicit line breaks.
        const escapeText = text => text.replace(/&/g,"&amp;").replace(/</g,"&lt;").replace(/>/g,"&gt;")
        banner.text = Array.isArray(message) ? message.map(escapeText).join("<br>") : escapeText(message)
        banner.type = type ?? (failure ? Kirigami.MessageType.Error : Kirigami.MessageType.Positive)
        banner.visible = true
        if (!failure) dismiss.restart()
        else dismiss.stop()
    }
    function singlePartitionKey(d) {
        if (jobFor(d)?.applying) return ""
        const parts = d.volumes
        return parts?.length === 1 && !parts[0].free ? parts[0].key : ""
    }
    function selectDrive(d) {
        if (d.id !== disk.id) createdSelection = null
        diskId = d.id
        volumeKey = singlePartitionKey(d)
        details.contentY = 0
    }
    function selectVolume(key) {
        createdSelection = null
        volumeKey = key
    }
    function selectCreatedPartition() {
        const target = createdSelection
        if (!target?.volume) return
        // Creation changes the layout token. Match the original device and media instead.
        if (disk.id !== target.id || disk.sequence !== target.sequence
                || disk.mediaDetected !== target.mediaDetected || disk.serial !== target.serial
                || Date.now() > target.expires) {
            createdSelection = null
            return
        }
        const part = volumes.find(v => !v.free && v.id === target.volume)
        if (part) selectVolume(part.key)
    }
    function physicalDrive(id) {
        return drives.find(d => d.id === id || d.volumes?.some(v => v.cleartext?.id === id))
    }
    function jobFor(d) {
        if (!d?.id) return null
        return jobs.find(j => j.driveId === d.id || (j.hardware && j.hardware === d.drive)) || null
    }
    function busyFor(d) {
        return !!jobFor(d) || queuedActions.some(a => a.driveId === d?.id)
    }
    function submit(q, title, tool = null) {
        const drive = ["attach","newImage","scan"].includes(q.op) ? null : physicalDrive(q.disk)
        if (q.op === "scan" ? scanning : (drive ? busyFor(drive) : !!globalJob)) return false
        if (q.op === "benchmark" && benchmarking) return false
        const jobId = String(++nextJob)
        if (!backend.submit(JSON.stringify(Object.assign({}, q, {jobId})))) return false
        registerJob(jobId, q, title, tool, drive)
        return true
    }
    function registerJob(jobId, q, title, tool, drive) {
        // Compression continues after the loop disappears from the sidebar.
        const savingArchive = q.op === "detach" && drive?.compressOnDetach
        const driveId = savingArchive ? "" : drive?.id || (["attach","newImage","scan"].includes(q.op) ? "" : q.disk || "")
        const job = jobFactory.createObject(root, {
            jobId, op:q.op, driveId, tool, title:title || "",
            device:drive?.dev || "",
            hardware:drive?.drive && drive.drive !== "/" ? drive.drive : "",
            applying:q.op === "restore" && !!q.whole,
            cloning:q.op === "backup" && !!q.whole && !!drive?.file
        })
        jobs = [...jobs, job]
        if (q.op === "scan") return
        if (driveId === disk.id) {
            createdSelection = q.op === "create"
                ? {jobId, id:disk.id, sequence:disk.sequence, serial:disk.serial, mediaDetected:disk.mediaDetected}
                : null
            if (job.applying) volumeKey = ""
        }
        if (!banner.device || banner.device === job.device) banner.visible = false
    }
    property bool scanQueued: false
    function refresh() {
        scanQueued = scanning
        if (!scanning) submit({op:"scan"}, "")
    }
    function queued(owner) {
        return queuedActions.some(a => a.owner === owner)
    }
    // A scan can invalidate several open windows. Revalidate each click
    // independently and discard only those whose owner closed or changed.
    function deferUntilScanned(owner, resume) {
        if (!scanning) return false
        const d = owner === root ? disk : (owner.drive || owner.d || disk)
        const driveId = physicalDrive(d.id)?.id || d.id || ""
        if (!queuedActions.some(a => a.driveId === driveId))
            queuedActions = [...queuedActions, {owner, driveId, resume}]
        return true
    }
    function cancelDeferred(owner) {
        queuedActions = queuedActions.filter(a => a.owner !== owner)
    }
    function supportsPowerControl(d) {
        return !!d?.ata && !!d.pmSupported && !!d.rotational && !d.optical
    }
    function requestPower(op, title, drive) {
        if (deferUntilScanned(root, () => requestPower(op, title, drive))) return
        // Sleep state can change without changing the layout token.
        const d = drives.find(item => item.id === drive.id && item.token === drive.token)
        if (!supportsPowerControl(d) || d.sleeping !== (op === "wake")) return
        if (op === "standby" && (d.busy || d.system)) return
        submit({op, disk:d.id, token:d.token, whole:true}, title)
    }
    function submitDriveAction(request, title) {
        if (working) return
        const drive = disk, partition = vol
        if (deferUntilScanned(root, () => {
            // Validate the original target even if the selection changed.
            // Tray position and unlocked mappings are separate from the drive token.
            const d = drives.find(item => item.id === drive.id && item.token === drive.token)
            const v = d?.volumes?.find(item => item.key === partition.key)
            const valid = request.whole
                ? d && !d.system && (d.eject || d.power) && !!d.trayOpen === !!drive.trayOpen
                : v && v.cleartext?.id === partition.cleartext?.id
                    && v.cleartext?.token === partition.cleartext?.token
            if (valid) submit(request, title)
        })) return
        submit(request, title)
    }
    // Only filesystem actions belong to the unlocked mapping. Partition
    // operations and encryption always address the original device.
    function filesystemTarget(op) {
        return ["mount","unmount","startSwap","stopSwap","label","check","repair","ownership","fstab"].includes(op)
            ? vol.cleartext : null
    }
    // Follow live status without changing a dialog's operation target.
    function currentDrive(snapshot) {
        return drives.find(d => d.id === snapshot.id && d.serial === snapshot.serial
                           && d.model === snapshot.model) || snapshot
    }
    function openPartitionSettings(tools) {
        if (working || !vol.key || vol.free || !tools.length) return
        editor.beginSettings(tools)
    }
    function ask(op, title, whole = false) {
        if (op === "smart" || op === "benchmark") return openTool(op)
        if (["attach", "newImage"].includes(op) ? globalJob : working || (op === "format" && unknownVolume(vol))) return
        if (op === "standby" || op === "wake") {
            if (whole) requestPower(op, title, disk)
        } else if ((op === "unmount" || op === "stopSwap") && vol.encrypted && vol.cleartext) {
            submitDriveAction({op:op, disk:disk.id, token:disk.token, key:vol.key,
                    mappingId:vol.cleartext.id, mappingToken:vol.cleartext.token}, title)
        } else if (op === "mount") {
            const target = filesystemTarget(op)
            const device = target || disk
            submitDriveAction({op:op, disk:device.id, token:device.token, key:(target || vol).key, whole:false}, title)
        } else if (op === "settings") driveSettings.begin()
        else editor.begin(op,op === "unmount" ? qsTr("Unmount Partition") : title,whole)
    }
    // Translate only presentation text, keeping storage identifiers and the
    // worker protocol unchanged. External tool diagnostics pass through.
    function storageMessage(message) {
        const result = qsTranslate("Storage", message)
        if (result !== message) return result
        for (const template of [
            "An earlier recovery header exists at %1. Check it before continuing.",
            "Cannot run %1. Check that it is installed.",
            "Check the partition labels and mount settings. The rename was incomplete. %1",
            "Could not complete the rename. The original labels were restored. %1",
            "Could not flush pending writes. %1",
            "Could not prepare the temporary partition. Check %1 for %2. %3",
            "Could not release %1 because the partition layout changed or a partition is still in use.",
            "Could not remove temporary partition %1 on %2. %3",
            "Could not save the compressed image. %1",
            "Could not start XZ compression. %1",
            "Could not start the XZ decoder. %1",
            "Could not verify decryption. Keep the recovery header at %1 and your password or recovery key. Do not format this partition.",
            "Ejected the drive, but could not verify it for power-off. %1",
            "Encryption completed but NTFS verification failed. Keep your key and check the filesystem before use. %1",
            "Mounted at %1",
            "Partition created, but auto mount did not finish. %1",
            "The media was ejected, but the drive could not be powered off. %1",
            "The partition grew but the filesystem could not be expanded. %1",
            "The partition was decrypted. Remove the old recovery header at %1.",
            "The partition was decrypted. Review the startup mount settings. The recovery header is at %1.",
            "Unable to close the tray. %1",
            "Unable to verify the temporary partition %1. Check the drive.",
            "Unable to wake the drive. %1"
        ]) {
            const parts = template.split(/%\d/)
            if (!message.startsWith(parts[0]) || !message.endsWith(parts[parts.length - 1])) continue
            const values = []
            let pos = parts[0].length
            for (let i = 1; i < parts.length; ++i) {
                const end = i === parts.length - 1 ? message.length - parts[i].length
                          : message.indexOf(parts[i], pos)
                if (end < pos) break
                const value = message.slice(pos, end)
                values.push(rtl ? ltr(value) : value)
                pos = end + parts[i].length
            }
            if (values.length === parts.length - 1)
                return qsTranslate("Storage", template).replace(/%(\d)/g, (_, i) => values[i-1])
        }
        return message
    }
    function finish(msg) {
        const job = jobs.find(j => j.jobId === msg.jobId)
        if (!job) return
        if (msg.imagePreview !== undefined) {
            if (job.applying) job.preview = msg.imagePreview || []
            return
        }
        if (msg.progress !== undefined) {
            job.update(msg)
            return
        }
        if (msg.error) msg.error = storageMessage(msg.error)
        if (msg.message) msg.message = storageMessage(msg.message)
        if (msg.mountWarning) msg.mountWarning = storageMessage(msg.mountWarning)
        const was = job.op
        const cloning = job.cloning
        const tool = job.tool
        const title = job.title
        const device = job.device
        jobs = jobs.filter(j => j !== job)
        job.destroy()
        if (was === "create" && createdSelection?.jobId === msg.jobId) {
            // UDisks can publish the new partition a scan after returning its object path.
            createdSelection = msg.volume && !msg.error && !msg.staleTarget
                ? Object.assign({}, createdSelection, {volume:msg.volume, expires:Date.now() + 15000})
                : null
        }
        if (was === "scan") {
            loaded = true
            errorText = msg.error || ""
            if (msg.error) {
                queuedActions = []
                if (drives.length) notice(msg.error, true)
                return
            }
            const stillCurrent = previous => msg.drives.some(d =>
                (d.id === previous.id && d.token === previous.token)
                || d.volumes?.some(v => v.cleartext && v.cleartext.id === previous.id && v.cleartext.token === previous.token))
            // Dismiss controls for an obsolete target before replacing the selection.
            if (activeMenu && !stillCurrent(disk)) activeMenu.close()
            if (editor.visible && !["attach", "newImage"].includes(editor.op)
                    && (!stillCurrent(editor.d) || (editor.tracksPartition && !editor.matchesSelection(msg.drives))))
                editor.close()
            if (driveSettings.visible && !stillCurrent(driveSettings.drive)) driveSettings.close()
            for (const panel of toolWindows) {
                // Completed scores are a snapshot and remain useful after removal.
                if (panel instanceof BenchmarkDialog && panel.report) continue
                const next = msg.drives.find(d => d.id === panel.drive.id && d.token === panel.drive.token)
                if (!next) panel.close()
                else panel.drive = next
            }
            if (msg.formats) formats = msg.formats
            mountNames = msg.mountNames || []
            if (JSON.stringify(drives) !== JSON.stringify(msg.drives || [])) drives = msg.drives || []
            if (preferred && drives.some(d => d.id === preferred)) { diskId = preferred; preferred = ""; volumeKey = "" }
            if (diskId !== disk.id || !vol.key) volumeKey = singlePartitionKey(disk)
            diskId = disk.id || ""
            selectCreatedPartition()
            if (!diskId && banner.type === Kirigami.MessageType.Positive) banner.visible = false
            // Obsolete dialogs have closed and discarded their queued click.
            const actions = queuedActions
            queuedActions = []
            for (const action of actions) action.resume()
            return
        }
        const resultNotice = (message, failure, type) => {
            const identify = device && !Array.isArray(message)
                && (device !== disk.dev || anyWorking || (banner.visible && banner.device !== device))
            notice(identify ? [ltr(device)].concat(message) : message, failure, device, type)
        }
        if (was === "benchmark" && tool) {
            if (msg.staleTarget) tool.close()
            else tool.complete(msg)
            refresh()
            return
        }
        if (was === "selftest" || was === "abortTest") {
            if (msg.staleTarget) tool?.close()
            else {
                const text = msg.error || (was === "selftest" ? qsTr("Self-test requested.") : qsTr("Stop requested."))
                if (tool?.visible) tool.testMessage = text
                else resultNotice(text, !!msg.error)
            }
            refresh()
            return
        }
        if (msg.staleTarget) {
            refresh()
            return
        }
        if (was === "unmount" && msg.unmountBusy) {
            resultNotice(qsTr("This partition is in use. Close any files or apps using it and try again."), true)
            refresh()
            return
        }
        if (was === "decrypt" && msg.passwordRequired) {
            if (!editor.visible && disk.id === msg.disk && disk.token === msg.token && vol.key === msg.key
                    && vol.encrypted && (vol.cleartext?.token || "") === (msg.mappingToken || "")) {
                editor.requestDecryptKey(!!msg.incorrectPassphrase)
            } else refresh()
            return
        }
        if (was === "mount" && msg.passwordRequired) {
            if (!editor.visible && disk.id === msg.disk && disk.token === msg.token && vol.key === msg.key
                    && vol.encrypted && !vol.unlocked)
                editor.begin("mount",qsTr("Mount Partition"),false)
            else refresh()
            return
        }
        if (was === "mount" && (msg.mountCancelled || msg.mountDenied)) {
            if (msg.mountDenied) resultNotice(qsTr("You don’t have permission to mount this partition."), true)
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
            resultNotice([
                qsTr("Unable to mount encrypted partition."),
                model && "\u2068" + model + "\u2069",
                details,
                qsTr("Incorrect password or recovery key.")
            ].filter(Boolean), true)
            refresh()
            return
        }
        if (msg.attachCancelled) {
            resultNotice(storageMessage("Image transfer was cancelled"), false, Kirigami.MessageType.Information)
        } else if (msg.workingImage) {
            resultNotice([msg.error, ltr(msg.workingImage)], true)
        } else if (was === "backup" && msg.backupCancelled) {
            resultNotice(cloning ? qsTr("Disk image cloning was cancelled")
                : msg.whole ? qsTr("Create disk image was cancelled") : qsTr("Create partition image was cancelled"),
                false, Kirigami.MessageType.Information)
        } else if (was === "restore" && msg.applyCancelled) {
            resultNotice(msg.whole ? qsTr("Apply disk image was cancelled") : qsTr("Apply partition image was cancelled"), false, Kirigami.MessageType.Information)
        } else if (was === "backup" && msg.unreadableSectors > 0 && !msg.error) {
            recovery.enqueue(msg)
        } else if (was === "backup" && msg.sourceChanged && !msg.error) {
            resultNotice(qsTr("Image saved, but the source changed during the copy. For a consistent backup, repeat with the source offline."), true, Kirigami.MessageType.Warning)
        } else if (msg.mountWarning) resultNotice(msg.mountWarning, true)
        else if (msg.error) resultNotice(msg.error, true)
        else {
            if (msg.select) preferred = msg.select
            if (!["eject", "closeTray", "standby", "wake"].includes(was))
                resultNotice(msg.message || qsTr("%1 completed.").arg(title), false)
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
        running: root.scanQueued && !root.scanning
        onTriggered: root.refresh()
    }
    // Refresh the visible drive view even when UDisks sends no change signal.
    // Keep the slower recovery scan when minimized or waiting for a drive.
    Timer {
        objectName: "inventoryTimer"
        interval: root.disk.id && root.visible && root.Window.window?.visible
                  && root.Window.window.visibility !== Window.Minimized ? 4000 : 15000
        repeat: true
        running: true
        onTriggered: root.scanQueued = true
    }
    Timer {
        interval: 40; repeat: true; running: root.jobs.length > 0
        onTriggered: {
            for (let i = 0; i < 128; ++i) {
                let packet = root.backend.poll()
                if (!packet) break
                root.finish(JSON.parse(packet))
            }
        }
    }
    Timer { id: dismiss; interval: 4500; onTriggered: banner.visible = false }
    Shortcut { sequences: [StandardKey.Open]; enabled: !editor.visible && !driveSettings.visible; onActivated: root.ask("attach", qsTr("Attach Disk Image")) }
    Shortcut { sequences: [StandardKey.New]; enabled: !editor.visible && !driveSettings.visible; onActivated: root.ask("newImage", qsTr("New Disk Image")) }

    RowLayout {
        anchors.fill: parent
        spacing: 0
        Rectangle {
            Layout.preferredWidth: Math.max(root.minimumSidebarWidth, Math.min(root.scaled(334), root.width * 0.29 + 24))
            Layout.fillHeight: true
            color: root.surface
            ColumnLayout {
                anchors.fill: parent
                spacing: 0
                RowLayout {
                    Layout.fillWidth: true
                    Layout.preferredHeight: 60
                    Layout.leftMargin: 19
                    Layout.rightMargin: 10
                    spacing: 8
                    Label { text: qsTr("Drives"); font.pixelSize: 19 + root.textGrowth; font.bold: true }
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
                        symbol: "list-add"; hint: qsTr("Disk images"); enabled: !root.globalJob
                        onClicked: imageMenu.popup(root.rtl ? 0 : width - imageMenu.width, height)
                        Menu {
                            id: imageMenu
                            property PopupScrollBar scrollBar: PopupScrollBar { popup: imageMenu }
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
                    // App Center's catalog leaves 28 px from the cards to the page edge.
                    readonly property int scrollInset: 28 - 10
                    readonly property int gutter: driveScroll.visible ? scrollInset : 0
                    ScrollBar.vertical: PageScrollBar {
                        id: driveScroll
                        objectName: "driveScroll"
                        surfaceColor: root.surface
                        Accessible.name: qsTr("Scroll drives")
                    }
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
                        leftInset: 10 + (root.rtl ? list.gutter : 0)
                        rightInset: 10 + (root.rtl ? 0 : list.gutter)
                        leftPadding: leftInset + 9
                        rightPadding: rightInset + 9
                        readonly property string device: root.ltr(modelData.display || modelData.dev)
                        readonly property var job: root.jobFor(modelData)
                        readonly property bool busy: !!job
                        height: Math.max(68, labels.implicitHeight + 20)
                        highlighted: modelData.id === root.disk.id
                        Accessible.name: [modelLabel.text, summaryLabel.text, device, entryIcon.statusText,
                                          busy ? job.title : ""].filter(Boolean).join(", ")
                        onClicked: root.selectDrive(modelData)
                        background: Rectangle {
                            color: entry.highlighted ? Qt.alpha(root.palette.highlight,0.2)
                                   : entry.hovered ? Qt.alpha(entry.palette.text,0.06) : "transparent"
                            radius: 11
                            border.width: entry.highlighted || entry.visualFocus ? 1 : 0
                            border.color: Qt.alpha(root.palette.highlight,0.72)
                        }
                        contentItem: RowLayout {
                            spacing: 12
                            DiskIcon {
                                id: entryIcon
                                objectName: "sidebarIcon" + entry.index
                                drive: entry.modelData
                                Accessible.ignored: true
                                Layout.preferredWidth: 42
                                Layout.preferredHeight: 42
                            }
                            ColumnLayout {
                                id: labels
                                Layout.fillWidth: true
                                Layout.minimumWidth: 0
                                spacing: 2
                                Label {
                                    id: modelLabel
                                    font.pixelSize: root.bodyPixels
                                    objectName: "driveModel" + entry.index
                                    text: root.title(entry.modelData)
                                    textFormat: Text.PlainText; font.bold: true
                                    wrapMode: Text.Wrap; Layout.fillWidth: true
                                    Layout.minimumWidth: 0
                                }
                                Label {
                                    id: summaryLabel
                                    font.pixelSize: root.bodyPixels
                                    objectName: "driveSummary" + entry.index
                                    text: root.subtitle(entry.modelData)
                                    visible: text.length > 0
                                    textFormat: Text.PlainText; opacity: 0.9
                                    wrapMode: Text.WordWrap; Layout.fillWidth: true
                                    Layout.minimumWidth: 0
                                }
                                Label {
                                    id: pathLabel
                                    font.pixelSize: root.bodyPixels
                                    objectName: "drivePath" + entry.index
                                    text: entry.device
                                    textFormat: Text.PlainText; opacity: 0.72
                                    wrapMode: Text.Wrap; Layout.fillWidth: true
                                    Layout.minimumWidth: 0
                                }
                            }
                            Loader {
                                objectName: "driveSpinner" + entry.index
                                active: entry.busy
                                visible: active
                                Layout.preferredWidth: 28
                                Layout.preferredHeight: 28
                                sourceComponent: root.busySpinner
                            }
                        }
                    }
                }
            }
        }
        Rectangle { color: root.line; width: 1; Layout.fillHeight: true }
        ColumnLayout {
            id: drivePane
            Layout.fillWidth: true; Layout.fillHeight: true
            spacing: 0
            readonly property int inset: 26
            Item {
                objectName: "emptyDrivePane"
                visible: !root.disk.id
                Layout.fillWidth: true
                Layout.fillHeight: true
                ColumnLayout {
                    objectName: "inventoryMessage"
                    anchors.centerIn: parent
                    width: Math.max(0, parent.width - 36)
                    spacing: 12

                    // Match Fluffinstall's empty drive list, including the badge position.
                    Item {
                        id: emptyDrive
                        objectName: "emptyDrive"
                        visible: root.loaded && !root.errorText
                        Layout.alignment: Qt.AlignHCenter
                        Layout.preferredWidth: 76
                        Layout.preferredHeight: 72
                        LayoutMirroring.enabled: false
                        LayoutMirroring.childrenInherit: true
                        Image {
                            objectName: "emptyDriveArtwork"
                            anchors.fill: parent
                            source: emptyDrive.visible ? Qt.resolvedUrl("../assets/drive-harddisk.svg") : ""
                            sourceSize: Qt.size(256, 256)
                            fillMode: Image.PreserveAspectFit
                            mipmap: true
                            opacity: 0.72
                        }
                        Kirigami.Icon {
                            objectName: "emptyDriveWarning"
                            anchors.right: parent.right
                            anchors.bottom: parent.bottom
                            width: 32
                            height: 32
                            source: "dialog-warning"
                        }
                    }
                    Label {
                        objectName: "inventoryCaption"
                        Layout.fillWidth: true
                        horizontalAlignment: Text.AlignHCenter
                        text: root.errorText || (root.loaded ? qsTr("No Drives were found") : qsTr("Looking for drives..."))
                        font.pixelSize: 18
                        font.weight: Font.DemiBold
                        opacity: 0.76
                        wrapMode: Text.Wrap
                        textFormat: Text.PlainText
                    }
                }
            }
            RowLayout {
                visible: !!root.disk.id
                Layout.fillWidth: true
                Layout.topMargin: 14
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
                        // Accommodate wider font fallbacks before wrapping a long model.
                        TextMetrics {
                            id: modelMetrics
                            text: headerModel.text
                            font.family: headerModel.font.family
                            font.bold: true
                            font.pixelSize: 24 + root.textGrowth
                        }
                        font.pixelSize: Math.min(modelMetrics.font.pixelSize, Math.max(20,
                            Math.floor(width * modelMetrics.font.pixelSize / Math.max(1, modelMetrics.advanceWidth))))
                        font.bold: true
                        maximumLineCount: 3
                        elide: Text.ElideRight
                        textFormat: Text.PlainText; wrapMode: Text.Wrap
                    }
                    Label {
                        objectName: "headerSummary"
                        font.pixelSize: root.bodyPixels
                        Layout.fillWidth: true
                        Layout.minimumWidth: 0
                        text: root.subtitle(root.disk)
                        visible: text.length > 0
                        textFormat: Text.PlainText; wrapMode: Text.WordWrap
                        opacity: 0.76
                    }
                }
                RowLayout {
                    Layout.alignment: Qt.AlignTop
                    // Center on the first model line, even when the name wraps.
                    Layout.topMargin: Math.round(headerText.y + (headerModel.height / Math.max(1, headerModel.lineCount) - implicitHeight) / 2)
                    spacing: 6
                    ActionButton {
                        objectName: "detachImage"
                        visible: !!root.disk.file
                        flat: true
                        symbol: "media-eject"
                        hint: qsTr("Detach Disk Image")
                        onClicked: root.ask("detach",hint,true)
                    }
                    ActionButton {
                        objectName: "ejectDrive"
                        readonly property bool emptyTray: !!root.disk.optical && !root.hasMedia(root.disk)
                        readonly property bool closing: emptyTray && !!root.disk.trayOpen
                        flat: true
                        hoverEnabled: true
                        visible: !root.disk.file && (!!root.disk.eject || !!root.disk.power)
                        enabled: !root.working && !root.disk.system
                        symbol: "media-eject"
                        iconRotation: closing ? 180 : 0
                        hint: closing ? qsTr("Close Tray") : emptyTray ? qsTr("Open Tray") : qsTr("Eject")
                        onClicked: root.submitDriveAction({op:closing ? "closeTray" : "eject",
                                               disk:root.disk.id, token:root.disk.token, whole:true}, hint)
                    }
                    ActionButton {
                        objectName: "driveOptionsButton"
                        flat: true
                        symbol: "application-menu"; hint: qsTr("Drive options")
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
                visible: !!root.disk.id
                Layout.fillWidth: true; Layout.fillHeight: true
                // Keep bottom padding when scrolling, but never scroll for padding alone.
                readonly property real bodyBottom: body.y + body.height
                contentHeight: bodyBottom > height ? bodyBottom + body.y : bodyBottom
                DriveView {
                    id: body
                    outerWheel: details.wheel
                    app: root
                    width: Math.max(0, details.width - 2 * drivePane.inset)
                    height: hasMedia ? implicitHeight : Math.max(implicitHeight, details.height - 2 * y)
                    anchors.horizontalCenter: parent.horizontalCenter
                    y: 10
                }
            }
        }
    }
    // Keep notifications out of the layout so showing or dismissing them
    // never changes the scroll range. Leave active job controls accessible.
    Rectangle {
        width: Math.max(0, Math.min(580, drivePane.width - 2 * drivePane.inset))
        x: drivePane.x + Math.round((drivePane.width - width) / 2)
        anchors.bottom: parent.bottom
        anchors.bottomMargin: 14 + (jobPanel.visible ? jobPanel.height + 8 : 0)
        height: banner.visible ? banner.height : 0
        radius: 5
        color: root.color
        MouseArea {
            anchors.fill: parent
            acceptedButtons: Qt.AllButtons
        }
        Kirigami.InlineMessage {
            id: banner
            objectName: "statusBanner"
            property string device: ""
            onVisibleChanged: if (!visible && root.notices.length) Qt.callLater(root.nextNotice)
            width: parent.width
            showCloseButton: true
            visible: false
        }
    }
    ColumnLayout {
        parent: drivePane
        Layout.alignment: Qt.AlignHCenter
        Layout.fillWidth: true
        Layout.maximumWidth: 580
        Layout.maximumHeight: implicitHeight
        Layout.leftMargin: drivePane.inset
        Layout.rightMargin: Layout.leftMargin
        Layout.topMargin: implicitHeight > 0 ? 8 : 0
        Layout.bottomMargin: implicitHeight > 0 ? 14 : 0
        Pane {
            id: jobPanel
            objectName: "jobPanel"
            visible: root.jobActive && root.pending !== "benchmark" && (!root.jobDriveId || root.jobDriveId === root.disk.id)
            Layout.fillWidth: true
            background: Rectangle { radius: 10; color: root.palette.base; border.color: root.line }
            contentItem: RowLayout {
                ColumnLayout {
                    Layout.fillWidth: true
                    Layout.minimumWidth: 0
                    RowLayout {
                        Layout.fillWidth: true
                        Label {
                            objectName: "jobLabel"
                            Layout.fillWidth: true
                            Layout.minimumWidth: 0
                            text: root.finishingEncryption ? (root.pending === "decrypt" ? qsTr("Finishing decryption...") : qsTr("Finishing encryption..."))
                                : root.finishingImage ? qsTr("Finishing...")
                                : root.checkingImage ? qsTr("Verifying XZ image...")
                                : root.pending === "detach" && root.imaging ? qsTr("Reading and compressing data...") : root.jobTitle
                            textFormat: Text.PlainText
                            wrapMode: Text.Wrap
                            font.bold: true
                        }
                        Label {
                            objectName: "jobPercent"
                            visible: root.measuredTransfer && root.progress >= 0 && !root.finishingImage
                            text: root.ltr(qsTr("%1%").arg(Math.floor(root.progress * 100).toLocaleString(Qt.locale(),"f",0)))
                            font.bold: true
                        }
                    }
                    Label {
                        visible: root.unreadableSectors > 0
                        Layout.fillWidth: true
                        text: qsTr("Unreadable sectors: %1").arg(root.unreadableSectors.toLocaleString(Qt.locale(), "f", 0))
                        color: Kirigami.Theme.neutralTextColor
                        wrapMode: Text.Wrap
                    }
                    Item {
                        Layout.fillWidth: true
                        Layout.minimumWidth: 0
                        implicitHeight: jobProgress.implicitHeight
                        DriveProgressBar {
                            id: jobProgress
                            objectName: "jobProgress"
                            anchors.fill: parent
                            indeterminate: root.progress < 0
                            visible: !indeterminate
                            value: Math.max(0, root.progress)
                        }
                        Rectangle {
                            id: jobTrack
                            objectName: "jobTrack"
                            anchors.centerIn: parent
                            width: Math.max(0, parent.width - 4)
                            height: 8
                            radius: height / 2
                            visible: jobProgress.indeterminate
                            color: Qt.alpha(root.palette.windowText, root.color.hslLightness < 0.5 ? 0.31 : 0.16)
                            Accessible.role: Accessible.ProgressBar
                            Accessible.name: root.jobTitle
                            property real phase: 0
                            SequentialAnimation on phase {
                                running: jobTrack.visible && root.jobActive
                                loops: Animation.Infinite
                                NumberAnimation { from: 0; to: 1; duration: 1200; easing.type: Easing.InOutSine }
                                NumberAnimation { from: 1; to: 0; duration: 1200; easing.type: Easing.InOutSine }
                            }
                            Rectangle {
                                objectName: "jobSegment"
                                width: Math.round(parent.width * 0.22)
                                x: (parent.width - width) * (root.rtl ? 1 - parent.phase : parent.phase)
                                height: parent.height
                                radius: parent.radius
                                color: Kirigami.Theme.focusColor
                            }
                        }
                    }
                    RowLayout {
                        visible: root.showSpeed
                        Layout.fillWidth: true
                        Label {
                            objectName: "jobRate"
                            Layout.fillWidth: true
                            text: root.ltr(qsTr("%1/s").arg(root.size(root.bytesPerSecond)))
                        }
                        Label {
                            objectName: "jobTimeLeft"
                            visible: root.secondsLeft > 0
                            text: root.timeLeft(root.secondsLeft)
                        }
                    }
                    Label {
                        objectName: "jobWait"
                        visible: root.measuredTransfer && !root.finishingEncryption && !root.finishingImage && (root.cancelRequested || root.waitingForDrive)
                        Layout.fillWidth: true
                        wrapMode: Text.Wrap
                        text: root.cancelRequested
                            ? (root.pending === "restore" && !root.checkingImage && root.progress >= 0
                                ? qsTr("Waiting for the current write to finish...") : qsTr("Stopping the operation..."))
                            : root.checkingImage ? qsTr("Checking the image...")
                            : root.pending === "backup" ? qsTr("Reading and compressing data...") : qsTr("Waiting for the drive...")
                    }
                }
                Button {
                    objectName: "cancelJob"
                    visible: root.imaging && !root.finishingImage
                    enabled: !root.cancelRequested
                    icon.name: "dialog-cancel"
                    text: root.cancelRequested ? qsTr("Canceling...") : qsTr("Cancel")
                    onClicked: root.currentJob?.cancel()
                }
            }
        }
    }
    DriveDialog {
        id: recovery
        objectName: "imageRecovery"
        property var waiting: []
        function enqueue(msg) {
            if (report.jobId || visible) waiting.push(msg)
            else {
                report = msg
                open()
            }
        }
        function resolve(discard) {
            const error = root.backend.resolveIncompleteImage(report.jobId, discard)
            if (waiting.length) report = waiting.shift()
            else {
                report = {}
                close()
            }
            if (error) root.notice(root.storageMessage(error),true)
        }
        onClosed: {
            // The window close button keeps only the image just shown.
            if (report.jobId) root.backend.resolveIncompleteImage(report.jobId, false)
            report = {}
            if (waiting.length) showNext.restart()
        }
        property Timer showNext: Timer {
            interval: 1
            onTriggered: if (recovery.waiting.length && !recovery.visible)
                recovery.enqueue(recovery.waiting.shift())
        }
        property var report: ({})
        owner: root
        font.pixelSize: root.bodyPixels
        width: Math.min(root.scaled(520), root.width - 28)
        title: qsTr("Image Created with Read Errors")
        contentItem: RowLayout {
            spacing: 12
            Kirigami.Icon {
                source: "dialog-warning"
                Layout.preferredWidth: 32
                Layout.preferredHeight: 32
                Layout.alignment: Qt.AlignTop
            }
            ColumnLayout {
                spacing: 8
                Label {
                    Layout.fillWidth: true
                    text: root.ltr(recovery.report.imagePath)
                    font.bold: true
                    textFormat: Text.PlainText
                    wrapMode: Text.Wrap
                    maximumLineCount: 4
                    elide: Text.ElideMiddle
                }
                Label {
                    objectName: "recoverySummary"
                    Layout.fillWidth: true
                    wrapMode: Text.Wrap
                    textFormat: Text.PlainText
                    text: {
                        const r = recovery.report
                        if (!r.imageBytes) return ""
                        const percent = 100 * r.unreadableBytes / r.imageBytes
                        const ratio = percent < 0.01 ? qsTr("less than 0.01%") : qsTr("%1%").arg(percent.toLocaleString(Qt.locale(),"f",2))
                        return qsTr("Unreadable sectors: %1 (%2, %3 of the image).")
                            .arg(r.unreadableSectors.toLocaleString(Qt.locale(),"f",0))
                            .arg(root.ltr(root.size(r.unreadableBytes))).arg(ratio)
                    }
                }
                Label {
                    Layout.fillWidth: true
                    wrapMode: Text.Wrap
                    text: qsTr("Drives replaced unreadable data with zeros. Some files may be damaged or missing.")
                }
            }
        }
        footer: DialogButtonBox {
            Button {
                objectName: "keepImage"
                text: qsTr("Keep Image")
                icon.name: "dialog-ok"
                DialogButtonBox.buttonRole: DialogButtonBox.ActionRole
                onClicked: recovery.resolve(false)
            }
            Button {
                objectName: "discardImage"
                text: qsTr("Delete Image")
                icon.name: "user-trash"
                DialogButtonBox.buttonRole: DialogButtonBox.ActionRole
                onClicked: recovery.resolve(true)
            }
        }
    }
    DriveDialog {
        id: about
        objectName: "aboutDialog"
        owner: root
        title: qsTr("About Drives")
        font.pixelSize: root.bodyPixels
        width: Math.min(root.scaled(420), root.width - 28)
        footer: DialogButtonBox {
            alignment: Qt.AlignRight
            Button {
                objectName: "githubPageButton"
                text: qsTr("GitHub Page")
                icon.name: "internet-web-browser"
                Accessible.name: qsTr("Open GitHub Page")
                ToolTip.visible: hovered
                ToolTip.text: qsTr("Open the project on GitHub")
                DialogButtonBox.buttonRole: DialogButtonBox.ActionRole
                onClicked: Qt.openUrlExternally("https://github.com/FluffNet/flufflinux-drives")
            }
            Button {
                objectName: "aboutOk"
                text: qsTr("OK")
                icon.name: "dialog-ok"
                DialogButtonBox.buttonRole: DialogButtonBox.AcceptRole
            }
        }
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
                font.pixelSize: 24 + root.textGrowth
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
                text: qsTr("Copyright © 2027 %1").arg(root.ltr(Qt.application.organization))
                textFormat: Text.PlainText
                wrapMode: Text.Wrap
            }
        }
    }
    DriveSettings { id: driveSettings; objectName: "driveSettings"; app: root }
    OperationDialog { id: editor; objectName: "operation"; app: root }
    property var toolWindows: []
    Component { id: benchmarkFactory; BenchmarkDialog { objectName: "benchmark"; app: root } }
    Component { id: reportFactory; ReportDialog { objectName: "results"; app: root; driveView: body } }
    function openTool(op) {
        if (!disk.id) return null
        const benchmark = op === "benchmark"
        if (benchmark && disk.file) return null
        const existing = toolWindows.find(p => (p instanceof BenchmarkDialog) === benchmark
            && p.drive.id === disk.id && p.drive.token === disk.token)
        if (existing) {
            existing.bringForward()
            return existing
        }
        const factory = benchmark ? benchmarkFactory : reportFactory
        const panel = factory.createObject(root, {drive:disk})
        if (!panel) return null
        toolWindows = [...toolWindows, panel]
        panel.closed.connect(() => {
            for (const job of jobs) if (job.tool === panel) job.tool = null
            toolWindows = toolWindows.filter(p => p !== panel)
            panel.destroy()
        })
        panel.begin()
        return panel
    }
    function closeTools() {
        for (const panel of toolWindows) panel.close()
    }
}
