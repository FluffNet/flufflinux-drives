import QtQuick
import QtQuick.Controls
import org.kde.kirigami as Kirigami

// Adapted from FluffNet/fluffinstall qml/DiskIcon.qml.

Item {
    id: root
    required property var drive
    readonly property string mediaType: drive.optical ? "optical"
        : drive.file ? "image"
        : drive.backing && drive.backing !== "/" ? "unlocked"
        : drive.mediaType || "hdd"
    readonly property real unit: Math.min(width, height) / 48
    readonly property string themeIconName: ({
        hdd: "drive-harddisk",
        sd: "media-flash-sd-mmc",
        optical: "drive-optical",
        image: "application-x-cd-image",
        unlocked: "folder-decrypted"
    })[mediaType] || ""

    implicitWidth: 48
    implicitHeight: 48

    Kirigami.Icon {
        visible: !!root.themeIconName
        anchors.centerIn: parent
        width: 42 * root.unit
        height: width
        source: root.themeIconName
        fallback: "drive-harddisk"
    }

    // These simple labels stay readable even when a matching theme icon is absent.
    Rectangle {
        visible: root.mediaType === "ssd"
                 || root.mediaType === "mmc"
                 || root.mediaType === "removable"
        anchors.centerIn: parent
        width: 40 * root.unit
        height: 32 * root.unit
        radius: 3 * root.unit
        color: "#16191d"

        Label {
            visible: root.mediaType === "ssd" || root.mediaType === "mmc"
            anchors.centerIn: parent
            text: root.mediaType === "ssd" ? "SSD" : "MMC"
            color: "white"
            font.pixelSize: Math.round(12 * root.unit)
            font.weight: Font.Bold
        }

        Rectangle {
            visible: root.mediaType === "removable"
            anchors.centerIn: parent
            width: 30 * root.unit
            height: 16 * root.unit
            radius: 3 * root.unit
            color: "#820101"

            Label {
                anchors.centerIn: parent
                text: "REM"
                color: "white"
                font.pixelSize: Math.round(9 * root.unit)
                font.weight: Font.Bold
            }
        }
    }

    // The USB artwork is embedded so it is identical on every live system.
    Item {
        visible: root.mediaType === "usb" || root.mediaType === "usb_hdd"
        anchors.centerIn: parent
        width: 48 * root.unit
        height: 48 * root.unit

        Image {
            anchors.fill: parent
            objectName: "usbArtwork"
            source: parent.visible ? Qt.resolvedUrl("../assets/usb-storage.svg") : ""
            // Qt rasterizes SVG images before the design surface is scaled.
            // A high-resolution source stays sharp on 4K and high-DPI output.
            sourceSize.width: 512
            sourceSize.height: 512
            fillMode: Image.PreserveAspectFit
            smooth: true
            mipmap: true
        }

        // Native text matches the SSD/MMC labels and remains crisp when Qt
        // scales the interface, independent of SVG font support.
        Label {
            anchors.horizontalCenter: parent.horizontalCenter
            anchors.bottom: parent.bottom
            anchors.bottomMargin: 3 * root.unit
            text: "USB"
            color: "white"
            font.pixelSize: Math.round(9 * root.unit)
            font.weight: Font.Bold
        }
    }

    Label {
        visible: root.mediaType === "sd"
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.bottom: parent.bottom
        text: "SD"
        color: Kirigami.Theme.textColor
        font.pixelSize: Math.round(8 * root.unit)
        font.weight: Font.Bold
    }
}
