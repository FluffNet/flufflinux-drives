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
    readonly property bool canCheckPower: whole && app.supportsPowerControl(d)
    readonly property var v: whole ? d : app.vol
    readonly property var fs: v.cleartext || v
    readonly property bool fsWritable: writable && !fs.ro && !fs.system
    readonly property bool writable: !d.ro && !!v.size && !v.ro && !v.system && !v.container
    readonly property bool offline: writable && !v.busy
    // Take a snapshot when opening settings. An inventory refresh must never
    // silently redirect an edit to a different partition.
    readonly property var tools: whole || v.free || !v.key ? [] : [
        {op:"name", group:qsTr("Partition"), label:qsTr("Name"),
            show:v.number && d.table === "gpt", enabled:writable},
        {op:"type", group:qsTr("Partition"), label:qsTr("Type"),
            show:v.number, enabled:offline},
        {op:"flags", group:qsTr("Partition"), label:qsTr("Flags"),
            show:v.number, enabled:offline},
        {op:"resize", group:qsTr("Partition"), label:qsTr("Resize"),
            show:v.number && ["ext2","ext3","ext4"].includes(v.fs), enabled:offline},
        {op:"label", group:qsTr("Filesystem"), label:qsTr("Label"),
            show:fs.filesystem || fs.swap, enabled:fsWritable},
        {op:"check", group:qsTr("Filesystem"), label:qsTr("Check"),
            show:fs.filesystem, enabled:!fs.busy},
        {op:"repair", group:qsTr("Filesystem"), label:qsTr("Repair"),
            show:fs.filesystem, enabled:fsWritable && !fs.busy},
        {op:"ownership", group:qsTr("Filesystem"), label:qsTr("Ownership"),
            show:fs.filesystem, enabled:fsWritable},
        {op:"fstab", group:qsTr("Mount"), label:qsTr("Mount Options"),
            show:fs.filesystem, enabled:fsWritable},
        {op:"encrypt", group:qsTr("Encryption"), label:qsTr("Encrypt"),
            show:v.filesystem && !v.encrypted && !v.container && (!v.backing || v.backing === "/")
                && (!d.backing || d.backing === "/") && ["btrfs","ext4","ext3","ext2"].includes(v.fs),
            enabled:!d.ro && !v.ro && !v.held && !v.crypttab && v.size >= 320 * 1024 ** 2},
        {op:"passphrase", group:qsTr("Encryption"), label:qsTr("Passphrase"),
            show:v.encrypted, enabled:writable},
        {op:"crypttab", group:qsTr("Encryption"), label:qsTr("Unlock Options"),
            show:v.encrypted, enabled:writable},
        {op:"backup", group:qsTr("Images"), label:qsTr("Create Image"),
            show:!v.container, enabled:!!v.size && !v.busy},
        {op:"restore", group:qsTr("Images"), label:qsTr("Apply Image"),
            show:!v.container, enabled:offline}
    ].filter(tool => tool.show)
    readonly property var items: [
        ["benchmark",qsTr("Benchmark Drive..."),"speedometer",whole,!!d.size],
        ["partitionSettings",qsTr("Partition Settings..."),"configure",tools.length > 0,true],
        ["smart",qsTr("Drive Health Status"),"utilities-system-monitor",whole && d.smart,true],
        ["settings",qsTr("Drive Settings..."),"configure",whole && d.ata && !d.optical && Object.keys(d.settings || {}).length > 0,true],
        ["standby",qsTr("Standby"),"media-playback-pause",canCheckPower && d.sleeping === false,!d.busy && !d.system],
        ["wake",qsTr("Wake Up"),"media-playback-start",canCheckPower && d.sleeping === true,true],
        ["backup",qsTr("Create Disk Image..."),"document-save-as",whole && !v.container,!!v.size && !v.busy],
        ["restore",qsTr("Apply Disk Image..."),"document-open",whole && !v.container,offline && !d.ro],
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
            onTriggered: if (modelData[0] === "partitionSettings") menu.app.openPartitionSettings(menu.tools)
                         else menu.app.ask(modelData[0],text.replace(/\.\.\.$/, ""),menu.whole)
        }
        onObjectAdded: (index, object) => menu.insertItem(index, object)
        onObjectRemoved: (index, object) => menu.removeItem(object)
    }
}
