import QtQuick
import QtQuick.Controls
import org.kde.kirigami as Kirigami
import QtQuick.Layouts
import QtQuick.Dialogs as Dialogs
import QtCore

DriveDialog {
    id: dialog
    readonly property ReadableColors ink: ReadableColors { background: dialog.palette.window }
    required property var encryptionBackend
    property bool portable: false
    property bool tpmAvailable: false
    property string mode: "off"
    readonly property string statusText: mode === "off" ? qsTr("Off")
        : mode === "tpm" ? qsTr("On (TPM)") : qsTr("On (Password)")
    property string key: ""
    property bool replacing: false

    title: qsTr("Encryption")
    property Item sizeReference: owner
    property real sizeFactor: 1
    readonly property real expandedWidth: {
        // A wrapping Label's implicit width measures its longest explicit line
        // in the current font. Keep wrapping available on narrower screens.
        const preferred = tpmAvailable
            ? Math.ceil(instructions.implicitWidth + leftPadding + rightPadding) : 0
        return Math.min(Math.max(Math.round(736 * sizeFactor), preferred), sizeReference.width - 24)
    }
    width: enabledBox.checked ? expandedWidth : Math.min(Math.round(560 * sizeFactor), sizeReference.width - 24)
    height: Math.min(implicitHeight, sizeReference.height - 24)
    padding: 20

    palette.window: Kirigami.Theme.backgroundColor
    palette.windowText: Kirigami.Theme.textColor
    palette.text: Kirigami.Theme.textColor

    component Entry: TextField {
        // Passwords and recovery keys are ASCII. Keep their trailing actions
        // on the padded side even when the surrounding form is mirrored.
        LayoutMirroring.enabled: false
        LayoutMirroring.childrenInherit: true
        implicitHeight: 36
    }

    function configure(isPortable, enableByDefault = false) {
        portable = isPortable
        tpmAvailable = encryptionBackend.tpmAvailable()
        // Opening the dialog only proposes a method. Apply commits it.
        enabledBox.checked = enableByDefault || mode !== "off"
        tpm.checked = tpmAvailable && (mode === "tpm" || (mode === "off" && !portable))
        password.checked = !tpm.checked
        replacing = mode === "password"
        // Lay out the hidden method too so switching methods keeps a stable window.
        pageHeight(passwordFields)
        if (tpmAvailable) pageHeight(tpmFields)
        scroll.contentY = 0
        open()
        enabledBox.forceActiveFocus()
    }

    function clearSettings() {
        if (visible) close()
        mode = "off"
        key = ""
        first.clear()
        second.clear()
    }

    // Keep the applied key unchanged until the user confirms the new one.
    readonly property bool editingTpm: visible && enabledBox.checked && tpm.checked
    onEditingTpmChanged: {
        saveStatus.text = ""
        if (!editingTpm)
            saveDialog.close()
        saved.checked = false
        recovery.text = editingTpm ? encryptionBackend.newRecoveryKey() : ""
    }

    onClosed: {
        first.clear()
        second.clear()
    }

    contentItem: ColumnLayout {
        spacing: 10
        PaneScroll {
            id: scroll
            objectName: "encryptionFields"
            Layout.fillWidth: true
            Layout.fillHeight: true
            // Keep both methods the same height, including wrapped text and save feedback.
            readonly property real methodHeight: Math.max(passwordFields.implicitHeight,
                                                           dialog.tpmAvailable ? tpmFields.implicitHeight : 0)
            implicitHeight: Math.ceil(choices.implicitHeight + (enabledBox.checked
                                      ? fields.spacing + methodHeight : 0))
            contentHeight: fields.implicitHeight

            function revealFocus() {
                const item = scroll.Window.window?.activeFocusItem
                if (!dialog.visible || !item) return
                let ancestor = item.parent
                while (ancestor && ancestor !== fields) ancestor = ancestor.parent
                if (!ancestor) return
                const top = item.mapToItem(fields,0,0).y
                if (top < contentY) contentY = Math.max(0,top)
                else if (top + item.height > contentY + height)
                    contentY = Math.max(0,top + item.height - height)
            }
            Connections {
                target: scroll.Window.window
                function onActiveFocusItemChanged() { Qt.callLater(scroll.revealFocus) }
            }
            onHeightChanged: Qt.callLater(revealFocus)
            ColumnLayout {
                id: fields
                // Measure hidden methods at the width they will have when enabled.
                readonly property real methodWidth: Math.max(0, dialog.expandedWidth - dialog.leftPadding
                                                              - dialog.rightPadding - scroll.gutter)
                width: Math.max(0, scroll.width - scroll.gutter)
                x: scroll.LayoutMirroring.enabled ? scroll.gutter : 0
                spacing: 10
                ColumnLayout {
                    id: choices
                    Layout.fillWidth: true
                    spacing: fields.spacing
                    CheckBox {
                        id: enabledBox
                        objectName: "enable"
                        text: qsTr("Enable encryption (LUKS)")
                        font.bold: true
                    }
                    Label {
                        Layout.fillWidth: true
                        wrapMode: Text.WordWrap
                        visible: enabledBox.checked
                        text: qsTr("LUKS will encrypt the files on this partition.")
                    }
                    RadioButton {
                        id: tpm
                        objectName: "tpm"
                        visible: enabledBox.checked
                        enabled: dialog.tpmAvailable
                        text: dialog.tpmAvailable ? qsTr("Unlock automatically with TPM 2.0")
                            : qsTr("TPM 2.0 is unavailable or disabled on this computer")
                    }
                    RadioButton {
                        id: password
                        objectName: "password"
                        visible: enabledBox.checked
                        text: qsTr("Enter a password to unlock")
                    }
                }
                ColumnLayout {
                    id: tpmFields
                    width: fields.methodWidth
                    Layout.fillWidth: true
                    visible: enabledBox.checked && tpm.checked
                    spacing: 8
                    Label {
                        id: instructions
                        Layout.fillWidth: true
                        wrapMode: Text.WordWrap
                        objectName: "recoveryInstructions"
                        text: qsTr("The TPM chip on this computer will unlock this drive automatically during startup.\nIf you move the drive to another computer or reset the TPM chip, then you will need your recovery key.")
                    }
                    Label {
                        Layout.fillWidth: true
                        wrapMode: Text.WordWrap
                        text: qsTr("Save the key to another drive, write it down or take a picture. Include the dashes and keep it private.")
                    }
                    Label {
                        Layout.fillWidth: true
                        visible: dialog.mode === "tpm"
                        wrapMode: Text.WordWrap
                        text: qsTr("Apply replaces your previous recovery key. Cancel keeps it.")
                    }
                    Entry {
                        id: recovery
                        objectName: "recovery"
                        Layout.fillWidth: true
                        readOnly: true
                        selectByMouse: true
                        font.family: "monospace"
                        font.pixelSize: Math.round(16 * dialog.sizeFactor)
                        horizontalAlignment: TextInput.AlignHCenter
                        placeholderText: qsTr("Could not generate a recovery key")
                        leftPadding: 38
                        rightPadding: 38

                        Button {
                            objectName: "saveKey"
                            LayoutMirroring.enabled: false
                            anchors.right: parent.right
                            anchors.rightMargin: 6
                            anchors.verticalCenter: parent.verticalCenter
                            width: 32
                            height: 30
                            padding: 0
                            display: AbstractButton.IconOnly
                            icon.width: 20
                            icon.height: 20
                            ToolTip.visible: hovered
                            ToolTip.text: Accessible.name
                            icon.name: "document-save"
                            Accessible.name: qsTr("Save recovery key to a file")
                            enabled: recovery.length === 39
                            onClicked: {
                                saveStatus.text = ""
                                saveDialog.selectedFile = StandardPaths.writableLocation(StandardPaths.HomeLocation)
                                    + "/flufflinux-recovery-key"
                                saveDialog.open()
                            }
                        }
                        Dialogs.FileDialog {
                            id: saveDialog
                            objectName: "saveDialog"
                            parentWindow: dialog.dialogWindow
                            title: qsTr("Save recovery key")
                            fileMode: Dialogs.FileDialog.SaveFile
                            onAccepted: {
                                if (!dialog.editingTpm)
                                    return
                                saveStatus.success = dialog.encryptionBackend.saveRecoveryKey(selectedFile, recovery.text)
                                saveStatus.text = saveStatus.success ? qsTr("Recovery key saved.")
                                    : qsTr("Could not save the recovery key. Choose a writable folder on a local drive.")
                            }
                        }
                    }
                    Label {
                        id: saveStatus
                        objectName: "saveStatus"
                        property bool success: false
                        Layout.fillWidth: true
                        wrapMode: Text.WordWrap
                        visible: text.length > 0
                        color: success ? dialog.ink.positive : dialog.ink.negative
                    }
                    CheckBox {
                        id: saved
                        objectName: "saved"
                        text: qsTr("I saved the recovery key")
                    }
                }
                ColumnLayout {
                    id: passwordFields
                    width: fields.methodWidth
                    Layout.fillWidth: true
                    visible: enabledBox.checked && password.checked
                    Label {
                        Layout.fillWidth: true
                        wrapMode: Text.WordWrap
                        text: qsTr("Choose a password you can type during startup.\nThis password unlocks your partition.")
                    }
                    PasswordEntry {
                        id: first
                        readonly property string problem: /[^ -~]/.test(text)
                            ? qsTr("Use A-Z, a-z, numbers, spaces or standard keyboard symbols.")
                            : length > 512 ? qsTr("Use up to 512 characters.") : ""
                        objectName: "first"
                        Layout.fillWidth: true
                        placeholderText: dialog.replacing ? qsTr("Enter a new password or cancel to keep the current one") : qsTr("Password")
                        onAccepted: second.forceActiveFocus()
                    }
                    PasswordEntry {
                        id: second
                        objectName: "second"
                        Layout.fillWidth: true
                        placeholderText: qsTr("Confirm password")
                        onAccepted: if (apply.enabled) apply.click()
                    }
                    Label {
                        visible: text.length > 0
                        color: dialog.ink.negative
                        text: first.problem ? first.problem
                            : second.length && first.text !== second.text ? qsTr("Passwords do not match.") : ""
                    }
                }
            }
        }
        RowLayout {
            Layout.fillWidth: true
            Layout.topMargin: 8
            Item { Layout.fillWidth: true }
            Button {
                text: qsTr("Cancel")
                icon.name: "dialog-cancel"
                onClicked: dialog.reject()
            }
            Button {
                id: apply
                horizontalPadding: 14
                objectName: "apply"
                text: qsTr("Apply")
                icon.name: "dialog-ok-apply"
                enabled: !enabledBox.checked ? dialog.mode !== "off" : (tpm.checked
                    ? dialog.tpmAvailable && saved.checked && recovery.length === 39
                    : password.checked && first.length > 0 && !first.problem
                      && first.text === second.text)
                onClicked: {
                    dialog.mode = !enabledBox.checked ? "off" : tpm.checked ? "tpm" : "password"
                    dialog.key = !enabledBox.checked ? "" : tpm.checked ? recovery.text : first.text
                    dialog.accept()
                }
            }
        }
    }
}
