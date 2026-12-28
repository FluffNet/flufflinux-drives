pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

ColumnLayout {
    id: editor
    Layout.fillWidth: true
    spacing: 6
    required property var form
    property var saved: null
    readonly property bool automatic: defaults.checked
    readonly property string directory: point.text
    readonly property string options: raw.text
    readonly property string source: identity.currentText
    readonly property string filesystem: fsType.currentText
    readonly property var tokens: options.split(",")
    readonly property bool onDemand: tokens.includes("x-systemd.automount")
    readonly property bool unchanged: automatic ? !saved : !!saved && directory === saved.dir
        && options === saved.options && source === (saved.source || identity.model[0])
        && filesystem === (saved.type || "auto")
    readonly property string issue: {
        if (saved?.multiple) return qsTr("This partition has multiple mount entries. Edit them manually.")
        if (automatic) return ""
        if (!directory.startsWith("/") || !directory.replace(/\//g,"")
                || directory.split("/").some(p => p === "." || p === "..") || /[\x00-\x1f]/.test(directory))
            return qsTr("Choose an absolute mount path other than the root directory.")
        if (!source || !filesystem) return qsTr("Choose a device identifier and filesystem type.")
        if (tokens.some(t => !t || /\s/.test(t))) return qsTr("Separate mount options with commas and no spaces.")
        return ""
    }
    function reset(volume, removable) {
        saved = volume.fstab || null
        defaults.checked = !saved
        advanced.checked = false
        const links = volume.mountLinks || []
        const preferred = (removable ? ["by-id","by-path"] : ["by-uuid","by-label"])
            .map(kind => links.find(link => link.startsWith("/dev/disk/" + kind + "/")))
        const ids = [saved?.source, ...preferred, volume.uuid && "UUID=" + volume.uuid,
            volume.partUuid && "PARTUUID=" + volume.partUuid, volume.label && "LABEL=" + volume.label,
            ...links, volume.dev]
        identity.model = ids.filter((id,i) => id && ids.indexOf(id) === i)
        identity.currentIndex = 0
        const types = ["auto", volume.fs, saved?.type]
        if (volume.fs === "ntfs") types.push("ntfs3","ntfs-3g")
        fsType.model = types.filter((type,i) => type && types.indexOf(type) === i)
        fsType.currentIndex = saved?.type ? fsType.model.indexOf(saved.type) : 0
        point.text = saved?.dir || suggestedDirectory(source)
        raw.text = saved?.options ?? [volume.mountDefaults, "nosuid", "nodev", "nofail",
            removable ? "noauto" : "", "x-gvfs-show"].filter(Boolean).join(",")
    }
    function suggestedDirectory(id) {
        const name = id.startsWith("/") ? id.slice(id.lastIndexOf("/") + 1) : id.slice(id.indexOf("=") + 1)
        return "/mnt/" + (name && ![".", ".."].includes(name) ? name.replace(/\//g,"_") : "disk")
    }
    function setOption(keys, value) {
        const next = tokens.filter(t => !!t && !keys.some(key => key.endsWith("=") ? t.startsWith(key) : t === key))
        if (value) next.push(value)
        raw.text = next.join(",") || "defaults"
    }
    function optionText(key) {
        const part = tokens.find(t => t.startsWith(key))
        if (!part) return ""
        try { return decodeURIComponent(part.slice(key.length)) }
        catch (e) { return part.slice(key.length) }
    }
    component Entry: TextField {
        Layout.fillWidth: true
        Layout.minimumWidth: 0
        horizontalAlignment: TextInput.AlignLeft
        LayoutMirroring.enabled: false
        selectByMouse: true
        onActiveFocusChanged: if (activeFocus) editor.form.revealField(this)
    }
    component Appearance: Entry {
        required property string key
        text: editor.optionText(key)
        onTextEdited: editor.setOption([key], text ? key + encodeURIComponent(text) : "")
    }
    Switch {
        id: defaults
        objectName: "mountAutomatic"
        text: qsTr("Use automatic mount options")
        onCheckedChanged: editor.form.resetAnswer()
    }
    Label {
        Layout.fillWidth: true
        visible: defaults.checked
        wrapMode: Text.Wrap
        opacity: 0.84
        text: editor.saved ? qsTr("Applying this removes the saved mount settings for this partition.")
                           : qsTr("The system chooses where and how to mount this partition. Turn this off to configure mounting at startup.")
    }
    GridLayout {
        visible: !defaults.checked
        Layout.fillWidth: true
        columns: 2
        columnSpacing: 12
        rowSpacing: 4
        CheckBox {
            objectName: "mountAtStartup"
            text: qsTr("Mount at startup")
            checked: !editor.onDemand && editor.tokens.lastIndexOf("noauto") <= editor.tokens.lastIndexOf("auto")
            onToggled: editor.setOption(["noauto","auto","x-systemd.automount"], checked ? "" : "noauto")
        }
        CheckBox {
            objectName: "mountOnAccess"
            text: qsTr("Mount on first access")
            checked: editor.onDemand
            onToggled: editor.setOption(["noauto","auto","x-systemd.automount"], checked ? "x-systemd.automount" : "noauto")
        }
        CheckBox {
            objectName: "mountShow"
            text: qsTr("Show in file manager")
            checked: editor.tokens.includes("x-gvfs-show")
            onToggled: editor.setOption(["x-gvfs-show","x-gvfs-hide"], checked ? "x-gvfs-show" : "")
        }
        CheckBox {
            objectName: "mountAuth"
            text: qsTr("Require authorization")
            checked: editor.tokens.includes("x-udisks-auth")
            onToggled: editor.setOption(["x-udisks-auth"], checked ? "x-udisks-auth" : "")
        }
    }
    GridLayout {
        visible: !defaults.checked
        Layout.fillWidth: true
        columns: 2
        columnSpacing: 10
        Label { text: qsTr("Mount point:") }
        Entry {
            id: point
            objectName: "mountPoint"
            Accessible.name: qsTr("Mount point")
            onTextChanged: editor.form.resetAnswer()
        }
    }
    AbstractButton {
        id: advanced
        visible: !defaults.checked
        objectName: "mountAdvanced"
        checkable: true
        hoverEnabled: true
        implicitHeight: 26
        text: qsTr("Advanced")
        contentItem: RowLayout {
            spacing: 5
            Kirigami.Icon {
                Layout.preferredWidth: 16
                Layout.preferredHeight: 16
                source: advanced.checked ? "arrow-down" : editor.form.app.rtl ? "arrow-left" : "arrow-right"
                isMask: true
                color: advanced.palette.windowText
            }
            Label { text: advanced.text; font.underline: advanced.visualFocus || advanced.hovered }
        }
    }
    GridLayout {
        visible: !defaults.checked && advanced.checked
        Layout.fillWidth: true
        columns: 2
        columnSpacing: 10
        rowSpacing: 6
        Label { text: qsTr("Identify as:") }
        DriveComboBox {
            id: identity
            objectName: "mountSource"
            Layout.fillWidth: true
            Layout.minimumWidth: 0
            LayoutMirroring.enabled: false
            Accessible.name: qsTr("Identify as")
            property string previous: ""
            onCurrentTextChanged: {
                if (point.text === editor.suggestedDirectory(previous))
                    point.text = editor.suggestedDirectory(currentText)
                previous = currentText
                editor.form.resetAnswer()
            }
        }
        Label { text: qsTr("Filesystem type:") }
        DriveComboBox {
            id: fsType
            objectName: "mountType"
            Layout.fillWidth: true
            Layout.minimumWidth: 0
            Accessible.name: qsTr("Filesystem type")
            onCurrentIndexChanged: editor.form.resetAnswer()
        }
        Label { text: qsTr("Options:") }
        Entry {
            id: raw
            objectName: "mountOptions"
            Accessible.name: qsTr("Mount options")
            onTextChanged: editor.form.resetAnswer()
        }
        Label {
            Layout.columnSpan: 2
            Layout.fillWidth: true
            wrapMode: Text.Wrap
            opacity: 0.84
            text: qsTr("These appearance settings apply to file managers that support GVfs.")
        }
        Label { text: qsTr("Display name:") }
        Appearance { objectName: "mountName"; key: "x-gvfs-name="; Accessible.name: qsTr("Display name") }
        Label { text: qsTr("Icon:") }
        Appearance { key: "x-gvfs-icon="; Accessible.name: qsTr("Icon") }
        Label { text: qsTr("Symbolic icon:") }
        Appearance { key: "x-gvfs-symbolic-icon="; Accessible.name: qsTr("Symbolic icon") }
    }
}
