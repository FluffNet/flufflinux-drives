pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

ColumnLayout {
    id: editor
    required property string table
    required property var partition
    required property bool editingType
    required property bool editingFlags
    required property bool readOnly
    property var changes: ({})
    signal codeSelected(string code)
    signal edited()
    readonly property bool gpt: table === "gpt"
    readonly property bool known: gpt || table === "dos"
    readonly property bool customType: !known || !types.currentValue
    readonly property bool rawFlags: !known || raw.checked
    readonly property var flagDefinitions: !editingFlags || !known ? [] : gpt ? [
        {bit:0, name:qsTr("System partition")}, {bit:2, name:qsTr("Legacy BIOS bootable")},
        {bit:60, name:qsTr("Read only")}, {bit:62, name:qsTr("Hidden")},
        {bit:63, name:qsTr("Do not automount")}
    ] : [{bit:7, name:qsTr("Bootable")}]
    visible: editingType || editingFlags
    Layout.fillWidth: true
    spacing: 6

    function reset() {
        changes = {}
        raw.checked = false
        const index = types.indexOfValue((partition.partType || "").toLowerCase())
        types.currentIndex = index < 0 ? types.count - 1 : index
    }
    Label {
        objectName: "currentTypeName"
        visible: editor.readOnly && editor.editingType && !editor.customType
        text: types.currentText
        Layout.fillWidth: true
        wrapMode: Text.Wrap
    }
    DriveComboBox {
        id: types
        objectName: "partitionTypePreset"
        visible: editor.editingType && editor.known && !editor.readOnly
        Layout.fillWidth: true
        Accessible.name: qsTr("Partition type")
        textRole: "name"
        valueRole: "code"
        model: (editor.gpt ? [
            {name:qsTr("Linux filesystem"), code:"0fc63daf-8483-4772-8e79-3d69d8477de4"},
            {name:qsTr("Microsoft basic data"), code:"ebd0a0a2-b9e5-4433-87c0-68b6b72699c7"},
            {name:qsTr("EFI System"), code:"c12a7328-f81f-11d2-ba4b-00a0c93ec93b"},
            {name:qsTr("Linux swap"), code:"0657fd6d-a4ab-43c4-84e5-0933c84b4f4f"},
            {name:"Linux LUKS", code:"ca7d7ccb-63ed-4c53-861c-1742536059cc"},
            {name:"Linux LVM", code:"e6d6d379-f507-44c2-a23c-238f2a3df928"},
            {name:"Linux RAID", code:"a19d880f-05fc-4d3b-a006-743f0f84911e"}
        ] : [
            {name:qsTr("Linux filesystem"), code:"0x83"},
            {name:"FAT32", code:"0x0b"},
            {name:"FAT32 (LBA)", code:"0x0c"},
            {name:"NTFS / exFAT", code:"0x07"},
            {name:qsTr("EFI System"), code:"0xef"},
            {name:qsTr("Linux swap"), code:"0x82"},
            {name:"Linux LVM", code:"0x8e"},
            {name:"Linux RAID", code:"0xfd"}
        ]).concat([{name:qsTr("Custom"), code:""}])
        onActivated: editor.codeSelected(currentValue || editor.partition.partType || "")
    }
    Label {
        objectName: "currentFlagNames"
        visible: editor.readOnly && editor.editingFlags && !!text
        Layout.fillWidth: true
        wrapMode: Text.Wrap
        textFormat: Text.PlainText
        text: {
            if (!editor.readOnly || !editor.editingFlags) return ""
            if (editor.partition.flags === "0") return qsTr("No flags set")
            return (editor.partition.flagBits || []).map(bit =>
                editor.flagDefinitions.find(flag => flag.bit === bit)?.name ?? qsTr("Bit %1").arg(bit)
            ).join(", ")
        }
    }
    GridLayout {
        visible: editor.editingFlags && !editor.rawFlags && !editor.readOnly
        columns: 2
        Layout.fillWidth: true
        columnSpacing: 15
        rowSpacing: 1
        Repeater {
            model: editor.readOnly ? [] : editor.flagDefinitions
            CheckBox {
                required property var modelData
                Layout.fillWidth: true
                objectName: "flag_" + modelData.bit
                text: modelData.name
                readonly property bool original: !!editor.partition.flagBits?.includes(modelData.bit)
                checked: editor.changes[modelData.bit] ?? original
                onToggled: {
                    const next = Object.assign({},editor.changes)
                    if (checked === original) delete next[modelData.bit]
                    else next[modelData.bit] = checked
                    editor.changes = next
                    editor.edited()
                }
            }
        }
    }
    CheckBox {
        id: raw
        objectName: "rawFlags"
        visible: editor.editingFlags && editor.known && !editor.readOnly
        text: qsTr("Enter a custom flag value")
        onToggled: {
            editor.changes = {}
            editor.codeSelected(editor.partition.flags || "0")
        }
    }
    TextEdit {
        objectName: "currentMetadataValue"
        visible: editor.readOnly
        Layout.fillWidth: true
        Layout.minimumWidth: 0
        readOnly: true
        selectByMouse: true
        textFormat: TextEdit.PlainText
        horizontalAlignment: TextEdit.AlignLeft
        wrapMode: TextEdit.Wrap
        color: palette.text
        text: editor.editingType ? editor.partition.partType || qsTr("Unknown")
              : qsTr("Flags (decimal): %1").arg(editor.partition.flags ?? qsTr("Unknown"))
    }
}
