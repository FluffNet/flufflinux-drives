import QtQuick
import QtQuick.Controls
import org.kde.kirigami as Kirigami

// Keep the Controls dialog's layout, focus and accept/reject handling, but
// let the compositor handle moving, placement and (for tools) resizing.
Dialog {
    id: dialog
    required property Item owner
    property string windowTitle: title
    property bool independent: false

    function bringForward() {
        if (dialogWindow.visibility === Window.Minimized)
            dialogWindow.showNormal()
        if (Qt.platform.pluginName === "xcb") dialogWindow.raise()
        dialogWindow.requestActivate()
    }

    // Measure tab contents before showing the window. The first pass assigns
    // widths, the second picks up the resulting line wraps in nested layouts.
    function pageHeight(layout) {
        layout.ensurePolished()
        layout.ensurePolished()
        return layout.implicitHeight
    }

    readonly property Window dialogWindow: Window {
        transientParent: dialog.independent ? null : dialog.owner.Window.window
        modality: dialog.independent ? Qt.NonModal : Qt.WindowModal
        flags: dialog.independent ? Qt.Window
            : Qt.Dialog | Qt.WindowTitleHint | Qt.WindowSystemMenuHint | Qt.WindowCloseButtonHint
        title: dialog.windowTitle
        color: Kirigami.Theme.backgroundColor
        LayoutMirroring.enabled: dialog.owner.LayoutMirroring.enabled
        LayoutMirroring.childrenInherit: true
        width: dialog.independent ? minimumWidth : Math.max(1, Math.ceil(dialog.width))
        height: dialog.independent ? minimumHeight : Math.max(1, Math.ceil(dialog.height))
        // Only a window manager needs the fixed-size hints.
        readonly property bool useHints: !dialog.independent && Qt.platform.pluginName !== "offscreen"
        minimumWidth: useHints ? Math.ceil(dialog.width) : dialog.independent ? 370 : 0
        maximumWidth: useHints ? minimumWidth : 16777215
        minimumHeight: useHints ? Math.ceil(dialog.height) : dialog.independent ? 300 : 0
        maximumHeight: useHints ? minimumHeight : 16777215
        visible: dialog.visible
        onClosing: event => {
            event.accepted = false
            if (dialog.closePolicy !== Popup.NoAutoClose)
                dialog.reject()
        }
    }

    parent: dialogWindow.contentItem
    popupType: Popup.Item
    header: null
    margins: 0
    focus: true
    closePolicy: Popup.CloseOnEscape
}
