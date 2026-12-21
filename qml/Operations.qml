import QtQuick
import QtQuick.Controls

Menu {
    id: menu
    modal: true
    onAboutToShow: app.activeMenu = menu
    onClosed: if (app.activeMenu === menu) app.activeMenu = null
    required property var app
    required property bool whole
    readonly property var d: app.disk
    readonly property var v: whole ? d : app.vol
    readonly property bool writable: !!v.size && !v.ro && !v.system && !v.container
    readonly property bool offline: writable && !v.busy
    readonly property var items: [
        ["initialize",qsTr("Format Disk..."),"drive-harddisk",whole,offline],
        ["format",qsTr("Format Partition..."),"drive-harddisk",!whole,offline],
        ["create",qsTr("Create Partition..."),"list-add",!whole && !!v.free,offline],
        ["name",qsTr("Edit Partition Name..."),"edit-rename",!whole && v.number && d.table === "gpt",writable],
        ["type",qsTr("Edit Partition Type..."),"document-edit",!whole && v.number,offline],
        ["flags",qsTr("Edit Partition Flags..."),"flag",!whole && v.number,offline],
        ["resize",qsTr("Resize Partition..."),"transform-scale",!whole && v.number && ["ext2","ext3","ext4"].includes(v.fs),offline],
        ["label",qsTr("Edit Filesystem Label..."),"edit-rename",!whole && (v.filesystem || v.swap),writable],
        ["check",qsTr("Check Filesystem..."),"tools-check-spelling",!whole && v.filesystem,!v.busy],
        ["repair",qsTr("Repair Filesystem..."),"tools-wizard",!whole && v.filesystem,offline],
        ["ownership",qsTr("Take Ownership..."),"user-identity",!whole && v.filesystem,writable],
        ["fstab",qsTr("Edit Mount Options..."),"configure",!whole && v.filesystem,writable],
        ["passphrase",qsTr("Change Passphrase..."),"document-encrypt",!whole && v.encrypted,writable],
        ["crypttab",qsTr("Edit Encryption Options..."),"configure",!whole && v.encrypted,writable],
        ["smart",qsTr("SMART Data..."),"utilities-system-monitor",whole && d.smart,d.smartEnabled],
        ["smartEnable",d.smartEnabled ? qsTr("Disable SMART...") : qsTr("Enable SMART..."),"settings-configure",whole && d.smart && d.ata,true],
        ["selftest",qsTr("Start SMART Self-Test..."),"media-playback-start",whole && d.smart,d.smartEnabled],
        ["abortTest",qsTr("Stop SMART Self-Test..."),"media-playback-stop",whole && d.smart,d.testStatus === "inprogress"],
        ["settings",qsTr("Drive Settings..."),"configure",whole && d.ata,true],
        ["standby",qsTr("Standby..."),"media-playback-pause",whole && d.ata,!d.busy],
        ["wake",qsTr("Wake Up..."),"media-playback-start",whole && d.ata,true],
        ["backup",whole ? qsTr("Create Disk Image...") : qsTr("Create Partition Image..."),"document-save-as",true,!!v.size && !v.busy],
        ["restore",whole ? qsTr("Restore Disk Image...") : qsTr("Restore Partition Image..."),"document-open",true,offline],
        ["benchmark",whole ? qsTr("Benchmark Disk...") : qsTr("Benchmark Partition..."),"speedometer",true,!!v.size],
        ["autoclear",qsTr("Automatic Detach..."),"media-eject",whole && d.file,true]
    ].filter(item => !!item[3])
    Instantiator {
        model: menu.items
        delegate: MenuItem {
            required property var modelData
            text: modelData[1]; icon.name: modelData[2]
            enabled: !!modelData[4]
            onTriggered: menu.app.ask(modelData[0],text.slice(0,-3),menu.whole)
        }
        onObjectAdded: (index, object) => menu.insertItem(index, object)
        onObjectRemoved: (index, object) => menu.removeItem(object)
    }
}
