import QtQuick
import QtTest
import "../qml"

Item {
    // Use a real resizable Qt window and the production view, with no storage access.
    Window {
        id: win
        visible: true
        width: workspace.implicitWidth
        height: workspace.implicitHeight
        Workspace {
            id: workspace
            anchors.fill: parent
            backend: QtObject {
                signal inventoryChanged()
                function submit(request) { return false }
                function poll() { return "" }
            }
        }
    }
    TestCase {
        readonly property alias app: workspace
        name: "PartitionMap"
        when: windowShown && win.visible
        readonly property var windows: [
            [app.implicitWidth,666], [app.implicitWidth + 1,667], [900,900], [1024,768], [1125,700], [1126,701],
            [1280,720], [1366,768], [1920,1080], [2560,1440], [app.implicitWidth,1080], [app.implicitWidth,666]
        ]
        readonly property var counts: [1,2,3,4,5,8,12,20,32,64,128]
        function disk(count) {
            const mib = 1024 ** 2
            const sizes = [1, 16, 100, 512, 1023, 1024, 1536, 8192, 1023.5*1024, 1024**2, 16*1024**2]
            const parts = []
            for (let i = 0; i < count; ++i) {
                const n = i + 1
                const fs = ["vfat","btrfs","ext4","ntfs","exfat","xfs","swap","crypto_LUKS"][i%8]
                const free = i%11 === 9
                const size = count === 2 ? (i === 0 ? 1023*mib : 254985000000) : sizes[(i+count)%sizes.length]*mib
                const dev = free ? "" : ["/dev/nvme0n1p","/dev/sda","/dev/mmcblk0p","/dev/nvme12n34p"][count%4]+n
                const label = count === 2 ? ["EFI","Fluff Linux"][i] :
                    ["EFI","Fluff Linux","","מסמכים","Backup","Archive","SWAP",""][i%8]
                parts.push({key:"part"+n, number:free ? 0 : n, free, dev, size, label:free ? "" : label,
                    fs, version:fs === "vfat" ? "FAT32" : "", filesystem:!free && i%8 < 6,
                    encrypted:!free && i%8 === 7, swap:!free && i%8 === 6, active:!free && i%8 === 6,
                    mount:!free && i%8 < 3 ? "/media/test"+n : ""})
            }
            return {id:"drive"+count, model:"Test SSD", dev:"/dev/nvme0n1", mediaType:"ssd",
                    size:parts.reduce((total, p) => total+p.size,0), table:"gpt", volumes:parts}
        }
        function test_resize() {
            const map = findChild(app, "volumeMap")
            const frame = findChild(app, "volumeFrame")
            let checked = 0
            for (const count of counts) {
                const drive = disk(count)
                app.drives = [drive]
                app.selectDrive(drive)
                wait(70)
                const items = drive.volumes.map((part,i) => {
                    const tile = findChild(app, "tile"+i)
                    return {tile, title:findChild(tile,"partitionTitle"+i), size:findChild(tile,"partitionSize"+i),
                        path:findChild(tile,"partitionDetail"+i), icon:findChild(tile,"partitionStatus"+i),
                        lock:findChild(tile,"partitionLock"+i)}
                })
                for (const [w,h] of windows) {
                    win.width = w
                    win.height = h
                    wait(40)
                    const context = count + " partitions at " + w + "x" + h
                    compare(app.width,w,context)
                    compare(app.height,h,context)
                    compare(frame.width,map.contentWidth,context)
                    verify(map.contentX >= -1 && map.contentX <= map.contentWidth-map.width+1,context+" scroll bounds")
                    let edge = map.frameWidth
                    for (let j=0; j<count; ++j) {
                        const i = j
                        const {tile,title,size,path,icon,lock} = items[i]
                        const tag = context+" #"+(i+1)
                        compare(tile.mapToItem(frame,0,0).x,edge,tag)
                        edge += tile.width
                        verify(tile.width >= map.minimumSegment, tag)
                        compare(path.visible,!drive.volumes[i].free,tag)
                        compare(tile.selected, count === 1 && !drive.volumes[i].free, tag+" selection")
                        let bottom = 0
                        for (const line of [title,size,path]) {
                            if (!line.visible) continue
                            const pos = line.mapToItem(tile,0,0)
                            verify(!line.truncated, tag+" truncated "+line.text)
                            verify(pos.x >= 0 && pos.x+line.width <= tile.width && line.contentWidth <= line.width+1, tag+" width "+line.text)
                            verify(pos.y >= bottom && pos.y+line.height <= tile.height,tag+" height "+line.text)
                            bottom = pos.y+line.height
                        }
                        if (size.visible) compare(size.lineCount,1,tag+" "+size.text)
                        compare(lock.visible,!!drive.volumes[i].encrypted,tag)
                        for (const status of [icon,lock]) {
                            if (!status.visible) continue
                            const pos = status.mapToItem(tile,0,0)
                            verify(pos.y >= bottom,tag+" icon overlap")
                            const margin = status === icon && lock.visible ? lock.width + 10 : 5
                            compare(pos.x+status.width,tile.width-margin,tag)
                        }
                        ++checked
                    }
                    compare(edge,frame.width-map.frameWidth,context)
                }
            }
            console.log(checked,"tile checks",counts.length*windows.length,"layouts",win.screen.devicePixelRatio,Qt.locale().name)
        }
        function test_scroll_selection() {
            const map = findChild(app,"volumeMap")
            win.requestActivate()
            tryCompare(win, "active", true)
            const drive = disk(20)
            app.drives = [drive]
            app.selectDrive(drive)
            win.width = app.implicitWidth
            win.height = 666
            wait(100)
            function inView(idx) {
                const tile = findChild(app,"tile"+idx)
                const left = tile.mapToItem(map,0,0).x
                return left >= -1 && left + tile.width <= map.width+1
            }
            verify(inView(0),"first partition visible on selection")
            for (const i of [19,0,10,5]) {
                const tile = findChild(app,"tile"+i)
                tile.forceActiveFocus(Qt.TabFocusReason)
                tryVerify(() => inView(i),500,"focused partition "+i)
            }
            win.width = 1920
            wait(80)
            verify(inView(5),"focused partition visible after widening")
            win.width = app.implicitWidth
            wait(80)
            verify(inView(5),"focused partition visible after shrinking")
        }
        function test_expand() {
            win.width = app.implicitWidth
            win.height = 666
            const map = findChild(app,"volumeMap")
            const drive = disk(6)
            // A single long word still needs click-to-expand after font fitting.
            drive.volumes[1].label = "ProjectBackups2026"
            app.drives = [drive]
            app.selectDrive(drive)
            wait(100)
            const first = findChild(app,"tile0")
            const second = findChild(app,"tile1")
            const width1 = first.width
            const width2 = second.width
            const baseline = map.contentWidth
            verify(map.crowded)
            verify(findChild(second,"partitionTitle1").truncated)
            mouseClick(first)
            tryVerify(() => first.width > width1)
            mouseClick(second)
            tryVerify(() => second.width > width2)
            compare(first.width,width1)
            verify(!findChild(second,"partitionTitle1").truncated)
            compare(app.vol.key,drive.volumes[1].key)
            mouseClick(second)
            tryCompare(map,"contentWidth",baseline)
            compare(second.width,width2)
            mouseClick(first)
            tryVerify(() => first.width > width1)
            win.width = 1440
            tryVerify(() => !map.crowded)
            compare(map.contentWidth,map.width)
            compare(map.expandedKey,"")
            const wide = second.width
            verify(findChild(second,"partitionTitle1").truncated)
            mouseClick(second)
            tryVerify(() => second.width > wide)
            verify(!findChild(second,"partitionTitle1").truncated)
            compare(map.contentWidth,map.width)
            mouseClick(second)
            tryCompare(second,"width",wide)
            const original = first.width
            mouseClick(first)
            wait(60)
            compare(first.width,original)
        }
        function test_resize_during_selection() {
            win.requestActivate()
            tryCompare(win, "active", true)
            const map = findChild(app,"volumeMap")
            const drive = disk(32)
            app.drives = [drive]
            app.selectDrive(drive)
            wait(80)
            for (let step = 0; step < 40; ++step) {
                const idx = (step * 13) % drive.volumes.length
                const tile = findChild(app,"tile"+idx)
                tile.forceActiveFocus(Qt.TabFocusReason)
                keyClick(Qt.Key_Space)
                win.width = app.implicitWidth + (step * 137) % 680
                win.height = 666 + (step * 83) % 350
                tryVerify(() => {
                    const x = tile.mapToItem(map,0,0).x
                    return tile.selected && tile.width >= 176 && x >= 0 && x+tile.width <= map.width
                }, 500, "selected tile offscreen at step "+step)
                compare(app.vol.key, drive.volumes[idx].key)
                compare(map.expandedKey, app.vol.key)
            }
            // Replace the drive with another using the same partition keys.
            const next = disk(8)
            app.drives = [next]
            app.selectDrive(next)
            tryCompare(map,"expandedKey","")
            tryCompare(findChild(app,"tile0"),"selected",false)
        }
    }
}
