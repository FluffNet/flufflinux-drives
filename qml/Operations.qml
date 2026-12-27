import QtQuick
import QtQuick.Controls

Menu {
    id: menu
    property PopupScrollBar scrollBar: PopupScrollBar { popup: menu }
    modal: true
    onAboutToShow: {
        app.activeMenu = menu
        // ATA power transitions do not always signal an inventory change.
        if (canCheckPower) app.scanQueued = true
    }
    onClosed: if (app.activeMenu === menu) app.activeMenu = null
    required property var app
    required property bool whole
    readonly property var d: app.disk
    readonly property bool canCheckPower: whole && !!d.ata && !!d.pmSupported && !!d.rotational && !d.optical
    readonly property var v: whole ? d : app.vol
    readonly property var fs: v.cleartext || v
    readonly property bool fsWritable: writable && !fs.ro && !fs.system
    readonly property bool writable: !!v.size && !v.ro && !v.system && !v.container
    readonly property bool offline: writable && !v.busy
    readonly property var items: [
        ["benchmark",qsTr("Benchmark Drive..."),"speedometer",whole,!!d.size],
        ["create",qsTr("Create Partition..."),"list-add",!whole && !!v.free,offline],
        ["name",qsTr("Edit Partition Name..."),"edit-rename",!whole && v.number && d.table === "gpt",writable],
        ["type",qsTr("Edit Partition Type..."),"document-edit",!whole && v.number,offline],
        ["flags",qsTr("Edit Partition Flags..."),"flag",!whole && v.number,offline],
        ["resize",qsTr("Resize Partition..."),"transform-scale",!whole && v.number && ["ext2","ext3","ext4"].includes(v.fs),offline],
        ["label",qsTr("Edit Filesystem Label..."),"edit-rename",!whole && (fs.filesystem || fs.swap),fsWritable],
        ["check",qsTr("Check Filesystem..."),"tools-check-spelling",!whole && fs.filesystem,!fs.busy],
        ["repair",qsTr("Repair Filesystem..."),"tools-wizard",!whole && fs.filesystem,fsWritable && !fs.busy],
        ["ownership",qsTr("Take Ownership..."),"user-identity",!whole && fs.filesystem,fsWritable],
        ["fstab",qsTr("Edit Mount Options..."),"configure",!whole && fs.filesystem,fsWritable],
        ["encrypt",qsTr("Encrypt Partition..."),"document-encrypt",
            !whole && v.filesystem && !v.encrypted && !v.free && !v.container
                && (!v.backing || v.backing === "/") && (!d.backing || d.backing === "/")
                && ["btrfs","ext4","ext3","ext2"].includes(v.fs),
            !d.ro && !v.ro && !v.held && !v.crypttab && v.size >= 320 * 1024 ** 2],
        ["passphrase",qsTr("Change Passphrase..."),"document-encrypt",!whole && v.encrypted,writable],
        ["crypttab",qsTr("Edit Encryption Options..."),"configure",!whole && v.encrypted,writable],
        ["smart",qsTr("Drive Health Status"),"utilities-system-monitor",whole && d.smart,true],
        ["smartEnable",d.smartEnabled ? qsTr("Disable SMART...") : qsTr("Enable SMART..."),"settings-configure",whole && d.smart && d.ata,true],
        ["settings",qsTr("Drive Settings..."),"configure",whole && d.ata,true],
        ["standby",qsTr("Standby..."),"media-playback-pause",canCheckPower && d.sleeping === false,!d.busy && !d.system],
        ["wake",qsTr("Wake Up..."),"media-playback-start",canCheckPower && d.sleeping === true,true],
        ["backup",whole ? qsTr("Create Disk Image...") : qsTr("Create Partition Image..."),"document-save-as",true,!!v.size && !v.busy],
        ["restore",whole ? qsTr("Restore Disk Image...") : qsTr("Restore Partition Image..."),"document-open",true,offline],
        ["autoclear",qsTr("Automatic Detach..."),"media-eject",whole && d.file,true],
        ["initialize",qsTr("Format Drive..."),"drive-harddisk",whole,writable],
        ["format",qsTr("Format Partition..."),"drive-harddisk",!whole && !v.free,writable && !d.ro]
    ].filter(item => !!item[3])
    Instantiator {
        model: menu.items
        delegate: MenuItem {
            required property var modelData
            text: modelData[1]; icon.name: modelData[2]
            enabled: !!modelData[4]
            onTriggered: menu.app.ask(modelData[0],text.replace(/\.\.\.$/, ""),menu.whole)
        }
        onObjectAdded: (index, object) => menu.insertItem(index, object)
        onObjectRemoved: (index, object) => menu.removeItem(object)
    }
}
