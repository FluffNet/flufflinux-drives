import QtQuick
import QtQuick.Controls

Menu {
    id: operations
    property PopupScrollBar scrollBar: PopupScrollBar { popup: operations }
    modal: true
    // Measure actions directly. KDE's popup list can otherwise size itself
    // from the closing menu while a rescan replaces the actions.
    contentWidth: {
        let widest = 1
        for (let i = 0; i < count; ++i)
            widest = Math.max(widest, itemAt(i)?.implicitWidth ?? 0)
        return Math.ceil(widest)
    }
    onAboutToShow: {
        app.activeMenu = operations
        // ATA power transitions do not always signal an inventory change.
        if (canCheckPower) app.scanQueued = true
    }
    onClosed: if (app.activeMenu === operations) app.activeMenu = null
    required property var app
    required property bool whole
    readonly property var d: app.disk
    readonly property bool canCheckPower: whole && app.supportsPowerControl(d)
    readonly property var v: whole ? d : app.vol
    readonly property var fs: v.cleartext || v
    readonly property bool rootFilesystem: fs.mount === "/" || !!fs.mounts?.includes("/")
        || fs.fstab?.dir === "/" || !!fs.fstab?.entries?.some(entry => entry.dir === "/")
    readonly property bool fsWritable: writable && !fs.ro && !fs.system
    readonly property bool writable: !d.ro && !!v.size && !v.ro && !v.system && !v.container
    readonly property bool offline: writable && !v.busy
    readonly property int encryptionMinMiB: ["ext2","ext3","ext4","exfat"].includes(v.fs) ? 128 : 320
    readonly property bool dataFilesystem: ["exfat","ntfs"].includes(v.fs)
        || (v.fs === "vfat" && v.version === "FAT32")
    readonly property bool imageTarget: !v.container && (whole || (!!v.key && !v.free))
    // Take a snapshot when opening settings. An inventory refresh must never
    // silently redirect an edit to a different partition.
    readonly property var tools: whole || v.free || !v.key ? [] : [
        {op:"type", group:qsTr("Partition"), label:qsTr("Type"),
            show:v.number, enabled:offline},
        {op:"flags", group:qsTr("Partition"), label:qsTr("Flags"),
            show:v.number, enabled:offline},
        {op:"label", group:qsTr("Filesystem"), label:qsTr("Label"),
            show:fs.filesystem || fs.swap, enabled:fsWritable},
        {op:fsWritable ? "repair" : "check", group:qsTr("Filesystem"),
            label:fsWritable ? qsTr("Check and Repair") : qsTr("Check"),
            show:fs.filesystem, enabled:!fs.busy},
        {op:"ownership", group:qsTr("Filesystem"), label:qsTr("Ownership"),
            show:fs.filesystem, enabled:fsWritable},
        {op:"fstab", group:qsTr("Mount"), label:qsTr("Mount Options"),
            show:fs.filesystem && !d.file && !rootFilesystem, enabled:fsWritable},
        {op:"encrypt", group:qsTr("Encryption"), label:qsTr("Encrypt"),
            show:v.filesystem && !v.encrypted && !v.container && (!v.backing || v.backing === "/")
                && (!d.backing || d.backing === "/") && (["btrfs","ext4","ext3","ext2","xfs"].includes(v.fs)
                    || (dataFilesystem && !v.system && !["c12a7328-f81f-11d2-ba4b-00a0c93ec93b","0xef","0x27","0x42",
                        "e3c9e316-0b5c-4db8-817d-f92df00215ae",
                        "de94bba4-06d1-4d40-a16a-bfd50179d6ac"].includes((v.partType || "").toLowerCase()))),
            enabled:!d.ro && !v.ro && !v.held && !v.crypttab && v.size >= encryptionMinMiB * 1024 ** 2, minMiB:encryptionMinMiB},
        {op:"decrypt", group:qsTr("Encryption"), label:qsTr("Decrypt"),
            show:v.encrypted && v.fs === "crypto_LUKS" && v.version === "2" && v.number,
            enabled:writable && !v.crypttab?.multiple && !v.crypttab?.keyfile
                && (!v.unlocked || (!!v.cleartext?.filesystem && fsWritable && !fs.held))},
        {op:"passphrase", group:qsTr("Encryption"), label:qsTr("Passphrase"),
            show:v.encrypted, enabled:writable},
        {op:"crypttab", group:qsTr("Encryption"), label:qsTr("Unlock Options"),
            show:v.encrypted, enabled:writable}
    ].filter(tool => tool.show)
    readonly property var items: !whole && app.unknownVolume(v) ? [] : [
        ["benchmark",qsTr("Benchmark Drive..."),"speedometer",whole && !d.file,!!d.size],
        ["partitionSettings",qsTr("Partition Settings..."),"configure",tools.length > 0,true],
        ["resize",qsTr("Resize..."),"transform-scale",!whole && writable && !!v.resize,true],
        ["smart",qsTr("Drive Health Status"),"utilities-system-monitor",whole && d.smart,true],
        ["settings",qsTr("Drive Settings..."),"configure",whole && d.ata && !d.optical && Object.keys(d.settings || {}).length > 0,true],
        ["standby",qsTr("Standby"),"media-playback-pause",canCheckPower && d.sleeping === false,!d.busy && !d.system],
        ["wake",qsTr("Wake Up"),"media-playback-start",canCheckPower && d.sleeping === true,true],
        ["backup",!whole ? qsTr("Create Partition Image...")
            : d.file ? qsTr("Clone Disk Image...") : qsTr("Create Disk Image..."),
            "document-save-as",imageTarget,!!v.size],
        ["restore",whole ? qsTr("Apply Disk Image...") : qsTr("Apply Partition Image..."),
            "document-open",imageTarget,offline],
        ["initialize",d.file ? qsTr("Format Disk Image...") : qsTr("Format Drive..."),"drive-harddisk",whole,writable],
        ["format",qsTr("Format Partition..."),"drive-harddisk",!whole && !v.free,writable && !d.ro]
    ].filter(item => !!item[3])
    Instantiator {
        model: operations.items
        delegate: MenuItem {
            required property var modelData
            text: modelData[1]; icon.name: modelData[2]
            enabled: !!modelData[4] && (!operations.app.working || ["benchmark","smart"].includes(modelData[0]))
            onTriggered: if (modelData[0] === "partitionSettings") operations.app.openPartitionSettings(operations.tools)
                         else if (modelData[0] === "resize") operations.app.ask("resize", qsTr("Resize Partition"), false)
                         else operations.app.ask(modelData[0],text.replace(/\.\.\.$/, ""),operations.whole)
        }
        onObjectAdded: (index, object) => operations.insertItem(index, object)
        onObjectRemoved: (index, object) => operations.removeItem(object)
    }
}
