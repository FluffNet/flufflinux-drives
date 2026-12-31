import QtQuick
import QtQuick.Controls
import QtQuick.Dialogs as Dialogs
import QtTest
import org.kde.kirigami as Kirigami
import org.kde.coreaddons as KCoreAddons
import "../qml"

Item {
    width: 1000
    height: 700
    id: scene
    // QtTest crops the window in physical pixels using the item's bounds.
    Item {
        id: captureBounds
        width: Math.ceil(scene.width * scene.Screen.devicePixelRatio)
        height: Math.ceil(scene.height * scene.Screen.devicePixelRatio)
    }
    readonly property color kdeAccent: Kirigami.Theme.focusColor
    readonly property color kdeWarning: Kirigami.Theme.neutralTextColor
    QtObject {
        id: fake
        signal inventoryChanged()
        signal imageInspected(int request, string result)
        property int discarded: 0
        property string discardedId: ""
        function resolveIncompleteImage(id, discard) {
            if (discard) { ++discarded; discardedId = id }
            return ""
        }
        property real availableMiB: 8192
        property string inspectedPath: ""
        function inspectImage(path,request,destination) {
            inspectedPath = path
            if (destination) {
                imageInspected(request, JSON.stringify(availableMiB < 0
                    ? {error:"Invalid destination"} : {availableMiB}))
                return
            }
            imageInspected(request, JSON.stringify({compressed:path.endsWith(".xz"),bytes:1024**3,identity:"fixture"}))
        }
        property var snapshot: null
        property int scans: 0
        property int operations: 0
        property bool hold: false
        property bool cancelled: false
        property string cancelledId: ""
        function cancel(id) { cancelledId = id; cancelled = true }
        property bool tpmPresent: true
        function tpmAvailable() { return tpmPresent }
        function saveRecoveryKey(url, key) { return true }
        function newRecoveryKey() { return "0123-4567-89AB-CDEF-0123-4567-89AB-CDEF" }
        property string packet: ""
        property var last: ({})
        function submit(raw) {
            const request = JSON.parse(raw)
            if (request.op === "scan" && workspace.loaded && !snapshot) return false
            last = request
            if (last.op === "scan") {
                ++scans
                packet = JSON.stringify({jobId:last.jobId,drives:snapshot || fixture(3,3)})
            } else {
                ++operations
            }
            return true
        }
        function poll() { if (hold) return ""; let p = packet; packet = ""; return p }
    }
    function fixture(count,parts) {
        let drives = []
        for (let i=0;i<count;i++) {
            let d = {id:"d"+i,dev:"/dev/test"+i,token:"at-scan",model:"Flash Disk",serial:"12345",size:parts*1024**3,
                table:"gpt",mediaType:"ssd",rotation:0,volumes:[]}
            for (let j=0;j<parts;j++) d.volumes.push({key:d.id+j,dev:d.dev+"p"+(j+1),fs:"ext4",label:"Data "+j,
                filesystem:true,size:1024**3,number:j+1,uuid:"12345678-1234-1234-abcd-0123456789ab"})
            drives.push(d)
        }
        return drives
    }
    Workspace {
        id: workspace
        anchors.fill: parent
        backend: fake
    }
    SignalSpy { id: folderSpy; target: workspace; signalName: "openFolder" }
    TextEdit { id: copiedPath; visible: false; textFormat: TextEdit.PlainText }
    TestCase {
        // Keep the test shorthand out of Workspace's QML creation context.
        readonly property alias app: workspace
        name: "Drives"
        when: windowShown
        function child(name) {
            let obj=findChild(app,name)
            verify(!!obj,name)
            return obj
        }
        function initTestCase() {
            // Popups move to the window overlay. Mirror it as Main.qml does.
            const content = scene.Window.window.contentItem
            content.LayoutMirroring.enabled = app.rtl
            content.LayoutMirroring.childrenInherit = true
            tryVerify(() => app.loaded && !app.pending)
            verify(!app.vol.key && !child("partitionActions").visible && !child("volumeFacts").visible)
        }
        function finishJob(msg) {
            compare(app.jobs.length, 1)
            app.finish(Object.assign({jobId:app.jobs[0].jobId},msg))
        }
        function simulate(op) {
            app.registerJob(String(++app.nextJob), {op}, "", null, op === "scan" ? null : app.disk)
        }
        function init() {
            scene.Window.window.requestActivate()
            tryCompare(scene.Window.window, "active", true)
            tryVerify(()=>app.loaded && !app.pending)
            scene.width=1000; scene.height=700
            app.drives=fixture(3,3)
            app.selectDrive(app.drives[0])
            app.volumeKey = app.volumes[0].key
            wait(70)
        }
        function cleanup(){
            app.notices = []
            child("statusBanner").visible = false
            fake.hold = false
            fake.snapshot = null
            fake.availableMiB = 8192
            app.closeTools()
            child("operation").close()
            child("driveSettings").close()
            wait(300)
        }
        function contrast(a, b) {
            const x = app.ink.luminance(a) + 0.05
            const y = app.ink.luminance(b) + 0.05
            return Math.max(x,y) / Math.min(x,y)
        }
        function test_light_palette_contrast() {
            const light = Qt.color("#eff0f1")
            const dark = Qt.color("#202326")
            for (const hex of ["#27ae60", "#da4453", "#2980b9"]) {
                const original = Qt.color(hex)
                const adjusted = app.ink.readable(original, light)
                verify(contrast(adjusted, light) >= 4.5, hex)
                const smartRow = Qt.tint("white", Qt.alpha(adjusted, 0.1))
                verify(contrast(adjusted, smartRow) >= 4.5, hex)
                verify(Math.abs(adjusted.hslHue - original.hslHue) < 0.01)
                compare(app.ink.readable(original, dark), original)
                compare(app.ink.readable(adjusted, light), adjusted)
            }
            compare(app.ink.readable(dark, light), dark)
            const report = app.ask("smart","",true)
            compare(report.tone(1), scene.kdeWarning)
            if (app.palette.window.hslLightness >= 0.5) {
                compare(app.palette.highlight, scene.kdeAccent)
                for (const level of [0, 2])
                    verify(contrast(report.tone(level), app.palette.window) >= 4.5)
            }
        }
        function test_periodic_drive_refresh() {
            const timer = child("inventoryTimer")
            compare(timer.interval, 4000)
            const next = fixture(1,1)
            const gib = 1024**3
            Object.assign(next[0], {smart:true,smartEnabled:true,updated:1,temperature:311.15})
            Object.assign(next[0].volumes[0], {mount:"/data",fsTotal:gib,fsUsed:gib/4,available:3*gib/4})
            const key = app.volumeKey
            // No inventoryChanged signal. Let the regular timer pick up both fields.
            fake.snapshot = next
            tryCompare(child("driveView"), "temperatureText", "38 °C", 5000)
            compare(app.volumeKey, key)
            compare(child("usageTrack").position, 0.25)
            app.drives = []
            compare(timer.interval, 15000)
        }
        function test_automatic_device_changes() {
            // Keep the independent four-second poll outside the debounce check.
            child("inventoryTimer").restart()
            app.selectDrive(app.drives[1])
            app.volumeKey = app.volumes[2].key
            const before = fake.scans
            fake.snapshot = fixture(4,3)
            for (let i = 0; i < 25; ++i) fake.inventoryChanged()
            tryCompare(child("driveList"), "count", 4)
            compare(app.disk.id, "d1")
            compare(app.vol.key, "d12")
            wait(200)
            compare(fake.scans, before + 1)

            fake.hold = true
            fake.snapshot = fixture(5,3)
            fake.inventoryChanged()
            tryCompare(app, "pending", "scan")
            fake.snapshot = fixture(1,1)
            fake.inventoryChanged()
            fake.hold = false
            tryCompare(child("driveList"), "count", 1)
            compare(app.disk.id, "d0")
            compare(app.volumeKey, "d00")
            verify(child("tile0").selected)
            fake.snapshot = []
            fake.inventoryChanged()
            tryCompare(child("driveList"), "count", 0)
            compare(app.windowTitle, "Drives")
            fake.snapshot = fixture(1,1)
            fake.inventoryChanged()
            tryCompare(child("driveList"), "count", 1)
            compare(app.disk.id, "d0")
        }
        function test_no_drives() {
            const list = child("driveList")
            const sidebarWidth = list.width
            const message = child("inventoryMessage")
            const caption = child("inventoryCaption")
            const icon = child("emptyDrive")
            verify(!message.visible)
            app.notice("Eject completed.", false)
            fake.snapshot = []
            fake.inventoryChanged()
            tryCompare(message, "visible", true)
            compare(list.count, 0)
            verify(list.visible && !child("details").visible && !child("headerModel").visible)
            simulate("scan")
            finishJob({drives:[]})
            verify(!child("statusBanner").visible && !child("noMediaMessage").visible)
            verify(child("imageMenuButton").enabled && child("imageMenuButton").visible)
            compare(caption.text, "No Drives were found")
            tryCompare(child("emptyDriveArtwork"), "status", Image.Ready)
            compare(child("emptyDriveWarning").source, "dialog-warning")
            for (const [w,h] of [[1000,700],[app.implicitWidth,app.implicitHeight],[1320,900]]) {
                scene.width = w
                scene.height = h
                wait(70)
                const center = message.mapToItem(app,message.width/2,message.height/2)
                if (w === 1000) compare(list.width, sidebarWidth)
                const paneCenter = (w + (app.rtl ? -1 : 1) * (list.width + 1)) / 2
                verify(Math.abs(center.x - paneCenter) <= 1)
                verify(Math.abs(center.y - h/2) <= 1)
                verify(icon.visible && !caption.truncated)
            }
            simulate("scan")
            finishJob({error:"Could not scan drives"})
            verify(!icon.visible)
            compare(caption.text, "Could not scan drives")
            for (const type of ["usb", "ssd"]) {
                fake.snapshot = []
                fake.inventoryChanged()
                tryCompare(icon, "visible", true)
                const drive = fixture(1,1)[0]
                drive.mediaType = type
                drive.model = type === "usb" ? "SanDisk Cruzer Blade" : "Internal SSD"
                fake.snapshot = [drive]
                fake.inventoryChanged()
                tryCompare(message, "visible", false)
                compare(list.count, 1)
                compare(list.currentIndex, 0)
                compare(app.disk.model, drive.model)
                verify(child("details").visible && !child("statusBanner").visible)
                compare(app.vol.key, drive.volumes[0].key)
                verify(child("partitionActions").visible && child("volumeFacts").visible)
            }
        }
        function test_drive_controls_during_refresh() {
            const drives = fixture(2, 2)
            const usb = drives[0]
            Object.assign(usb, {eject:true, power:true, mediaType:"usb"})
            app.drives = drives
            app.selectDrive(usb)
            app.volumeKey = usb.volumes[0].key
            const eject = child("ejectDrive")
            const play = child("primaryVolumeAction")
            wait(60)
            function scan(next) {
                fake.hold = true
                fake.snapshot = next
                app.refresh()
                compare(app.pending,"scan")
                verify(eject.enabled,"Refresh disabled Eject")
                verify(play.enabled,"Refresh disabled Mount")
            }
            function release() {
                fake.snapshot = null
                fake.hold = false
                tryVerify(() => app.pending !== "scan")
            }
            for (const [button, op] of [[play,"mount"], [eject,"eject"]]) {
                const before = fake.operations
                scan(drives)
                mouseClick(button)
                verify(!eject.enabled && !play.enabled)
                mouseClick(button)
                compare(fake.operations,before)
                release()
                compare(fake.operations,before + 1)
                compare(fake.last.op,op)
                compare(fake.last.disk,usb.id)
                if (op === "mount") compare(fake.last.key,usb.volumes[0].key)
                finishJob({ok:true})
                child("statusBanner").visible = false
                verify(play.enabled && eject.enabled)
            }
            const before = fake.operations
            scan(drives)
            mouseClick(play)
            fake.packet = JSON.stringify({jobId:fake.last.jobId,error:"Inventory unavailable"})
            release()
            verify(!app.working)
            child("statusBanner").visible = false
            scan([Object.assign({},usb,{token:"replacement"})])
            mouseClick(eject)
            release()
            compare(fake.operations,before)
            verify(!app.working)

            const encrypted = fixture(1,1)[0]
            encrypted.eject = true
            Object.assign(encrypted.volumes[0], {encrypted:true,unlocked:true,cleartext:{
                id:"dm",key:"dm",token:"inner",filesystem:true,mount:"/media/Projects"
            }})
            app.drives = [encrypted]
            app.volumeKey = encrypted.volumes[0].key
            tryCompare(play,"hint","Unmount")
            const changed = JSON.parse(JSON.stringify(encrypted))
            changed.volumes[0].cleartext.token = "new-mapping"
            scan([changed])
            mouseClick(play)
            release()
            compare(fake.operations,before)
            scan([changed])
            mouseClick(play)
            release()
            compare(fake.last.op,"unmount")
            compare(fake.last.mappingToken,"new-mapping")
            finishJob({ok:true})
            child("statusBanner").visible = false
        }
        function test_multiple_drive_tools() {
            const disks = fixture(4,2).map((d,i) => Object.assign(d, {
                ata:true, smart:true, smartEnabled:true, updated:1, badSectors:i
            }))
            app.drives = disks
            const health = [], benches = []
            for (const d of disks) {
                app.selectDrive(d)
                health.push(app.ask("smart","",true))
                benches.push(app.ask("benchmark","",true))
            }
            compare(app.toolWindows.length,8)
            for (const panel of app.toolWindows) {
                tryCompare(panel,"opened",true)
                verify(panel.dialogWindow.title.includes(panel.drive.dev))
            }
            app.selectDrive(disks[1])
            compare(app.ask("smart","",true),health[1])
            compare(app.ask("benchmark","",true),benches[1])
            compare(app.toolWindows.length,8)
            health[2].requestTest()
            verify(health[2].requesting && !health[0].requesting)
            compare(fake.last.disk,disks[2].id)
            finishJob({error:"Test unavailable"})
            compare(health[2].testMessage,"Test unavailable")
            compare(health[0].testMessage,"")
            for (let i=0; i<4; ++i) {
                const bench = benches[i]
                bench.start("seq1")
                compare(fake.last.disk,disks[i].id)
                verify(bench.running && !benches[(i+1)%4].running)
                verify(child("driveOptionsButton").enabled)
                const other = benches[(i+1)%4]
                const before = fake.operations
                other.start("seq1")
                compare(fake.operations,before)
                verify(!other.canStart)
                fake.cancelled = false
                other.stop()
                verify(!fake.cancelled)
                finishJob({progress:0.5,test:"seq1",mode:"read",pass:1})
                compare(bench.current,"seq1read")
                compare(other.current,"")
                finishJob({scores:{seq1:{read:{bytesPerSecond:1000+i,iops:100,micros:12}}}})
            }
            for (let i=0; i<4; ++i) compare(benches[i].scores.seq1.read.bytesPerSecond,1000+i)
            health[0].requestTest()
            health[0].close()
            tryVerify(() => app.toolWindows.length === 7)
            finishJob({ok:true})
            compare(health[1].testMessage,"")
            simulate("scan")
            finishJob({drives:disks.slice(0,3)})
            tryVerify(() => app.toolWindows.length === 6)
            verify(benches[3].visible && health[1].visible)
            app.closeTools()
            tryVerify(() => !app.toolWindows.length)
        }
        function test_tool_resize_layouts() {
            const drive = Object.assign({},app.disk,{smart:true,smartEnabled:true,ata:true,updated:1,
                model:"TOSHIBA DT01ACA200",badSectors:12,temperature:312,serial:"SAMPLE0429221",
                healthLevel:1,healthIssues:["pending"],pendingSectors:4,
                ataRows:Array.from({length:12},(_,i)=>({id:String(i+1),name:"reallocated-sector-ct",
                    current:100,worst:99,threshold:5,value:"12",unit:3,level:0}))})
            app.drives = [drive]
            const report = app.ask("smart","",true)
            const bench = app.ask("benchmark","",true)
            tryCompare(report,"opened",true)
            tryCompare(bench,"opened",true)
            const issues = []
            function inspect(node, win, tag) {
                if (!node.visible || !node.opacity) return
                if (node instanceof Text && node.text && node.width > 0) {
                    const x = node.mapToItem(win.contentItem,0,0).x
                    if (x < -1 || x + node.width > win.width+1 || node.truncated ||
                        node.contentWidth > node.width+2 || node.contentHeight > node.height+2)
                        issues.push([tag,node.text,Math.round(x),node.width,node.contentWidth].join(" "))
                }
                for (const child of node.children) inspect(child,win,tag)
            }
            function sweep(panel,stage) {
                const win = panel.dialogWindow
                const sizes = [370,410,509,510,516,600,699,700,950,1600].map(w=>[w,540])
                for (const h of [300,329,330,400,569,570,780,1040]) sizes.push([544,h])
                sizes.push([370,300],[370,1050],[1600,300],[1280,900])
                for (const [w,h] of sizes) {
                    win.width = w
                    win.height = h
                    tryCompare(panel,"width",w)
                    tryCompare(panel,"height",h)
                    wait(40)
                    const tag = stage+" "+w+"x"+h
                    inspect(panel.contentItem,win,tag)
                    inspect(panel.footer,win,tag)
                    verify(panel.contentItem.height>0 && panel.footer.y+panel.footer.height<=h+1,tag)
                    const scroll = panel.contentItem
                    if (scroll.contentHeight > scroll.height) {
                        scroll.contentY = scroll.contentHeight-scroll.height
                        verify(scroll.contentY>0,tag)
                        scroll.contentY = 0
                    }
                }
            }
            sweep(report,"health")
            findChild(bench,"benchmarkAdvanced").click()
            bench.mixed = true
            sweep(bench,"setup")
            const sample = {bytesPerSecond:2345678900,iops:224000,micros:450}
            const score = Object.assign({},sample,{runs:Array(9).fill({samples:Array(25).fill(sample)})})
            bench.scores = {seq8:{read:score,write:score,mix:score}}
            bench.report = true
            sweep(bench,"scores")
            bench.showGraph(bench.rows[0])
            sweep(bench,"graph")
            verify(!issues.length,issues.slice(0,25).join("\n"))
        }
        function test_independent_tools() {
            const [a,b] = fixture(2,2)
            Object.assign(a,{smart:true,smartEnabled:true,updated:1,healthLevel:1,ata:true,badSectors:2})
            app.drives = [a,b]
            const report = app.ask("smart","",true)
            tryCompare(report,"opened",true)
            const bench = app.ask("benchmark","",true)
            tryCompare(bench,"opened",true)
            for (const tool of [report,bench]) {
                const win = tool.dialogWindow
                verify(win.minimumWidth < win.width && win.maximumWidth > win.width)
                verify(win.minimumHeight < win.height && win.maximumHeight > win.height)
                for (const [w,h] of [[480,370],[960,740],[825,622]]) {
                    win.width = w
                    win.height = h
                    tryCompare(tool, "width", w)
                    tryCompare(tool, "height", h)
                    tryVerify(() => tool.contentItem.width > w - 80 && tool.contentItem.height > h - 140)
                }
            }
            scene.Window.window.requestActivate()
            tryCompare(scene.Window.window,"active",true)
            mouseClick(child("drive1"))
            compare(app.disk.id,b.id)
            verify(report.visible && bench.visible)
            compare(report.d.id,a.id)
            compare(bench.drive.id,a.id)
            compare(report.view.status,"Warning")
            simulate("scan")
            finishJob({drives:[Object.assign({},a,{badSectors:5}),b]})
            compare(report.badSectorCount,"5")
            report.requestTest()
            compare(fake.last.disk,a.id)
            finishJob({ok:true})
            bench.start("seq1")
            compare(fake.last.op,"benchmark")
            compare(fake.last.disk,a.id)
            finishJob({cancelled:true})
            wait(100)
            compare(bench.width,825)
            compare(bench.height,622)
            simulate("scan")
            finishJob({drives:[b]})
            tryVerify(() => !report?.visible)
            verify(bench.visible && bench.report)
            app.closeTools()
            tryVerify(() => !bench?.visible)
        }
        function test_benchmark_and_smart_during_refresh() {
            const drive = Object.assign({}, app.disk, {smart:true,smartEnabled:true,nvme:true,updated:1})
            app.drives = [drive]
            const before = fake.operations
            function clickDuringScan(button, next) {
                fake.hold = true
                fake.snapshot = [next]
                app.refresh()
                compare(app.pending,"scan")
                verify(button.enabled)
                mouseClick(button)
                verify(!button.enabled)
                fake.snapshot = null
            }
            function release() {
                fake.hold = false
                tryVerify(() => app.pending !== "scan")
            }
            const report = app.ask("smart","",true)
            tryCompare(report,"opened",true)
            const test = child("selfTestButton")
            clickDuringScan(test, Object.assign({},drive,{testStatus:"inprogress"}))
            release()
            compare(fake.operations,before)
            compare(test.text,"Stop Test")
            clickDuringScan(test, app.disk)
            release()
            compare(fake.last.op,"abortTest")
            finishJob({ok:true})
            report.close()
            tryVerify(() => !report?.visible)
            let bench = app.ask("benchmark","Benchmark Drive",true)
            tryCompare(bench,"opened",true)
            clickDuringScan(child("benchmarkStart"), app.disk)
            bench.close()
            release()
            compare(fake.operations,before + 1)
            tryVerify(() => !bench?.visible)
            bench = app.ask("benchmark","Benchmark Drive",true)
            tryCompare(bench,"opened",true)
            clickDuringScan(child("benchmarkStart"), app.disk)
            release()
            compare(fake.last.op,"benchmark")
            compare(fake.operations,before + 2)
            verify(bench.running && bench.report)
            finishJob({cancelled:true})
        }
        function test_eject_mounted_drive() {
            const usb = fixture(1, 2)[0]
            Object.assign(usb, {eject:true, power:true, busy:true, mediaType:"usb"})
            usb.volumes[0].mount = "/run/media/test/USB"
            app.drives = [usb]
            app.selectDrive(usb)
            const eject = child("ejectDrive")
            tryCompare(eject, "enabled", true)
            wait(60)
            mouseMove(scene, 500, 100)
            verify(!findChild(app,"powerOffDrive"))
            for (const [canEject,power] of [[false,false],[true,false],[false,true],[true,true]]) {
                app.drives = [Object.assign({}, usb, {eject:canEject,power:power})]
                compare(eject.visible, canEject || power)
                compare(eject.hint, "Eject")
            }
            wait(60)
            verify(eject.flat)
            compare(eject.background.color.a, 0)
            mouseMove(eject, 12, 12)
            tryVerify(() => eject.background.color.a > 0)
            mouseMove(scene, 500, 100)
            tryCompare(eject.background, "color", Qt.rgba(0, 0, 0, 0))
            mouseClick(eject)
            compare(app.pending, "eject")
            verify(fake.last.whole && fake.last.disk === usb.id && fake.last.token === usb.token)
            verify(!eject.enabled && !child("operation").visible)
            fake.snapshot = []
            finishJob({ok:true})
            verify(!child("statusBanner").visible)
            tryCompare(child("driveList"), "count", 0)
        }
        function test_optical_tray() {
            const tray = fixture(1, 0)[0]
            Object.assign(tray, {dev:"/dev/sr0", optical:true, eject:true, ro:true,
                                model:"HL-DT-ST DVDRAM GH24NSD1", revision:"LE00",
                                bus:"sata", linkMbps:1500, token:"empty"})
            app.drives = [tray]
            app.selectDrive(tray)
            const details = child("details")
            const message = child("noMediaMessage")
            const line = child("driveSeparator")
            const button = child("ejectDrive")
            for (const [w,h] of [[app.implicitWidth,app.implicitHeight],[1160,850],[900,610]]) {
                scene.width = w
                scene.height = h
                wait(70)
                verify(message.visible && message.height > 0)
                const center = message.mapToItem(details,message.width/2,message.height/2)
                const top = line.mapToItem(details,0,line.height).y
                verify(Math.abs(center.x - details.width/2) <= 1)
                verify(Math.abs(center.y - (details.height + top)/2) <= 1)
                verify(details.contentHeight <= details.height + 1)
            }
            for (const opened of [true,false]) {
                compare(button.hint,opened ? "Open Tray" : "Close Tray")
                compare(button.iconRotation,opened ? 0 : 180)
                fake.snapshot = [Object.assign({},tray,{trayOpen:opened})]
                mouseClick(button)
                compare(fake.last.op,opened ? "eject" : "closeTray")
                verify(fake.last.whole && fake.last.disk === tray.id && fake.last.token === tray.token)
                verify(!button.enabled)
                finishJob({ok:true})
                tryCompare(button,"hint",opened ? "Close Tray" : "Open Tray")
                child("statusBanner").visible = false
            }
            // The physical tray can change position without changing the drive token.
            const before = fake.operations
            fake.snapshot = [Object.assign({},tray,{trayOpen:true})]
            fake.hold = true
            app.refresh()
            verify(button.enabled)
            mouseClick(button)
            fake.hold = false
            tryCompare(button,"hint","Close Tray")
            compare(fake.operations,before)
        }
        function test_media_insertion_and_ejection() {
            const tray = fixture(1, 0)[0]
            Object.assign(tray, {dev:"/dev/sr0", optical:true, eject:true, ro:true, model:"DVD drive", token:"empty"})
            app.drives = [tray]
            app.selectDrive(tray)
            verify(!child("driveOverview").visible)
            compare(child("headerSummary").text, "No media")
            compare(child("ejectDrive").hint, "Open Tray")
            const disc = fixture(1, 1)[0]
            Object.assign(disc, {dev:tray.dev, optical:true, eject:true, discType:"DVD", ro:true, model:tray.model, token:"inserted"})
            fake.snapshot = [disc]
            fake.inventoryChanged()
            tryCompare(child("volumeMap"), "visible", true)
            verify(child("driveOverview").visible)
            compare(child("headerSummary").text, app.driveSummary(disc))
            compare(child("headerSummary").text, app.size(disc.size) + " DVD (read\u00a0only)")
            compare(app.driveSummary(Object.assign({},disc,{discType:"CD-RW", ro:false})), app.size(disc.size) + " CD-RW")
            compare(app.driveSummary(Object.assign({},tray,{mediaAvailable:true, discType:"CD"})), "CD (read\u00a0only)")
            compare(child("driveSummary0").text, child("headerSummary").text)
            compare(child("ejectDrive").hint, "Eject")
            compare(app.vol.key, disc.volumes[0].key)
            app.ask("backup", "Create Disk Image", true)
            tryCompare(child("operation"), "visible", true)
            fake.snapshot = [tray]
            fake.inventoryChanged()
            tryCompare(child("volumeMap"), "visible", false)
            tryCompare(child("operation"), "visible", false)
            compare(child("headerSummary").text, "No media")
            compare(child("ejectDrive").hint, "Open Tray")
            verify(!child("driveOverview").visible)
            compare(app.disk.id, tray.id)
            verify(!child("statusBanner").visible)
        }
        function test_partition_layout_updates_with_menu_open() {
            app.volumeKey = app.volumes[2].key
            const menu = child("volumeMenu")
            menu.open()
            tryCompare(menu, "opened", true)
            fake.snapshot = fixture(3,1)
            fake.snapshot[0].token = "repartitioned"
            fake.inventoryChanged()
            tryCompare(menu, "visible", false)
            compare(app.volumes.length, 1)
            compare(app.volumeKey, "d00")
            verify(child("tile0").selected)
            tryCompare(child("tile0"), "width", child("volumeFrame").width - 4)
            verify(!child("statusBanner").visible)
        }
        function test_stale_operation_only_rescans() {
            fake.snapshot = fixture(1, 2)
            fake.snapshot[0].token = "replacement"
            const before = fake.scans
            simulate("delete")
            finishJob({staleTarget:true})
            tryCompare(app, "pending", "")
            compare(fake.scans, before + 1)
            compare(fake.last.op, "scan")
            compare(app.disk.token, "replacement")
            compare(app.volumes.length, 2)
            verify(!child("statusBanner").visible)
        }
        function settingsDrive(fields) {
            return Object.assign(fixture(1,1)[0], {ata:true, rotational:true, pmSupported:true,
                cacheEnabled:true, model:"TOSHIBA DT01ACA200", mediaType:"hdd",rotation:7200,settings:fields})
        }
        function test_drive_settings_tabs_and_timers() {
            const dialog = child("driveSettings"), menu = child("driveMenu")
            const fields = ["standby","apm","aam","cache"]
            for (const drive of [settingsDrive({}), Object.assign(settingsDrive({standby:null}),{optical:true}),
                                 Object.assign(settingsDrive({cache:true}),{ata:false})]) {
                app.drives = [drive]
                verify(!menu.items.some(item => item[0] === "settings"))
                app.ask("settings","Drive Settings",true)
                verify(!dialog.visible)
            }
            for (let mask=1; mask<=15; mask++) {
                const saved = {}
                fields.forEach((key,i) => { if (mask & (1<<i)) saved[key] = null })
                app.drives = [settingsDrive(saved)]
                verify(menu.items.some(item => item[0] === "settings"))
                verify(!child("volumeMenu").items.some(item => item[0] === "settings"))
                app.ask("settings","Drive Settings",true)
                tryCompare(dialog,"opened",true)
                const tabs = findChild(dialog,"settingsTabs")
                compare(tabs.count,Object.keys(saved).length)
                compare(tabs.visible,tabs.count > 1)
                for (let i=0; i<tabs.count; ++i) {
                    tabs.currentIndex=i
                    compare(dialog.field,Object.keys(saved)[i])
                    verify(!dialog.overridden)
                    verify(!dialog.changed)
                }
                dialog.close()
                tryCompare(dialog,"visible",false)
            }
            for (let i=0;i<=dialog.lastStandbyPosition;i++) {
                const code=dialog.standbyCode(i)
                verify(code!==253 && code!==254)
                compare(dialog.standbyPosition(code),i)
            }
            for (const [code,description] of [[0,"Never"],[12,"1 minute"],[60,"5 minutes"],
                [240,"20 minutes"],[252,"21 minutes"],[255,"21 minutes 15 seconds"],
                [241,"30 minutes"],[246,"3 hours"],[251,"5 hours 30 minutes"],[253,"Manufacturer-defined"]])
                compare(dialog.duration(code),description)
            app.drives = [settingsDrive({standby:253,cache:null})]
            app.ask("settings","Drive Settings",true)
            tryCompare(dialog,"opened",true)
            compare(dialog.summary,"Manufacturer-defined")
            verify(!dialog.changed)
            const slider=findChild(dialog,"settingsSlider")
            compare(slider.value,slider.to)
            slider.forceActiveFocus()
            keyClick(Qt.Key_End)
            compare(dialog.changes,{standby:251})
            compare(dialog.summary,"5 hours 30 minutes")
        }
        function test_drive_settings_apply_cancel_and_refresh() {
            const dialog=child("driveSettings")
            const drive=settingsDrive({standby:12,apm:null,cache:false})
            app.drives=[drive]
            const before=fake.operations
            app.ask("settings","Drive Settings",true)
            tryCompare(dialog,"opened",true)
            const tabs=findChild(dialog,"settingsTabs"),slider=findChild(dialog,"settingsSlider")
            const toggle=findChild(dialog,"settingsOverride"), apply=findChild(dialog,"settingsApply")
            const cache=findChild(dialog,"settingsCache")
            compare(dialog.summary,"1 minute")
            compare(slider.value,12)
            verify(!apply.enabled)
            mouseClick(slider,slider.width/2,slider.height/2)
            verify(dialog.level>100 && dialog.level<150)
            slider.forceActiveFocus()
            keyClick(Qt.Key_End)
            tryCompare(dialog,"level",251)
            compare(dialog.summary,"5 hours 30 minutes")
            keyClick(Qt.Key_Home)
            tryCompare(dialog,"summary","Never")
            verify(apply.enabled)
            mouseClick(tabs.itemAt(1))
            compare(dialog.field,"apm")
            verify(!slider.enabled)
            mouseClick(toggle)
            compare(dialog.summary,"127 (spin-down allowed)")
            dialog.setValue(128)
            compare(dialog.summary,"128 (spin-down prevented)")
            mouseClick(tabs.itemAt(2))
            compare(cache.currentIndex,0)
            verify(toggle.checked)
            cache.forceActiveFocus()
            keyClick(Qt.Key_Down)
            compare(cache.currentIndex,1)
            tabs.currentIndex=0
            compare(slider.value,0)
            compare(dialog.changes,{standby:0,apm:128,cache:true})
            mouseClick(findChild(dialog,"settingsCancel"))
            tryCompare(dialog,"visible",false)
            compare(fake.operations,before)
            app.ask("settings","Drive Settings",true)
            tryCompare(dialog,"opened",true)
            verify(!dialog.changed)
            compare(dialog.summary,"1 minute")
            mouseClick(toggle)
            compare(dialog.changes,{standby:null})
            tabs.currentIndex=2
            compare(cache.currentIndex,0)
            fake.hold=true
            fake.snapshot=[drive]
            app.refresh()
            tryCompare(app,"pending","scan")
            mouseClick(apply)
            verify(dialog.queued)
            fake.hold=false
            tryCompare(app,"pending","settings")
            compare(fake.operations,before+1)
            compare(fake.last.changes,{standby:null})
            compare(fake.last.original,drive.settings)
            verify(fake.last.whole)
            finishJob({ok:true})
            tryCompare(app,"pending","")
        }
        function test_drive_settings_stale_and_sizes() {
            const dialog=child("driveSettings")
            const drive=settingsDrive({standby:240,apm:255,aam:0,cache:true})
            drive.model="דיסק TOSHIBA DT01ACA200 " + "long model ".repeat(5)
            app.drives=[drive]
            app.ask("settings","Drive Settings",true)
            tryCompare(dialog,"opened",true)
            const tabs=findChild(dialog,"settingsTabs"), scroll=findChild(dialog,"settingsScroll")
            for (const [w,h] of [[1000,724],[840,500],[540,354],[1440,900]]) {
                scene.width=w; scene.height=h
                wait(60)
                const initial = dialog.dialogWindow.height
                for(let i=0;i<4;i++) {
                    tabs.currentIndex=i
                    wait(35)
                    compare(dialog.dialogWindow.height, initial)
                    verify(dialog.width<=w && dialog.height<=h)
                    verify(scroll.width>0 && scroll.height>0)
                    if(h>=500) verify(scroll.contentHeight<=scroll.height+1,"unnecessary scrolling "+w+" "+i)
                }
            }
            tabs.currentIndex=0
            dialog.setValue(12)
            app.drives=[Object.assign({},drive,{settings:{standby:12,apm:255,aam:0,cache:true}})]
            verify(dialog.stale)
            verify(!findChild(dialog,"settingsApply").enabled)
            fake.snapshot=[]
            app.refresh()
            tryCompare(dialog,"visible",false)
        }
        function test_drive_power_menu() {
            const drive = Object.assign({}, app.disk, {
                ata:true, pmSupported:true, rotational:true, sleeping:false, mediaType:"hdd"
            })
            const menu = child("driveMenu")
            function actions(popup) {
                return popup.items.filter(row => ["standby","wake"].includes(row[0])).map(row => row[0])
            }
            function check(op, enabled) {
                compare(actions(menu), [op])
                const item = menu.itemAt(menu.items.findIndex(row => row[0] === op))
                compare(item.text, op === "wake" ? "Wake Up" : "Standby")
                compare(item.enabled, enabled)
                compare(actions(child("volumeMenu")), [])
            }
            app.drives = [drive]
            check("standby", true)
            for (const protection of [{busy:true}, {system:true}]) {
                app.drives = [Object.assign({}, drive, protection)]
                check("standby", false)
            }
            for (const unsupported of [{sleeping:null}, {sleeping:undefined}, {pmSupported:false},
                                       {rotational:false}, {optical:true}, {ata:false}]) {
                app.drives = [Object.assign({}, drive, unsupported)]
                compare(actions(menu), [])
            }
            // A fresh power reading can arrive while the menu is open.
            app.drives = [drive]
            fake.snapshot = [Object.assign({},drive,{sleeping:true})]
            menu.open()
            tryCompare(menu, "opened", true)
            tryVerify(() => app.disk.sleeping === true)
            verify(menu.opened)
            check("wake", true)
            fake.snapshot = [drive]
            fake.inventoryChanged()
            tryVerify(() => app.disk.sleeping === false)
            check("standby", true)
            menu.close()
            tryCompare(menu, "visible", false)
        }
        function test_power_menu_one_click() {
            const menu = child("driveMenu")
            const drive = Object.assign(settingsDrive({standby:12}), {sleeping:false})
            app.drives = [drive]
            app.selectDrive(drive)
            child("statusBanner").visible = false
            for (const op of ["standby","wake"]) {
                const before = fake.operations
                menu.open()
                tryCompare(menu,"opened",true)
                const item = menu.itemAt(menu.items.findIndex(row => row[0] === op))
                mouseClick(item)
                tryCompare(menu,"visible",false)
                verify(!child("operation").visible)
                compare(fake.operations,before+1)
                compare(fake.last,{op,disk:drive.id,token:drive.token,whole:true,jobId:app.currentJob.jobId})
                fake.snapshot = [Object.assign({},drive,{sleeping:op === "standby"})]
                finishJob({ok:true})
                tryCompare(app,"pending","")
                compare(app.disk.sleeping,op === "standby")
                verify(!child("statusBanner").visible)
                fake.snapshot = null
            }
        }
        function test_second_drive_wake_failure() {
            const drives = fixture(2,1).map(d => Object.assign(d, {
                mediaType:"hdd", rotational:true, ata:true, pmSupported:true, sleeping:true
            }))
            app.drives = drives
            child("statusBanner").visible = false
            for (const drive of drives) {
                app.selectDrive(drive)
                app.ask("wake","Wake Up",true)
                compare(fake.last.disk,drive.id)
                compare(app.pending,"wake")
                if (drive === drives[0]) {
                    fake.snapshot = [Object.assign({},drive,{sleeping:false}),drives[1]]
                    finishJob({ok:true})
                } else {
                    finishJob({error:"Unable to wake the drive."})
                }
                tryCompare(app,"pending","")
            }
            verify(!app.drives[0].sleeping && app.drives[1].sleeping)
            tryCompare(child("statusBanner"),"visible",true)
            verify(child("statusBanner").text.includes("Unable to wake"))
            child("statusBanner").visible = false
            fake.snapshot = null
        }
        function test_power_during_scan() {
            for (const op of ["standby","wake"]) {
                const drive = Object.assign(settingsDrive({standby:12}),{sleeping:op === "wake"})
                const invalid = [{sleeping:!drive.sleeping},{sleeping:null},{token:"replacement"},
                                 {pmSupported:false}, {optical:true}, null]
                if (op === "standby") invalid.push({busy:true},{system:true})
                for (const change of [...invalid,{}]) {
                    const before = fake.operations
                    app.drives = [drive]
                    app.selectDrive(drive)
                    fake.hold = true
                    fake.snapshot = change ? [Object.assign({},drive,change)] : []
                    app.refresh()
                    app.ask(op,op,true)
                    app.ask(op,op,true)
                    verify(!child("operation").visible)
                    compare(fake.operations,before)
                    fake.snapshot = null
                    fake.hold = false
                    tryVerify(() => app.pending !== "scan")
                    if (change && !Object.keys(change).length) {
                        compare(fake.operations,before+1)
                        compare(fake.last.op,op)
                        finishJob({ok:true})
                    } else compare(fake.operations,before)
                }
            }
        }
        function test_drive_standby() {
            scene.width = app.implicitWidth
            scene.height = app.implicitHeight
            const drives = fixture(2,1)
            Object.assign(drives[0],{mediaType:"hdd",model:"WDC WD82PURZ-85TEUY0",dev:"/dev/sda",
                                     size:8001563222016,rotation:7200,sleeping:true})
            Object.assign(drives[1],{mediaType:"hdd",model:"TOSHIBA DT01ACA200",dev:"/dev/sdb",
                                     size:2000398934016,rotation:7200,sleeping:false})
            app.drives = drives
            app.selectDrive(drives[0])
            wait(120)
            verify(findChild(child("sidebarIcon0"),"standbyIcon").visible)
            compare(findChild(child("sidebarIcon0"),"standbyIcon").x,findChild(child("sidebarIcon0"),"driveAlert").x)
            compare(findChild(child("sidebarIcon0"),"standbyIcon").y,findChild(child("sidebarIcon0"),"driveAlert").y)
            verify(!findChild(child("sidebarIcon1"),"standbyIcon").visible)
            verify(child("drive0").Accessible.name.includes("standby"))
            app.drives = [Object.assign({},drives[0],{healthLevel:1}),drives[1]]
            wait(80)
            const standby = findChild(child("sidebarIcon0"),"standbyIcon")
            const warning = findChild(child("sidebarIcon0"),"driveAlert")
            verify(standby.visible && warning.visible)
            verify(standby.y + standby.height <= warning.y + warning.height / 2 + 1)
            const summaryLines = child("driveSummary0").lineCount
            verify(!child("driveSummary0").truncated)
            verify(standby.x + standby.width <= warning.x || warning.x + warning.width <= standby.x)
            app.drives = [Object.assign({},drives[0],{sleeping:false}),drives[1]]
            wait(80)
            verify(!findChild(child("sidebarIcon0"),"standbyIcon").visible)
            compare(child("driveSummary0").lineCount,summaryLines)
        }
        function test_shared_drive_icon() {
            scene.width = app.implicitWidth
            scene.height = app.implicitHeight
            const disk = Object.assign({},fixture(1,1)[0],{mediaType:"hdd",model:"WDC WD82PURZ-85TEUY0",
                dev:"/dev/sda",size:8001563222016,rotation:7200,sleeping:true,healthLevel:1,
                smart:true,smartEnabled:true,updated:1,ata:true})
            app.drives = [disk]
            app.selectDrive(disk)
            wait(100)
            function checkStatus(icon, sleeping, level) {
                compare(icon.mediaType,"hdd")
                compare(icon.alertLevel,level)
                const sleep = findChild(icon,"standbyIcon")
                const alert = findChild(icon,"driveAlert")
                compare(sleep.visible,sleeping)
                compare(alert.visible,level > 0)
                if (sleeping && level) {
                    verify(sleep.y < alert.y)
                    compare(sleep.width,alert.width)
                    verify(Math.abs(sleep.x - alert.x) >= sleep.width)
                }
            }
            checkStatus(child("sidebarIcon0"),true,1)
            checkStatus(child("headerIcon"),true,1)
            for (const [op,title,name,iconName] of [
                ["smart","Drive Health Status","results","reportIcon"],
                ["benchmark","Benchmark Drive","benchmark","benchmarkIcon"],
                ["initialize","Format Drive","operation","operationIcon"]
            ]) {
                app.ask(op,title,true)
                const dialog = child(name)
                tryCompare(dialog,"opened",true)
                const icon = findChild(dialog.contentItem,iconName)
                checkStatus(icon,true,1)
                const sleep = findChild(icon,"standbyIcon")
                tryVerify(() => {
                    const position = sleep.mapToItem(dialog.contentItem,0,0)
                    return position.x >= 0 && position.y >= 0
                        && position.x + sleep.width <= dialog.contentItem.width
                })
                app.drives = [Object.assign({},disk,{sleeping:false,temperatureLevel:2})]
                checkStatus(icon,false,2)
                checkStatus(child("headerIcon"),false,2)
                app.drives = [Object.assign({},disk,{healthLevel:0})]
                checkStatus(icon,true,0)
                dialog.close()
                tryVerify(() => !dialog?.visible)
                app.drives = [disk]
            }
        }
        function test_drive_icons() {
            let devices = fixture(7, 1)
            let types = ["hdd","ssd","usb","usb_hdd","sd","mmc","removable"]
            types.forEach((type,i)=>devices[i].mediaType=type)
            app.drives=devices
            wait(100)
            for (let i=0;i<types.length;i++) {
                let entry=child("sidebarIcon"+i)
                compare(entry.mediaType,types[i])
                mouseClick(child("drive"+i))
                let header=child("headerIcon")
                compare(header.mediaType,types[i])
                for (const icon of [entry, header]) {
                    const badge = findChild(icon, "driveBadge")
                    compare(badge.border.width, types[i] === "ssd" && app.color.hslLightness < 0.5 ? 1 : 0)
                    if (badge.border.width > 0) compare(badge.border.color.toString(), "#7f8c8d")
                }
                if (types[i] === "hdd") {
                    const expected = app.size(app.disk.size) + " HDD"
                    compare(child("driveSummary0").text,expected)
                    compare(child("headerSummary").text,expected)
                }
                if (["usb","usb_hdd"].includes(types[i])) verify(app.subtitle(app.disk).endsWith(" USB Drive"))
                if (types[i] === "removable") verify(app.subtitle(app.disk).includes("Removable drive"))
                if (["usb","usb_hdd","removable"].includes(types[i])) {
                    tryCompare(findChild(entry,"usbArtwork"),"status",Image.Ready)
                    tryCompare(findChild(header,"usbArtwork"),"status",Image.Ready)
                }
            }
            for (let [key,value,icon] of [["optical",true,"drive-optical"],["file","test.img","application-x-cd-image"],["backing","/dev/test","folder-decrypted"]]) {
                let special=fixture(1,1)
                special[0][key]=value
                app.drives=special
                compare(child("headerIcon").themeIconName,icon)
            }
        }
        function test_sidebar_scrollbar_gutter() {
            scene.width = app.implicitWidth
            scene.height = app.implicitHeight
            const disks = fixture(12, 1)
            Object.assign(disks[0],{model:"Samsung SSD 990 PRO 1TB",dev:"/dev/nvme2n1",size:1000204886016,system:true})
            Object.assign(disks[1],{mediaType:"hdd",model:"WDC WD82PURZ-85TEUY0",dev:"/dev/sda",
                                   size:8001563222016,rotation:7200,sleeping:true})
            Object.assign(disks[2],{mediaType:"hdd",model:"TOSHIBA DT01ACA200",dev:"/dev/sdb",
                                   size:2000398934016,rotation:7200,sleeping:true,healthLevel:1})
            app.drives = disks
            app.selectDrive(disks[1])
            const list = child("driveList")
            const bar = child("driveScroll")
            tryVerify(() => list.contentHeight > list.height)
            mouseMove(bar,bar.width/2,40)
            wait(300)
            const entry = child("drive1").background
            const edge = bar.mapToItem(list,0,0).x
            const left = entry.mapToItem(list,0,0).x
            compare(bar.width,16)
            compare(bar.contentItem.width,8)
            compare(app.rtl ? left - edge - bar.width : edge - left - entry.width,12)
            verify(!child("driveModel1").truncated && !child("driveSummary1").truncated)
            const handle = bar.contentItem
            mouseDrag(handle,handle.width / 2,10,0,55,Qt.LeftButton)
            tryVerify(() => list.contentY > 0)
            list.positionViewAtEnd()
            wait(100)
            verify(list.atYEnd)
            const last = child("drive11")
            verify(last.mapToItem(list,0,last.height).y <= list.height + 1)
            simulate("scan")
            finishJob({drives:[disks[0],disks[2],disks[1]]})
            tryCompare(list,"currentIndex",2)
            compare(app.disk.id,disks[1].id)
            tryCompare(list,"gutter",0)
            tryCompare(child("drive2").background,"width",list.width - 20)
        }
        function test_sidebar_drive_identity() {
            const devices = fixture(4, 1)
            Object.assign(devices[0], {vendor:"QEMU", model:"QEMU HARDDISK", dev:"/dev/sdb", size:32 * 1024**3})
            Object.assign(devices[1], {vendor:"Example", model:"Fast Storage Pro 9000", dev:"/dev/nvme0n1"})
            Object.assign(devices[2], {optical:true, model:"QEMU DVD-ROM", size:0})
            devices[3].model = ""
            app.drives = devices
            wait(80)
            const model = child("driveModel0")
            const summary = child("driveSummary0")
            const path = child("drivePath0")
            compare(model.text, "QEMU HARDDISK")
            compare(summary.text, app.size(devices[0].size) + " SSD")
            compare(path.text, app.ltr("/dev/sdb"))
            verify(model.y + model.height <= summary.y)
            verify(summary.y + summary.height <= path.y)
            compare(child("driveModel1").text, "Example Fast Storage Pro 9000")
            verify(child("driveSummary1").text.endsWith(" NVMe SSD"))
            compare(child("driveModel2").text, "QEMU DVD-ROM")
            compare(child("driveSummary2").text, "No media")
            compare(child("driveModel3").text, app.title(devices[3]))
            verify(!child("driveSummary3").visible)
        }
        function test_sidebar_wraps_long_names() {
            const devices = fixture(3, 1)
            devices[0].model = "Example Fast Storage Pro 9000"
            devices[1].model = "NVME0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"
            devices[1].display = "/dev/mapper/0123456789abcdef0123456789abcdef"
            app.drives = devices
            for (const width of [app.implicitWidth, 1000]) {
                scene.width = width
                wait(100)
                if (width === app.implicitWidth) verify(child("driveModel0").lineCount > 1)
                for (let i = 0; i < 2; ++i) {
                    const entry = child("drive" + i)
                    let bottom = 0
                    for (const name of ["driveModel", "driveSummary", "drivePath"]) {
                        const label = child(name + i)
                        const pos = label.mapToItem(entry, 0, 0)
                        verify(!label.truncated && label.contentWidth <= label.width + 1, name)
                        verify(pos.y >= bottom, name)
                        bottom = pos.y + label.contentHeight
                    }
                    verify(bottom <= entry.height)
                    verify(entry.y + entry.height <= child("drive" + (i + 1)).y)
                }
            }
        }
        function test_nvme_interface_and_temperature() {
            const view = child("driveView")
            const drive = Object.assign({},app.disk,{dev:"/dev/nvme0n1", bus:"", nvme:true,
                            smart:true, smartEnabled:true, updated:1, temperature:276})
            app.drives = [drive]
            compare(view.interfaceText, "NVMe")
            compare(view.assessment, "Healthy")
            compare(view.temperatureText, "3 °C")
            app.drives = [Object.assign({},drive,{pcie:{ generation:3, lanes:4, rate:8 }})]
            compare(view.interfaceText, "PCIe Gen 3 x4")
            const maximum = {generation:3, lanes:4, rate:8}
            for (const [generation, rate, lanes, expected] of [
                [3, 8, 4, "PCIe Gen 3 x4"],
                [2, 5, 4, "PCIe Gen 2 x4 (supports Gen 3 x4)"],
                [3, 8, 2, "PCIe Gen 3 x2 (supports Gen 3 x4)"],
                [2, 5, 1, "PCIe Gen 2 x1 (supports Gen 3 x4)"],
                [null, null, null, "PCIe"]
            ]) {
                app.drives = [Object.assign({},drive,{pcie:{generation, rate, lanes, maximum}})]
                compare(view.interfaceText, expected)
            }
            app.drives = [Object.assign({},drive,{pcie:{}, temperature:0})]
            compare(view.interfaceText, "PCIe")
            compare(view.assessment, "Healthy")
            compare(view.temperatureText, "")
        }
        function test_fullscreen_restore() {
            const disks = fixture(12, 8)
            const last = disks[0].volumes[7]
            Object.assign(last, {mount:"/mnt/Projects", fsTotal:last.size,
                                 fsUsed:last.size/4, available:last.size*3/4})
            app.drives = disks
            app.selectDrive(disks[0])
            app.volumeKey = last.key
            const details = child("details")
            const map = child("volumeMap")
            const menu = child("driveOptionsButton")
            const normal = [app.implicitWidth,app.implicitHeight]
            // Logical KWin client areas, including a 1080p screen at 200%.
            for (const [w,h] of [normal,[1920,1052],[1920,1080],[1920,1052],normal,
                                 [960,512],[960,540],[960,512],[842,512],normal]) {
                scene.width = w
                scene.height = h
                wait(80)
                compare(app.volumeKey,last.key)
                verify(child("partitionUsage").visible && child("driveList").visible)
                verify(map.width >= details.width - 56)
                const position = menu.mapToItem(scene,0,0)
                verify((app.rtl ? position.x : w - position.x - menu.width) <= 20)
                const tile = child("tile7")
                const x = tile.mapToItem(map,0,0).x
                verify(x >= -1 && x + tile.width <= map.width + 1, "Selected partition should stay visible")
                if (w >= 1920) compare(map.contentWidth,map.width)
                if (h < 540) details.contentY = Math.max(0,details.contentHeight - details.height)
                if (h >= normal[1]) tryCompare(details,"contentY",0)
            }
        }
        function test_live_partition_height() {
            verify(app.implicitHeight >= 649)
            compare(app.windowHeight(800), Math.min(app.implicitHeight,720))
            if (child("headerSummary").implicitHeight === 16) compare(app.windowHeight(800), 649)
            compare(app.windowHeight(1080), app.implicitHeight)
            compare(app.windowHeight(2160), app.implicitHeight)
            verify(app.windowHeight(600) <= 540)
            scene.width = app.implicitWidth
            scene.height = app.windowHeight(800)
            const gib = 1024 ** 3
            const efi = {key:"efi",number:1,dev:"/dev/sda1",size:1023*1024**2,fs:"vfat",version:"FAT32",label:"EFI",filesystem:true}
            const fs = {dev:"/dev/dm-0",size:31*gib,filesystem:true,fs:"btrfs",label:"Fluff Linux",
                mount:"/run/media/fluff/Fluff Linux",fsTotal:31*gib,fsUsed:11.7*gib,available:18.8*gib,
                uuid:"15667746-6c4e-442d-9b43-b585859576a2"}
            const part = {key:"data",number:2,dev:"/dev/sda2",size:31*gib,name:"Fluff Linux",
                encrypted:true,unlocked:true,version:"2",cleartext:fs}
            const disk = {id:"disk",dev:"/dev/sda",model:"QEMU HARDDISK",serial:"drive-scsi0",
                revision:"2.5+",size:32*gib,table:"gpt",mediaType:"ssd",bus:"scsi",volumes:[efi,part]}
            const details = child("details")
            for (const smart of [false, true]) {
                const mounted = Object.assign({}, fs, {ro:smart})
                app.drives = [Object.assign({}, disk, {smart,smartEnabled:smart,updated:1,temperature:306,
                    healthLevel:1,volumes:[efi,Object.assign({},part,{cleartext:mounted})]})]
                app.selectDrive(app.disk)
                app.selectVolume(part.key)
                wait(150)
                verify(child("partitionUsage").visible)
                const facts = child("volumeFacts")
                compare(facts.rows.filter(row => row[1]).length, smart ? 7 : 6)
                verify(facts.mapToItem(scene,0,facts.height).y <= scene.height)
                verify(details.contentHeight <= details.height, details.contentHeight + " > " + details.height)
                compare(details.gutter, 0)
                const viewHeight = details.height
                const banner = child("statusBanner")
                for (const error of [false, true]) {
                    app.notice(error ? ["Could not mount the partition.", "Try again."] : "Completed.", error)
                    wait(300)
                    const pos = banner.mapToItem(details, 0, 0)
                    verify(banner.visible && banner.height > 0)
                    verify(pos.x >= 0 && pos.x + banner.width <= details.width)
                    compare(pos.y + banner.height, viewHeight - 14)
                    compare(details.height, viewHeight)
                    compare(details.gutter, 0)
                    banner.visible = false
                }
                // Extra height alone should never change the layout.
                const bottom = facts.mapToItem(scene, 0, facts.height).y
                for (const h of [724, 1080, 2160, app.windowHeight(800)]) {
                    scene.height = h
                    wait(50)
                    compare(facts.spacing, 3)
                    compare(facts.mapToItem(scene, 0, facts.height).y, bottom)
                    compare(details.gutter, 0)
                }
            }
        }
        function test_window_text_and_dialog_sizes() {
            const drive = Object.assign(settingsDrive({standby:120,apm:127,cache:true}),
                                        {smart:true,smartEnabled:true,updated:1})
            app.drives = [drive]
            app.selectDrive(drive)
            app.selectVolume(drive.volumes[0].key)
            const normal = [app.implicitWidth, app.implicitHeight]
            const before = fake.operations
            const operation = child("operation")
            const encryption = operation.encryptionDialog
            for (const [name,show] of [
                ["aboutDialog", () => child("aboutDialog").open()],
                ["imageRecovery", () => child("imageRecovery").open()],
                ["driveSettings", () => app.ask("settings","Drive Settings",true)],
                ["results", () => app.ask("smart","",true)],
                ["benchmark", () => app.ask("benchmark","Benchmark Drive",true)],
                ["encryption", () => {
                    // Open the parent before its transient encryption window.
                    openSettingsFor(drive)
                    choosePartitionTool("encrypt")
                    mouseClick(findChild(operation, "encrypt"))
                }],
                ["operation", () => openSettingsFor(drive)]
            ]) {
                scene.width=normal[0]; scene.height=normal[1]
                show()
                const dialog = name === "encryption" ? encryption : child(name)
                tryCompare(dialog, "opened", true)
                wait(80)
                const win = dialog.dialogWindow
                verify(win.visible && win !== scene.Window.window)
                compare(dialog.contentItem.Window.window, win)
                const tool = name === "results" || name === "benchmark"
                compare(win.transientParent, tool ? null : dialog === encryption ? operation.dialogWindow : scene.Window.window)
                compare(win.modality, tool ? Qt.NonModal : Qt.WindowModal)
                compare(win.flags & Qt.WindowType_Mask, tool ? Qt.Window : Qt.Dialog)
                verify(!(win.flags & (Qt.FramelessWindowHint | Qt.WindowStaysOnTopHint)))
                compare(win.title, dialog.windowTitle)
                const smallWidth = dialog.width
                for (const [w,h] of [[1920,1080],[2560,1440],[1280,800],[1024,768],[960,540],normal]) {
                    scene.width=w; scene.height=h
                    wait(100)
                    if (!tool) verify(dialog.width <= w && dialog.height <= h, name)
                    tryCompare(win, "width", Math.ceil(dialog.width))
                    tryCompare(win, "height", Math.ceil(dialog.height))
                    compare(dialog.font.pixelSize, child("headerSummary").font.pixelSize)
                    compare(dialog.font.pixelSize, app.basePixels + (w >= 1920 ? 3 : w >= 1280 ? 2 : w >= 1024 ? 1 : 0))
                    if (tool) compare(dialog.width,smallWidth)
                    else if (w >= 1920) verify(dialog.width > smallWidth, name)
                }
                compare(dialog.width,smallWidth)
                win.close()
                tryVerify(() => !win?.visible)
                tryVerify(() => !dialog?.visible)
                if (dialog === encryption) {
                    operation.close()
                    tryCompare(operation, "visible", false)
                }
            }
            compare(fake.operations,before)
        }
        function test_full_drive_at_minimum_height() {
            scene.width = app.implicitWidth
            scene.height = app.implicitHeight
            const disk = {id:"hdd",dev:"/dev/sdb",model:"TOSHIBA DT01ACA200",serial:"453WZZMAS",revision:"MX4OABB0",
                wwn:"0x5000039ffaf700db",size:2000398934016,table:"gpt",rotation:7200,mediaType:"hdd",bus:"sata",linkMbps:6000,
                smart:true,smartEnabled:true,updated:1,temperature:306,volumes:[{key:"data",dev:"/dev/sdb1",number:1,
                    size:2000396836864,filesystem:true,fs:"ext4",label:"2tb-hdd",uuid:"b1fb0fe9-b785-4a5d-a57f-a949cd022c9c"}]}
            const details = child("details")
            for (const mounted of [false, true]) {
                const part = disk.volumes[0]
                if (mounted) Object.assign(part, {mount:"/mnt/2tb-hdd", fsTotal:part.size,
                                                 fsUsed:500000000000, available:part.size - 500000000000})
                app.drives = [Object.assign({},disk,{volumes:[Object.assign({},part)]})]
                app.selectDrive(app.disk)
                wait(60)
                mouseClick(child("tile0"))
                wait(100)
                compare(child("partitionUsage").visible, mounted)
                verify(details.contentHeight <= details.height, details.contentHeight + " > " + details.height)
                const mount = child("primaryVolumeAction")
                const settings = child("partitionOptionsButton")
                compare(mount.hint, mounted ? "Unmount" : "Mount")
                compare(app.rtl ? settings.x - mount.x - mount.width : mount.x - settings.x - settings.width,
                        child("partitionActions").spacing)
            }
        }
        function test_minimum_two_pane_layout() {
            scene.width = app.implicitWidth
            scene.height = app.implicitHeight
            const efi = {key:"esp",number:1,dev:"/dev/nvme0n1p1",size:1023*1048576,available:993735475,fsUsed:76844237,fsTotal:1070579712,
                         label:"EFI",partType:"c12a7328-f81f-11d2-ba4b-00a0c93ec93b",filesystem:true,fs:"vfat",version:"FAT32",
                         mount:"/boot",mounts:["/boot"],busy:true,system:true,uuid:"94DA-454C"}
            const linux = {key:"root",number:2,dev:"/dev/nvme0n1p2",size:254985000000,label:"Fluff Linux",filesystem:true,
                           fs:"btrfs",mount:"/",mounts:["/"],busy:true,system:true}
            const disk = {id:"a",dev:"/dev/nvme0n1",model:"SAMSUNG MZVLQ256HAJD-000H1",revision:"HPS4NFXV",serial:"SAMPLE0429221",size:256060514304,
                          nvme:true,mediaType:"ssd",pcie:{generation:3,rate:8,lanes:4},table:"gpt",smart:true,smartEnabled:true,
                          updated:1,lifeRemaining:94,temperature:277,warningC:60,criticalC:70,volumes:[efi,linux]}
            app.drives = [disk]
            app.selectDrive(disk)
            app.volumeKey = app.volumes[0].key
            wait(150)
            const header = child("headerModel")
            const details = child("details")
            const map = child("volumeMap")
            verify(child("driveList").visible && details.visible)
            compare(header.lineCount, 1)
            verify(!header.truncated)
            compare(map.contentWidth, map.width)
            for (const i of [0,1]) {
                const summary = child("partitionSize" + i)
                const path = child("partitionDetail" + i)
                compare(summary.lineCount, 1)
                verify(!summary.truncated && !path.truncated)
                verify(path.y + path.height <= child("partitionStatus" + i).y)
            }
            verify(details.contentHeight <= details.height)
            const facts = child("volumeFacts")
            verify(!findChild(app,"openMountFolder"))
            const folder = findChild(facts,"factLink")
            verify(folder && folder.visible && folder.enabled)
            compare(folder.path,"/boot")
            verify(folder.mapToItem(details,0,folder.height).y <= details.height)
            folderSpy.clear()
            mouseClick(folder)
            compare(folderSpy.count,1)
            compare(folderSpy.signalArguments[0][0],"file:///boot")
        }
        function test_mount_paths() {
            scene.width = app.implicitWidth
            scene.height = app.implicitHeight
            const disk = fixture(1,1)[0]
            const path = "/run/media/מסמכים/גיבויים/2026/" + "Archive".repeat(18) + "/תמונות #1% & <Projects>/Final"
            Object.assign(disk.volumes[0],{mount:path,mounts:[path,"/"]})
            app.drives = [disk]
            app.selectDrive(disk)
            app.volumeKey = app.volumes[0].key
            wait(100)
            const links = child("volumeFacts").children.map(row => findChild(row,"factLink")).filter(Boolean)
            compare(links.length,2)
            const first = links.find(item => item.path === path)
            const second = links.find(item => item.path === "/")
            verify(first && second)
            verify(first.font.underline)
            compare(first.color,app.ink.readable(first.palette.link, app.palette.window))
            if (app.palette.window.hslLightness >= 0.5)
                verify(contrast(first.color, app.palette.window) >= 4.5)
            verify(first.lineCount >= 4 && first.contentWidth <= first.width + 1)
            function position(name) {
                const index = first.text.indexOf(name)
                verify(index >= 0, name)
                return first.positionToRectangle(index)
            }
            const docs = position("מסמכים")
            const backups = position("גיבויים")
            const year = position("2026")
            verify(docs.x < backups.x && backups.x < year.x)
            folderSpy.clear()
            // A direction isolate separates the slash from the first folder name.
            const startX = position("/").x
            mouseDrag(first,startX,9,7,0)
            verify(first.selectedText.includes("/"))
            compare(folderSpy.count,0)
            first.deselect()
            mouseDrag(first,startX-3,8,55,0)
            verify(first.selectedText.length > 0)
            compare(folderSpy.count,0)
            const menu = findChild(child("volumeFacts"),"mountPathMenu")
            mouseClick(first,first.width/2,first.height/2,Qt.RightButton)
            tryCompare(menu,"opened",true)
            compare(menu.path,path)
            compare(menu.itemAt(0).text,"Copy Path")
            mouseClick(menu.itemAt(0))
            tryCompare(menu,"visible",false)
            copiedPath.clear()
            copiedPath.paste()
            compare(copiedPath.text,path)
            compare(folderSpy.count,0)
            mouseClick(second,second.width/2,second.height/2,Qt.RightButton)
            tryCompare(menu,"opened",true)
            compare(menu.path,"/")
            menu.close()
            tryCompare(menu,"visible",false)
            compare(folderSpy.count,0)
            first.deselect()
            mouseClick(first)
            compare(folderSpy.count,1)
            compare(decodeURIComponent(folderSpy.signalArguments[0][0]),"file://" + path)
            second.forceActiveFocus()
            keyClick(Qt.Key_Return)
            compare(folderSpy.count,2)
            compare(folderSpy.signalArguments[1][0],"file:///")
        }
        function test_drive_health() {
            const view = child("driveView")
            const base = Object.assign({},app.disk,{smart:true, smartEnabled:true, updated:1,
                                                   temperature:273, lifeRemaining:94, nvme:true})
            const show = changes => { app.drives = [Object.assign({},base,changes)] }
            show({})
            compare(view.assessment, "Healthy")
            verify(view.displayStatus.startsWith("<font color="))
            verify(view.displayAssessment.endsWith("Healthy</font>"))
            compare(view.temperatureText, "0 °C")
            show({lifeRemaining:100})
            compare(view.assessment, "Healthy")
            show({lifeRemaining:21, nvme:false})
            compare(view.assessment, "Healthy")
            show({lifeRemaining:20,healthIssues:["wear"],healthLevel:1})
            compare(view.assessment, "Warning")
            compare(view.displayAssessment, view.assessment)
            show({lifeRemaining:0,healthIssues:["exhausted"],healthLevel:2})
            compare(view.assessment, "Critical")
            show({lifeRemaining:5, healthLevel:2, healthIssues:["degraded","wear"]})
            compare(view.assessment, "Critical")
            show({lifeRemaining:null, healthLevel:2,healthIssues:["critical"]})
            compare(view.assessment, "Critical")
            show({nvme:false, healthLevel:2, healthIssues:["failure"], lifeRemaining:null})
            compare(view.assessment, "Critical")
            show({lifeRemaining:101})
            compare(view.assessment, "Healthy")
            show({smartEnabled:false})
            compare(view.assessment, "SMART is disabled")
            compare(view.temperatureText, "")
            show({updated:0})
            compare(view.assessment, "No SMART data")
            compare(view.displayAssessment, view.assessment)
            compare(view.temperatureText, "")
        }
        function test_warning_levels_and_recovery() {
            const view = child("driveView")
            const base = Object.assign({},app.disk,{smart:true,smartEnabled:true,updated:1,lifeRemaining:94,
                                                    nvme:true,warningC:60,criticalC:70})
            const show = changes => { app.drives = [Object.assign({},base,changes)] }
            show({temperature:342,temperatureLevel:1})
            compare(view.temperatureText,"69 °C (high)")
            compare(view.assessment,"Warning")
            tryVerify(()=>!!findChild(app,"sidebarIcon0") && findChild(child("sidebarIcon0"),"driveAlert").visible)
            const badge = findChild(child("sidebarIcon0"),"driveAlert")
            const icon = child("sidebarIcon0")
            compare(badge.parent,icon)
            verify(badge.y <= 0 && badge.y + badge.height > 0)
            verify(app.rtl ? badge.x <= 0 : badge.x + badge.width >= icon.width)
            compare(child("sidebarIcon0").alertLevel,1)
            show({temperature:343,temperatureLevel:2})
            compare(view.temperatureText,"70 °C (critical)")
            compare(view.assessment,"Critical")
            compare(view.displayAssessment, view.assessment)
            tryCompare(child("sidebarIcon0"),"alertLevel",2)
            show({temperature:355,temperatureLevel:2,healthLevel:2,healthIssues:["wear"],lifeRemaining:8})
            compare(view.temperatureText,"82 °C (critical)")
            compare(view.assessment,"Critical")
            tryCompare(child("sidebarIcon0"),"alertLevel",2)
            show({temperature:0,temperatureLevel:2})
            compare(view.temperatureText,"Drive reports a temperature warning")
            show({temperature:305,temperatureLevel:2})
            compare(view.temperatureText,"32 °C (drive temperature alert)")
            show({temperature:305,temperatureLevel:0})
            compare(view.temperatureText,"32 °C")
            compare(view.assessment,"Healthy")
            tryVerify(()=>!!findChild(app,"sidebarIcon0") && !findChild(child("sidebarIcon0"),"driveAlert").visible)
        }
        function test_drive_interface_speeds() {
            const view = child("driveView")
            const drive = app.disk
            for (const [bus, linkMbps, rotation, expected] of [
                ["usb", 480, 0, "USB 480 Mb/s"],
                ["usb", 5000, 0, "USB 5 Gb/s"],
                ["usb", null, 0, "USB"],
                ["sata", 1500, 0, "SATA 1.5 Gb/s"],
                ["sata", 6000, 7200, "SATA 6 Gb/s"],
                ["sas", 12000, 0, "SAS 12 Gb/s"],
                ["scsi", null, 0, "SCSI"],
                ["ide", null, 0, "IDE"],
                ["ata", 0, 7200, ""],
                ["other", 5000, 0, ""],
                ["", null, 5400, ""]
            ]) {
                app.drives = [Object.assign({},drive,{bus,linkMbps,rotation})]
                compare(view.interfaceText, expected)
            }
        }
        function test_hdd_rotation_in_summary() {
            scene.width = app.implicitWidth
            scene.height = app.implicitHeight
            const drive = Object.assign({},app.disk,{size:999.5 * 1024**3,mediaType:"hdd",rotation:7200,bus:"sata",linkMbps:6000})
            app.drives = [drive]
            const capacity = app.size(drive.size)
            const summary = capacity + " HDD (7200RPM)"
            tryCompare(child("headerSummary"),"text",summary)
            tryCompare(child("driveSummary0"),"text",summary)
            wait(80)
            for (const name of ["driveSummary0", "headerSummary"]) {
                const label = child(name)
                compare(label.lineCount, 1)
                verify(!label.truncated && label.contentWidth <= label.width + 1)
            }
            compare(child("driveView").interfaceText,"SATA 6 Gb/s")
            for (const rotation of [0,-1,undefined])
                compare(app.driveSummary(Object.assign({},drive,{rotation})),capacity + " HDD")
            compare(app.driveSummary(Object.assign({},drive,{mediaType:"usb_hdd",rotation:5400})),capacity + " USB Drive")
            compare(app.driveSummary(Object.assign({},drive,{mediaType:"ssd"})),capacity + " SSD")
            compare(app.driveSummary(Object.assign({},drive,{optical:true})),capacity + " Optical disc")
        }
        function test_window_title_and_drive_header() {
            const devices = fixture(3, 1)
            const name = "7335943:ICDPC5ED2ORA6.4T"
            Object.assign(devices[0], {model:name, dev:"/dev/nvme0n1", size:3200631791616, nvme:true})
            Object.assign(devices[1], {model:"", dev:"/dev/sdb"})
            Object.assign(devices[2], {model:"", file:"/tmp/test.img"})
            app.drives = devices
            app.selectDrive(devices[0])
            wait(90)
            const title = text => "Drives - " + (app.rtl ? app.ltr(text) : text)
            compare(app.windowTitle, title(name))
            const model = child("headerModel")
            const summary = child("headerSummary")
            compare(model.text, child("driveModel0").text)
            verify(model.font.bold && model.font.pixelSize > summary.font.pixelSize)
            compare(summary.text, child("driveSummary0").text)
            compare(summary.text, app.size(devices[0].size) + " NVMe SSD")
            verify(model.y + model.height <= summary.y)
            const header = child("headerIcon")
            const menu = child("driveOptionsButton")
            function checkMenuPosition() {
                const button = menu.mapToItem(app, 0, menu.height / 2)
                const firstLine = model.mapToItem(app, 0, model.height / (2 * model.lineCount))
                verify(Math.abs(button.y - firstLine.y) <= 1)
                compare(app.rtl ? button.x : app.width - button.x - menu.width, 12)
            }
            verify(header.mapToItem(app, 0, 0).y < 40)
            checkMenuPosition()
            mouseClick(menu)
            const popup = child("driveMenu")
            tryCompare(popup, "opened", true)
            compare(popup.y, menu.height)
            compare(popup.x, app.rtl ? 0 : menu.width - popup.width)
            popup.close()
            tryCompare(popup, "visible", false)
            mouseClick(child("drive1"))
            compare(app.windowTitle, title("/dev/sdb"))
            compare(model.text, child("driveModel1").text)
            verify(!summary.visible)
            mouseClick(child("drive2"))
            compare(app.windowTitle, title("test.img"))
            compare(model.text, "test.img")
            compare(summary.text, child("driveSummary2").text)
            scene.width = app.implicitWidth
            scene.height = app.implicitHeight
            wait(100)
            verify(child("driveList").visible && child("details").visible)
            compare(app.windowTitle, title("test.img"))
            checkMenuPosition()
            mouseClick(child("drive0"))
            compare(app.windowTitle, title(name))
            wait(80)
            verify(!model.truncated && !summary.truncated)
            app.drives = [Object.assign({}, devices[0], {model:"Example Very Long Samsung Professional NVMe SSD Model 999"})]
            wait(80)
            verify(model.lineCount > 1)
            checkMenuPosition()
            app.drives = []
            compare(app.windowTitle, "Drives")
        }
        function test_action_buttons() {
            const primary = child("primaryVolumeAction")
            const remove = child("deleteVolumeAction")
            mouseMove(scene, 500, 100)
            const idle = primary.background.color.toString()
            for (const button of [primary, remove]) {
                verify(!button.flat && !button.highlighted)
                compare(button.background.color.a, 1)
                compare(button.background.color.toString(), idle)
                compare(button.background.border.width, 0)
            }
            for (const name of ["driveOptionsButton", "imageMenuButton", "aboutButton"]) {
                const button = child(name)
                verify(button.flat && !button.highlighted)
                compare(button.background.color.a, 0)
                compare(button.background.border.width, 0)
                mouseMove(button, 12, 12)
                tryCompare(button, "hovered", true)
                verify(button.background.color.a > 0)
                mouseMove(scene, 500, 100)
                tryVerify(() => button.background.color.a === 0)
            }
            compare(remove.symbol, "user-trash-symbolic")
            mouseMove(remove, 12, 12)
            tryCompare(remove, "hovered", true)
            const hover = remove.background.color.toString()
            verify(hover !== idle)
            compare(remove.background.border.width, 0)
            mousePress(remove)
            verify(remove.background.color.toString() !== hover)
            mouseRelease(remove)
            const dialog = child("operation")
            tryCompare(dialog, "opened", true)
            compare(dialog.op, "delete")
            verify(!findChild(dialog, "apply").enabled)
            dialog.close()
        }
        function choosePartitionTool(op) {
            const dialog = child("operation")
            const tabs = child("partitionTabs")
            const index = dialog.pages.findIndex(group => group.actions.some(item => item.op === op))
            verify(index >= 0,op)
            if (tabs.currentIndex !== index) mouseClick(tabs.itemAt(index))
            tryCompare(tabs,"currentIndex",index)
            wait(60)
            const tools = child("partitionToolTabs")
            const actions = dialog.pages[index].actions
            const toolIndex = actions.findIndex(item => item.op === op)
            verify(tools instanceof TabBar)
            compare(tools.count,actions.length)
            compare(tools.visible,actions.length > 1)
            const button = tools.itemAt(toolIndex)
            verify(button instanceof TabButton)
            compare(button.text,actions[toolIndex].label)
            if (dialog.op !== op) mouseClick(button)
            tryCompare(tools,"currentIndex",toolIndex)
            verify(button.checked)
            tryCompare(dialog,"op",op)
            wait(25)
        }
        function openSettingsFor(d) {
            // A scan publishes a fresh snapshot even when the selected key
            // stays the same and a test has edited the fixture in place.
            app.drives = [JSON.parse(JSON.stringify(d))]
            app.selectDrive(app.disk)
            app.selectVolume(d.volumes[0].key)
            const menu = child("volumeMenu")
            compare(menu.items.map(item => item[0]), ["partitionSettings","backup","restore","format"])
            menu.itemAt(0).click()
            const dialog = child("operation")
            tryCompare(dialog,"opened",true)
            compare(dialog.title,"Partition Settings")
            verify(dialog.settingsMode)
            return dialog
        }
        function test_resize_preview() {
            const disk = fixture(1,2)[0]
            const v = disk.volumes[0]
            const mib = 1048576
            disk.size += 512*mib
            v.resize = {min:512,max:1536}
            v.label = "גיבוי (USB)"
            disk.volumes.splice(1,0,{key:"gap",free:true,size:512*mib})
            app.drives = [disk]
            app.selectDrive(disk)
            app.selectVolume(v.key)
            const menu = child("volumeMenu")
            compare(menu.items.map(item => item[0]), ["partitionSettings","resize","backup","restore","format"])
            menu.itemAt(1).click()
            const dialog = child("operation")
            tryCompare(dialog,"opened",true)
            compare(dialog.title, "Resize Partition")
            verify(!child("volumeLabel").visible)
            const slider = child("partitionSlider")
            const field = child("partitionMiB")
            const preview = child("resizePreview")
            const apply = child("apply")
            compare(slider.from,512)
            compare(slider.to,1536)
            compare(slider.value,1024)
            verify(slider.width > dialog.availableWidth / 2)
            verify(!apply.enabled && !dialog.settingsMode)
            // The live map is a preview. Neither the neighbor nor free space
            // can redirect the action away from the original partition.
            for (const name of ["tile2", "tile1"]) {
                const tile = findChild(preview, name)
                verify(tile && !tile.enabled)
                mouseClick(tile)
                compare(app.vol.key, v.key)
                compare(dialog.v.key, v.key)
                compare(slider.value, 1024)
            }
            slider.forceActiveFocus()
            keyClick(Qt.Key_Right)
            tryVerify(()=>slider.value !== 1024)
            compare(preview.shownParts[0].size, slider.value*mib)
            for (let j=0;j<45;j++) {
                const value = 512 + (j*97)%1025
                field.text = String(value)
                compare(preview.shownParts[0].size, value*mib)
                compare(preview.shownParts[1].size, (1536-value)*mib)
                compare(preview.shownParts[2].key, disk.volumes[2].key)
            }
            field.text = "1536"
            compare(preview.shownParts.length,2)
            mouseClick(child("confirmYes"))
            verify(apply.enabled)
            field.text = "1537"
            verify(!apply.enabled && !dialog.validSize && child("confirmNo").checked)
            field.text = "511"
            verify(!dialog.validSize)
            compare(disk.volumes[0].size,1024*mib)
            compare(disk.volumes[1].size,512*mib)
            field.text = "768"
            mouseClick(child("confirmYes"))
            mouseClick(apply)
            compare(fake.last.op,"resize")
            compare(fake.last.key,v.key)
            compare(fake.last.mib,768)
            compare(fake.last.confirm,v.dev)
            finishJob({ok:true})
            tryCompare(dialog,"visible",false)
        }
        function test_partition_settings() {
            scene.width = app.implicitWidth
            scene.height = app.implicitHeight
            const disk = fixture(1,2)[0]
            const v = disk.volumes[0]
            Object.assign(v,{name:"Archive",partType:"0fc63daf-8483-4772-8e79-3d69d8477de4",
                flags:"9223372036854775808",flagBits:[63],offset:1048576})
            const dialog = openSettingsFor(disk)
            const button = child("apply")
            const label = child("volumeLabel")
            const yes = child("confirmYes")
            const no = child("confirmNo")
            const control = name => findChild(dialog.contentItem,name)
            const start = fake.operations
            compare(child("partitionTabs").count,4)
            verify(!dialog.tools.some(t=>["backup","restore"].includes(t.op)))
            compare(dialog.op,"type")
            verify(!dialog.tools.some(t => t.op === "name"))
            choosePartitionTool("label")
            compare(label.text,v.label)
            verify(!button.enabled && !yes.visible)
            label.text = "גיבוי (Projects) 2027"
            label.forceActiveFocus()
            label.selectAll()
            compare(label.selectedText,label.text)
            label.deselect()
            label.cursorPosition = label.text.indexOf("Projects") + 2
            keyClick(Qt.Key_Right,Qt.ShiftModifier)
            compare(label.selectedText,"r")
            verify(button.enabled && !yes.visible && !no.visible)
            label.text = ""
            verify(button.enabled && !yes.visible)
            label.text = v.label
            verify(!button.enabled && !yes.visible)
            choosePartitionTool("type")
            const picker = child("partitionTypePreset")
            compare(picker.currentText,"Linux filesystem")
            verify(!label.visible && !button.enabled)
            picker.currentIndex = 1
            picker.activated(1)
            compare(label.text,"ebd0a0a2-b9e5-4433-87c0-68b6b72699c7")
            mouseClick(yes)
            verify(button.enabled)
            picker.currentIndex = picker.count-1
            picker.activated(picker.currentIndex)
            verify(no.checked && label.visible)
            label.text = "invalid"
            mouseClick(yes)
            verify(!button.enabled)
            choosePartitionTool("flags")
            verify(no.checked && !button.enabled)
            verify(control("flag_63").checked)
            mouseClick(control("flag_2"))
            mouseClick(yes)
            verify(button.enabled)
            mouseClick(control("flag_2"))
            verify(no.checked && dialog.unchanged)
            mouseClick(child("rawFlags"))
            label.text = "18446744073709551616"
            verify(!!dialog.inputIssue)
            label.text = "18446744073709551615"
            compare(dialog.inputIssue,"")
            choosePartitionTool("label")
            compare(label.text,v.label)
            verify(!yes.visible && !button.enabled)
            verify(!dialog.tools.some(t => t.op === "check"))
            choosePartitionTool("repair")
            compare(button.text,"Check and Repair")
            verify(button.enabled && !yes.visible && !no.visible)
            choosePartitionTool("ownership")
            verify(no.checked && !button.enabled)
            mouseClick(yes)
            mouseClick(child("recursive"))
            verify(no.checked)
            choosePartitionTool("fstab")
            verify(no.checked)
            verify(!child("autoMount").checked && !button.enabled)
            mouseClick(child("autoMount"))
            verify(button.enabled && !yes.visible && !no.visible)
            child("mountPoint").currentIndex = 1
            verify(button.enabled && !yes.visible && !no.visible)
            choosePartitionTool("flags")
            verify(!dialog.imageInfo && no.checked && !child("rawFlags").checked)
            compare(fake.operations,start)
            mouseClick(control("flag_2"))
            mouseClick(yes)
            mouseClick(button)
            compare(fake.last.op,"flags")
            compare(fake.last.confirm,v.dev)
            compare(fake.last.flagChanges,{"2":true})
            verify(!fake.last.file && !fake.last.password && !fake.last.recursive)
            compare(fake.operations,start+1)
            finishJob({staleTarget:true})
            tryCompare(dialog,"visible",false)
        }
        function test_decrypt_partition() {
            for (const state of ["locked", "unmounted", "mounted"]) {
                const mounted = state === "mounted"
                const unlocked = state !== "locked"
                const d = fixture(1,1)[0]
                const v = d.volumes[0]
                const inner = Object.assign({},v,{id:"clear",token:"inner",mount:mounted ? "/mnt/Docs" : "",busy:mounted})
                Object.assign(v,{fs:"crypto_LUKS",version:"2",encrypted:true,filesystem:false,
                    busy:unlocked,unlocked:unlocked,cleartext:unlocked?inner:null})
                const dialog=openSettingsFor(d)
                choosePartitionTool("decrypt")
                const description = child("toolDescription")
                verify(description.visible)
                compare(description.text, mounted
                    ? "This removes encryption and keeps your files. Close open files first. Drives will unmount the partition before decryption."
                    : "This removes encryption and keeps your files.")
                const key=child("currentPassword")
                const apply=child("apply")
                verify(!apply.enabled && !key.visible && child("confirmNo").checked)
                verify(child("confirmWarning").text.includes("cannot be cancelled"))
                mouseClick(child("confirmYes"))
                mouseClick(apply)
                compare(fake.last.op,"decrypt")
                compare(fake.last.password,"")
                compare(fake.last.confirm,v.dev)
                compare(fake.last.mappingToken,unlocked ? inner.token : undefined)
                tryCompare(dialog,"visible",false)
                const reply={passwordRequired:true,disk:d.id,token:d.token,key:v.key,mappingToken:inner.token}
                finishJob(Object.assign({},reply,{mappingToken:unlocked ? inner.token : null}))
                tryCompare(dialog,"opened",true)
                verify(key.visible && !apply.enabled && !key.text)
                key.text="saved recovery key"
                mouseClick(apply)
                compare(fake.last.password,"saved recovery key")
                compare(fake.last.op,"decrypt")
                tryCompare(dialog,"visible",false)
                verify(!key.text)
                finishJob({progress:0.25,bytesPerSecond:10000000,secondsLeft:10})
                verify(child("jobPercent").visible && child("jobTimeLeft").visible && !child("cancelJob").visible)
                finishJob({progress:1})
                compare(child("jobLabel").text,"Finishing decryption...")
                finishJob({staleTarget:true})
                fake.tpmPresent=false
                try {
                    openSettingsFor(d)
                    choosePartitionTool("decrypt")
                    const before = fake.operations
                    verify(!key.visible && !apply.enabled)
                    mouseClick(child("confirmYes"))
                    verify(!key.visible && apply.enabled)
                    mouseClick(apply)
                    tryCompare(dialog,"op","decryptKey")
                    compare(dialog.title,"Decrypt Partition")
                    verify(!dialog.settingsMode && !child("confirmYes").visible)
                    verify(!apply.enabled && key.visible && !key.text)
                    tryCompare(key,"activeFocus",true)
                    compare(fake.operations,before)
                    key.text="password"
                    verify(apply.enabled)
                    mouseClick(apply)
                    tryCompare(dialog,"visible",false)
                    compare(fake.last.password,"password")
                    compare(fake.last.mappingToken,unlocked ? inner.token : undefined)
                    compare(fake.last.confirm,v.dev)
                    finishJob(reply)
                    if (!unlocked) verify(!dialog.visible)
                    else {tryCompare(dialog,"opened",true);verify(!key.text);dialog.close();tryCompare(dialog,"visible",false)}
                } finally { fake.tpmPresent=true }
            }
        }
        function test_partition_settings_encrypted() {
            const d = fixture(1,1)[0]
            const part = d.volumes[0]
            const mapping = Object.assign({},part,{id:"mapped",key:"fs",token:"cleartext",dev:"/dev/dm-1"})
            Object.assign(part,{encrypted:true,unlocked:true,busy:true,filesystem:false,fs:"crypto_LUKS",cleartext:mapping})
            const dialog = openSettingsFor(d)
            choosePartitionTool("passphrase")
            child("currentPassword").text = "old"
            child("passphrase").text = "new"
            child("repeat").text = "new"
            verify(child("apply").enabled)
            choosePartitionTool("crypttab")
            verify(!child("currentPassword").text && !child("passphrase").text && !child("repeat").text)
            compare(dialog.d.id,d.id)
            choosePartitionTool("label")
            compare(dialog.d.id,mapping.id)
            child("volumeLabel").text = "Data"
            verify(!child("confirmYes").visible)
            mouseClick(child("apply"))
            compare(fake.last.confirm,mapping.dev)
            compare(fake.last.disk,mapping.id)
            compare(fake.last.key,mapping.key)
            compare(fake.last.token,mapping.token)
            verify(!fake.last.password)
            finishJob({staleTarget:true})
            tryCompare(dialog,"visible",false)
            openSettingsFor(d)
            choosePartitionTool("label")
            fake.snapshot = JSON.parse(JSON.stringify([d]))
            fake.snapshot[0].volumes[0].cleartext.token = "replaced"
            app.refresh()
            tryCompare(dialog,"visible",false)
        }
        function test_clone_disk_image() {
            const disk = fixture(1,2)[0]
            Object.assign(disk,{file:"/tmp/Projects.img",ro:true})
            app.drives = [disk]
            app.selectDrive(disk)
            app.selectVolume(disk.volumes[0].key)
            const menu = child("driveMenu")
            function backup(menu) {
                return menu.itemAt(menu.items.findIndex(item => item[0] === "backup"))
            }
            compare(backup(child("volumeMenu")).text, qsTranslate("Operations","Create Partition Image..."))
            const title = qsTranslate("Operations","Clone Disk Image...").slice(0,-3)
            compare(backup(menu).text, title + "...")
            backup(menu).click()
            const dialog = child("operation")
            tryCompare(dialog, "opened", true)
            compare(dialog.title, title)
            compare(child("apply").text, qsTranslate("OperationDialog","Clone"))
            child("imagePath").text = "/tmp/Copy"
            child("apply").click()
            tryCompare(dialog, "visible", false)
            compare(fake.last.op,"backup")
            verify(fake.last.whole)
            compare(fake.last.file,"/tmp/Copy.img.xz")
            compare(app.jobTitle,title)
            finishJob({backupCancelled:true,whole:true})
            verify(child("statusBanner").text.includes(qsTranslate("Workspace","Disk image cloning was cancelled")))
            app.drives = [Object.assign({},disk,{file:""})]
            compare(backup(menu).text,qsTranslate("Operations","Create Disk Image..."))
        }
        function test_image_partition_manual_mount() {
            const button = child("primaryVolumeAction")
            for (const encrypted of [false, true]) {
                for (const mounted of [false, true]) {
                    const disk = fixture(1,2)[0]
                    disk.file = "/tmp/Projects.img"
                    const v = disk.volumes[0]
                    Object.assign(v, {mount:mounted ? "/mnt/Projects" : "", busy:mounted})
                    if (encrypted) {
                        const inner = Object.assign({}, v, {id:"mapped",key:"fs",token:"cleartext",dev:"/dev/dm-1"})
                        Object.assign(v, {encrypted:true,unlocked:true,filesystem:false,
                            fs:"crypto_LUKS",mount:"",cleartext:inner})
                    }
                    const dialog = openSettingsFor(disk)
                    verify(!dialog.tools.some(tool => tool.op === "fstab"))
                    verify(dialog.pages.some(page => page.title === "Filesystem"))
                    dialog.close()
                    tryCompare(dialog,"visible",false)
                    verify(button.visible && button.enabled)
                    compare(button.hint, mounted ? "Unmount" : "Mount")
                    mouseClick(button)
                    if (mounted && !encrypted) {
                        tryCompare(dialog,"opened",true)
                        child("apply").click()
                        tryCompare(dialog,"visible",false)
                    }
                    compare(fake.last.op, mounted ? "unmount" : "mount")
                    compare(fake.last.disk, encrypted && !mounted ? "mapped" : disk.id)
                    if (mounted && encrypted) compare(fake.last.mappingId, "mapped")
                    finishJob({ok:true})
                }
            }
            const physical = openSettingsFor(fixture(1,2)[0])
            verify(physical.tools.some(tool => tool.op === "fstab"))
        }
        function test_root_mount_tab() {
            const before = fake.operations
            for (const [attrs,visible,mapped] of [
                [{mount:"/",system:true},false,false],
                [{mount:"/home",mounts:["/home","/"],system:true},false,true],
                [{fstab:{dir:"/"}},false,false],
                [{fstab:{multiple:true,entries:[{dir:"/home"},{dir:"/"}]}},false,false],
                [{mount:"/boot",system:true},true,false],
                [{mount:"/home",system:true},true,false],
                [{mount:"/mnt/data"},true,true]
            ]) {
                const disk = fixture(1,1)[0]
                disk.system = true
                const v = disk.volumes[0]
                Object.assign(v,attrs,{busy:!!attrs.mount})
                if (mapped) {
                    const inner = Object.assign({},v,{id:"mapped",key:"fs",token:"cleartext",dev:"/dev/dm-1"})
                    Object.assign(v,{encrypted:true,unlocked:true,busy:true,filesystem:false,
                        fs:"crypto_LUKS",mount:"",mounts:[],cleartext:inner})
                }
                const dialog = openSettingsFor(disk)
                compare(dialog.pages.some(page => page.title === "Mount"),visible)
                verify(dialog.tools.some(tool => tool.op === "label"))
                dialog.close()
                tryCompare(dialog,"visible",false)
            }
            compare(fake.operations,before)
        }
        function test_partition_settings_first_tab() {
            const disk = fixture(1,1)[0]
            const v = disk.volumes[0]
            Object.assign(v,{system:true,busy:true,mount:"/",fs:"btrfs",
                partType:"0fc63daf-8483-4772-8e79-3d69d8477de4"})
            const before = fake.operations
            for (const op of ["encrypt","flags","type"]) {
                const dialog = openSettingsFor(disk)
                compare(child("partitionTabs").currentIndex,0)
                compare(child("partitionToolTabs").currentIndex,0)
                compare(dialog.op,"type")
                verify(dialog.blocked && child("currentTypeName").visible && !child("apply").visible)
                choosePartitionTool(op)
                if (op === "encrypt") verify(dialog.needsRecoverySession)
                else verify(child("toolUnavailable").text.includes("a recovery environment or a Fluff Linux Live session"))
                dialog.close()
                tryCompare(dialog,"visible",false)
            }
            // A filesystem without a partition table starts on its first available tab.
            v.number = 0
            const dialog = openSettingsFor(disk)
            compare(child("partitionTabs").currentIndex,0)
            compare(dialog.op,"label")
            verify(dialog.blocked && !child("apply").visible)
            dialog.close()
            compare(fake.operations,before)
        }
        function test_partition_settings_read_only() {
            const disk = fixture(1,1)[0]
            const v = disk.volumes[0]
            Object.assign(v,{busy:true,mount:"/mnt/nvme-pcie-1",
                partType:"0FC63DAF-8483-4772-8E79-3D69D8477DE4",
                flags:"9223372036854775808",flagBits:[63]})
            const before = fake.operations
            const dialog = openSettingsFor(disk)
            choosePartitionTool("type")
            const value = child("currentMetadataValue")
            verify(value.visible && value.readOnly && value.selectByMouse)
            compare(value.text,v.partType)
            verify(child("currentTypeName").visible)
            compare(child("currentTypeName").text,"Linux filesystem")
            verify(!child("partitionTypePreset").visible && !child("volumeLabel").visible)
            verify(!child("apply").visible && !child("confirmYes").visible)
            dialog.perform()
            choosePartitionTool("flags")
            verify(value.visible && value.text.includes(v.flags))
            verify(!child("rawFlags").visible && !child("apply").visible && !child("confirmYes").visible)
            verify(child("currentFlagNames").visible)
            compare(child("currentFlagNames").text,"Do not automount")
            verify(!child("volumeLabel").visible)
            dialog.perform()
            compare(fake.operations,before)
            dialog.close()
            tryCompare(dialog,"visible",false)
            Object.assign(v,{busy:false,mount:"",ro:true,partType:"abcd1234-1234-5678-9000-123456789abc"})
            openSettingsFor(disk)
            choosePartitionTool("type")
            verify(value.visible && !child("currentTypeName").visible)
            compare(value.text,v.partType)
            verify(!child("volumeLabel").visible && !child("apply").visible)
            verify(!dialog.tools.some(t => t.op === "repair"))
            choosePartitionTool("check")
            verify(child("apply").enabled && !child("confirmYes").visible)
            compare(child("apply").text, "Check")
            dialog.close()
        }
        function test_mounted_maintenance() {
            const before = fake.operations
            for (const ro of [false,true]) {
                const disk = fixture(1,1)[0]
                Object.assign(disk.volumes[0],{fs:"ntfs",busy:true,ro:ro,mount:"/mnt/Work דיסק"})
                const dialog = openSettingsFor(disk)
                choosePartitionTool(ro ? "check" : "repair")
                const prompt = child("toolUnavailable")
                verify(prompt.visible && dialog.blocked)
                compare(prompt.text,ro ? "Unmount this partition to check for filesystem errors."
                    : "Unmount this partition to check and repair filesystem errors.")
                verify(!child("apply").visible && !child("confirmYes").visible)
                dialog.perform()
                compare(fake.operations,before)
                dialog.close()
                tryCompare(dialog,"visible",false)
            }
        }
        function test_maintenance_request() {
            for (const mapped of [false,true]) {
                const d = fixture(1,1)[0]
                const v = d.volumes[0]
                const inner = Object.assign({},v,{id:"mapped",key:"fs",token:"cleartext",dev:"/dev/dm-1"})
                if (mapped) Object.assign(v,{encrypted:true,unlocked:true,busy:true,
                    filesystem:false,fs:"crypto_LUKS",cleartext:inner})
                const dialog = openSettingsFor(d)
                const before = fake.operations
                choosePartitionTool("repair")
                verify(!dialog.inlineConfirmation && !dialog.typedConfirmation)
                verify(child("apply").enabled)
                compare(fake.operations,before)
                mouseClick(child("apply"))
                compare(fake.operations,before+1)
                compare(fake.last.op,"repair")
                compare(fake.last.confirm,mapped ? inner.dev : v.dev)
                compare(fake.last.key,mapped ? inner.key : v.key)
                compare(fake.last.token,mapped ? inner.token : d.token)
                finishJob({staleTarget:true})
                tryCompare(dialog,"visible",false)
            }
        }
        function test_filesystem_tools() {
            const before = fake.operations
            for (const fs of ["btrfs","ext4","ext3","ext2","xfs","vfat","ntfs","exfat"]) {
                const disk = fixture(1,1)[0]
                Object.assign(disk.volumes[0], {fs, version:fs === "vfat" ? "FAT32" : ""})
                const dialog = openSettingsFor(disk)
                verify(!dialog.tools.some(t => t.op === "check"))
                for (const op of ["repair","encrypt"]) {
                    verify(child("volumeMenu").tools.some(tool => tool.op === op && tool.enabled), fs+" "+op)
                    choosePartitionTool(op)
                    compare(dialog.op,op)
                    if (op === "encrypt") {
                        const warning = child("confirmWarning")
                        verify(warning.visible && warning.text.includes("will take a long time and cannot be cancelled."))
                        verify(!child("apply").enabled)
                    } else {
                        verify(!child("confirmYes").visible && !child("confirmNo").visible)
                        verify(!child("confirmWarning").visible && !child("confirmQuestion").visible)
                        verify(child("toolDescription").visible && child("apply").enabled)
                    }
                }
                dialog.close()
                tryCompare(dialog,"visible",false)
            }
            compare(fake.operations,before)
        }
        function test_portable_partition_settings() {
            const disk=fixture(1,1)[0]
            const v=disk.volumes[0]
            const before=fake.operations
            for (const fs of ["vfat","ntfs","exfat"]) {
                Object.assign(v,{fs,version:fs==="vfat"?"FAT32":"",partType:"ebd0a0a2-b9e5-4433-87c0-68b6b72699c7"})
                const dialog=openSettingsFor(disk)
                const picker=child("partitionTypePreset")
                compare(picker.currentValue,v.partType)
                for (let i=0;i<4;i++) {
                    mouseClick(picker)
                    tryCompare(picker.popup,"opened",true)
                    const list=picker.popup.contentItem
                    compare(list.count,picker.count)
                    verify(list.height>=120)
                    tryVerify(()=>list.itemAtIndex(0)?.height>0)
                    mouseMove(list.itemAtIndex(0),10,10)
                    tryCompare(picker,"highlightedIndex",0)
                    if (i===3) {
                        mouseClick(list.itemAtIndex(0))
                        tryCompare(picker,"currentIndex",0)
                    } else keyClick(Qt.Key_Escape)
                    tryCompare(picker.popup,"visible",false)
                }
                choosePartitionTool("encrypt")
                verify(child("encrypt").visible && !child("apply").enabled)
                dialog.close()
                tryCompare(dialog,"visible",false)
            }
            const menu=child("volumeMenu")
            for (const attrs of [{fs:"vfat",version:"FAT16"},{fs:"vfat",version:"FAT32",system:true},
                {fs:"vfat",version:"FAT32",partType:"c12a7328-f81f-11d2-ba4b-00a0c93ec93b"}]) {
                const other=fixture(1,1)[0]
                Object.assign(other.volumes[0],attrs)
                const dialog=openSettingsFor(other)
                verify(!menu.tools.some(item=>item.op==="encrypt"))
                dialog.close()
                tryCompare(dialog,"visible",false)
            }
            compare(fake.operations,before)
        }
        function test_partition_settings_guard() {
            const disk = fixture(1,1)[0]
            disk.table = "dos"
            Object.assign(disk.volumes[0],{fs:"vfat",partType:"0x0c",busy:true,mount:"/media/USB",flags:"128",flagBits:[7]})
            const dialog = openSettingsFor(disk)
            compare(dialog.op,"type")
            verify(!dialog.tools.some(t=>["encrypt","name","resize"].includes(t.op)))
            const menu = child("volumeMenu")
            verify(menu.itemAt(1).enabled && !menu.itemAt(2).enabled)
            for (const op of ["repair","type","flags"]) {
                choosePartitionTool(op)
                verify(dialog.blocked && !child("apply").visible && dialog.unavailable.includes("Unmount"))
                if (op === "type") {
                    compare(child("currentTypeName").text,"FAT32 (LBA)")
                    compare(child("currentMetadataValue").text,"0x0c")
                }
                if (op === "flags") compare(child("currentFlagNames").text,"Bootable")
            }
            choosePartitionTool("label")
            child("volumeLabel").text = "New"
            verify(!child("confirmYes").visible)
            const start = fake.operations
            fake.snapshot = JSON.parse(JSON.stringify([disk]))
            fake.snapshot[0].token = "changed"
            fake.hold = true
            app.refresh()
            mouseClick(child("apply"))
            verify(app.queuedActions.length > 0)
            fake.hold = false
            tryCompare(dialog,"visible",false)
            compare(fake.operations,start)
            fake.snapshot = null
            // A periodic scan may already have queued the stale snapshot.
            // Finish it before publishing a different fixture for the next edit.
            tryCompare(app,"pending","")
            compare(fake.packet, "")
            Object.assign(disk.volumes[0],{busy:false,mount:""})
            openSettingsFor(disk)
            choosePartitionTool("type")
            const picker = child("partitionTypePreset")
            compare(picker.currentText,"FAT32 (LBA)")
            picker.currentIndex = picker.indexOfValue("0x07")
            picker.activated(picker.currentIndex)
            mouseClick(child("confirmYes"))
            mouseClick(child("apply"))
            compare(fake.last.op,"type")
            compare(fake.last.label,"0x07")
            finishJob({staleTarget:true})
            tryCompare(dialog,"visible",false)
        }
        function test_partition_settings_stress() {
            const disk = fixture(1,1)[0]
            Object.assign(disk.volumes[0],{flags:"0",flagBits:[],partType:"0fc63daf-8483-4772-8e79-3d69d8477de4"})
            const dialog = openSettingsFor(disk)
            const before = fake.operations
            const scroll = child("dialogScroll")
            for (const [w,h] of [[app.implicitWidth,app.implicitHeight],[1200,900],[1536,960],[1920,1080],[550,420]]) {
                scene.width = w
                scene.height = h
                wait(60)
                const initial = dialog.dialogWindow.height
                for (let pass=0; pass<3; ++pass) {
                    for (const item of dialog.tools) {
                        choosePartitionTool(item.op)
                        verify(dialog.width < w && dialog.height < h)
                        compare(dialog.dialogWindow.height, initial, item.op + " at " + w + "x" + h)
                        verify(dialog.visible && child("toolTitle").visible && !child("toolTitle").truncated)
                        verify(!child("confirmation").visible)
                        if (dialog.inlineConfirmation) verify(child("confirmNo").checked)
                        if (h > 600) verify(scroll.contentHeight <= scroll.height + 1,
                            item.op + " needs " + scroll.contentHeight + " px, available " + scroll.height)
                    }
                }
            }
            verify(scroll.contentHeight > scroll.height)
            wait(180)
            mouseWheel(scroll,60,175,0,-120)
            tryVerify(()=>scroll.contentY>0)
            compare(fake.operations,before)
        }
        function test_encrypt_existing_partition() {
            scene.width = app.implicitWidth
            scene.height = app.implicitHeight
            const d = fixture(1,2)[0]
            const v = d.volumes[0]
            Object.assign(v,{fs:"btrfs",busy:true,mount:"/mnt/Projects",fstab:{dir:"/mnt/Projects"}})
            d.volumes[1].fs = "vfat"
            app.drives = [d]
            app.selectDrive(d)
            app.volumeKey = app.volumes[0].key
            const menu = child("volumeMenu")
            const action = () => menu.tools.findIndex(row => row.op === "encrypt")
            const dialog = child("operation")
            const editor = dialog.encryptionDialog
            const apply = findChild(dialog,"apply")
            const option = findChild(dialog,"encrypt")
            const control = name => findChild(editor.contentItem,name)
            tryVerify(()=>action() >= 0)
            menu.itemAt(0).click()
            tryCompare(dialog,"opened",true)
            choosePartitionTool("encrypt")
            verify(!apply.enabled && option.visible && !findChild(dialog,"zeroDrive").visible)
            verify(!findChild(dialog,"filesystem").visible)
            verify(!findChild(dialog,"confirmWarning").text.includes("removed"))
            mouseClick(option)
            tryCompare(editor,"opened",true)
            verify(control("enable").checked && control("tpm").checked)
            control("password").click()
            control("first").text = "example"
            control("second").text = "example"
            control("apply").click()
            tryCompare(editor,"visible",false)
            verify(!apply.enabled && findChild(dialog,"confirmNo").checked)
            mouseClick(findChild(dialog,"confirmYes"))
            verify(apply.enabled)
            mouseClick(apply)
            compare(fake.last.op,"encrypt")
            compare(fake.last.confirm,v.dev)
            compare(fake.last.newPassword,"example")
            compare(fake.last.key,v.key)
            verify(!fake.last.erase && !fake.last.kind)
            finishJob({staleTarget:true})
            tryCompare(dialog,"visible",false)
            compare(editor.key,"")
            Object.assign(v,{system:true,mount:"/"})
            app.drives = JSON.parse(JSON.stringify([d]))
            app.ask("encrypt","Encrypt Partition")
            tryCompare(dialog,"opened",true)
            verify(!apply.visible && !option.visible)
            verify(findChild(dialog,"conversionInfo").text.includes("a recovery environment or a Fluff Linux Live session"))
            dialog.close()
            tryCompare(dialog,"visible",false)
            for (const changes of [{fs:"iso9660"},{fs:"btrfs",encrypted:true},{fs:"ext4",encrypted:false,backing:"/luks"}]) {
                Object.assign(v,changes)
                app.drives = JSON.parse(JSON.stringify([d]))
                compare(action(),-1)
            }
        }
        function test_encrypted_partition_card() {
            scene.width = app.implicitWidth
            scene.height = app.implicitHeight
            const disk = fixture(1,2)[0]
            const part = disk.volumes[1]
            Object.assign(part,{label:"",filesystem:false,fs:"crypto_LUKS",version:"2",encrypted:true})
            app.drives = JSON.parse(JSON.stringify([disk]))
            app.selectDrive(disk)
            app.volumeKey = app.volumes[0].key
            wait(70)
            const dialog = child("operation")
            const primary = child("primaryVolumeAction")
            const indicator = () => child("partitionLock1")
            verify(!child("partitionLock0").visible)
            const lockedTitle = app.ltr(app.size(part.size)) + " Encrypted Partition"
            compare(child("partitionTitle1").text,lockedTitle)
            verify(indicator().visible && !indicator().unlocked)
            verify(!findChild(app,"factLink"))
            mouseClick(indicator())
            compare(app.vol.key,part.key)
            verify(!dialog.visible && !app.pending)
            verify(primary.visible && primary.enabled)
            compare(primary.hint,"Mount")
            compare(primary.symbol,"media-playback-start")
            const challenge = {passwordRequired:true,disk:disk.id,key:part.key,token:disk.token}
            mouseClick(primary)
            compare(fake.last.op,"mount")
            verify(!fake.last.password && !dialog.visible)
            finishJob(challenge)
            tryCompare(dialog,"opened",true)
            compare(app.vol.key,part.key)
            compare(dialog.path,part.dev)
            compare(dialog.op,"mount")
            compare(findChild(dialog,"targetTitle").text,lockedTitle)
            verify(!findChild(dialog,"targetSummary").visible)
            compare(findChild(dialog,"targetDevice").text,app.ltr(part.dev))
            verify(!dialog.inlineConfirmation && !dialog.typedConfirmation)
            const password = findChild(dialog,"currentPassword")
            const eye = findChild(password,"currentPasswordEye")
            const unlock = findChild(dialog,"apply")
            verify(password.activeFocus && unlock.visible && !unlock.enabled)
            compare(unlock.text,"Mount")
            compare(password.echoMode,TextInput.Password)
            verify(eye.x >= password.width - password.rightPadding && eye.x + eye.width <= password.width)
            password.text = "abc-שלום-123"
            mouseClick(eye)
            compare(password.displayText,password.text)
            password.select(4,8)
            compare(password.selectedText,"שלום")
            password.cursorPosition = 9
            keyClick(Qt.Key_Right)
            compare(password.cursorPosition,10)
            password.clear()
            compare(password.echoMode,TextInput.Password)
            verify(!unlock.enabled)
            password.text = "example"
            verify(unlock.enabled)
            keyClick(Qt.Key_Return)
            compare(fake.last.op,"mount")
            compare(fake.last.password,"example")
            compare(fake.last.key,part.key)
            compare(fake.last.disk,disk.id)
            part.unlocked = true
            part.busy = true
            part.cleartext = {id:"dm",key:"dm",token:"mapped",dev:"/dev/dm-0",size:part.size-16777216,
                fs:"btrfs",filesystem:true,label:"Projects",uuid:"inner-uuid",mount:""}
            Object.assign(part.cleartext,{mount:"/media/Projects",mounts:["/media/Projects"],
                fsTotal:1000,fsUsed:400,available:600,busy:true})
            fake.snapshot = [disk]
            finishJob({message:"Mounted"})
            tryCompare(primary,"symbol","media-playback-stop")
            tryCompare(dialog,"visible",false)
            compare(password.text,"")
            compare(child("driveList").count,1)
            compare(app.vol.key,part.key)
            compare(child("partitionTitle1").text,"Projects")
            verify(child("partitionSize1").text.includes("BTRFS"))
            compare(child("partitionDetail1").text,app.ltr(part.dev))
            verify(indicator().unlocked)
            compare(findChild(child("volumeFacts"),"factLink").path,"/media/Projects")
            app.ask("label","Label")
            tryCompare(dialog,"opened",true)
            compare(dialog.path,part.cleartext.dev)
            compare(dialog.d.token,"mapped")
            dialog.close()
            tryCompare(dialog,"visible",false)
            app.ask("format","Format Partition")
            tryCompare(dialog,"opened",true)
            verify(findChild(dialog,"apply").visible)
            compare(findChild(dialog,"apply").text,"Format")
            compare(dialog.path,part.dev)
            compare(dialog.d.token,disk.token)
            dialog.close()
            tryCompare(dialog,"visible",false)
            verify(child("partitionUsage").visible)
            const marker = child("partitionStatus1")
            verify(marker.visible && marker.mapToItem(indicator(),marker.width,0).x <= 0)
            mouseClick(indicator())
            verify(!app.pending && !dialog.visible)
            mouseClick(primary)
            compare(fake.last.op,"unmount")
            compare(fake.last.disk,disk.id)
            compare(fake.last.key,part.key)
            compare(fake.last.token,disk.token)
            compare(fake.last.mappingId,"dm")
            compare(fake.last.mappingToken,"mapped")
            delete part.cleartext
            part.unlocked = false
            part.busy = false
            finishJob({ok:true})
            tryVerify(()=>!app.pending && primary.visible && !indicator().unlocked)
            verify(!findChild(app,"factLink"))
            compare(app.vol.key,part.key)
            compare(primary.hint,"Mount")
            mouseClick(primary)
            verify(!fake.last.password)
            finishJob(challenge)
            tryCompare(dialog,"opened",true)
            compare(password.text,"")
            dialog.close()
            tryCompare(dialog,"visible",false)
            verify(!child("partitionUsage").visible)
            compare(child("partitionTitle1").text,lockedTitle)
            app.drives = fixture(1,1)
            part.system = true
            app.drives = [disk]
            tryVerify(()=>!primary.enabled)
        }
        function test_incorrect_mount_password() {
            scene.width = app.implicitWidth
            scene.height = app.implicitHeight
            const banner = child("statusBanner")
            const part = {dev:"/dev/sda1",size:15669919744,fs:"crypto_LUKS",version:"2",label:""}
            for (const name of ["", "פרויקטים <USB>"]) {
                part.name = name
                if (name) part.dev = "/dev/mapper/very-long-encrypted-partition-path"
                simulate("mount")
                app.selectDrive(app.drives[1])
                finishJob({incorrectPassphrase:true,drive:{vendor:"SanDisk",model:"Cruzer Blade"},partition:part})
                tryVerify(() => banner.visible && banner.height > 0)
                const lines = banner.text.split("<br>")
                compare(lines.length,4)
                compare(lines[0],"Unable to mount encrypted partition.")
                compare(lines[1],"\u2068SanDisk Cruzer Blade\u2069")
                verify(lines[2].includes(app.ltr(part.dev)))
                verify(lines[2].includes(app.size(part.size)) && lines[2].includes("LUKS2"))
                if (name) verify(lines[2].includes("פרויקטים &lt;USB&gt;"))
                compare(lines[3],"Incorrect password or recovery key.")
                verify(!banner.text.includes("org.freedesktop"))
                tryVerify(() => banner.mapToItem(scene,0,banner.height).y <= scene.height)
                banner.visible = false
            }
        }
        function test_mount_prompt_follows_original_target() {
            const disk = fixture(1,2)[0]
            Object.assign(disk.volumes[0],{encrypted:true,filesystem:false,fs:"crypto_LUKS"})
            app.drives = [disk]
            app.selectDrive(disk)
            app.volumeKey = app.volumes[0].key
            const part = app.vol
            app.ask("mount","Mount")
            app.volumeKey = disk.volumes[1].key
            finishJob({passwordRequired:true,disk:disk.id,key:part.key,token:disk.token})
            verify(!child("operation").visible)
        }
        function test_unmount_dialog() {
            scene.width = app.implicitWidth
            scene.height = app.implicitHeight
            const disk = fixture(1,2)[0]
            const v = disk.volumes[0]
            Object.assign(v,{busy:true,mount:"/mnt/Work גיבוי (2027)/" + "long-folder/".repeat(8)})
            app.drives = [disk]
            app.selectDrive(disk)
            app.selectVolume(v.key)
            const dialog = child("operation")
            const stop = child("primaryVolumeAction")
            const action = child("apply")
            const start = fake.operations
            mouseClick(stop)
            tryCompare(dialog,"opened",true)
            compare(dialog.title,"Unmount Partition")
            compare(child("targetTitle").text,v.label)
            compare(child("targetDevice").text,app.ltr(v.dev))
            const path = child("unmountPath")
            compare(path.text,app.ltr(v.mount))
            verify(path.visible && path.lineCount > 1 && path.contentWidth <= path.width + 1)
            verify(!child("confirmYes").visible && !child("confirmation").visible)
            compare(action.text,"Unmount")
            compare(action.icon.name,"media-playback-stop")
            mouseClick(child("cancelOperation"))
            tryCompare(dialog,"visible",false)
            compare(fake.operations,start)
            mouseClick(stop)
            tryCompare(dialog,"opened",true)
            mouseClick(action)
            compare(fake.last.op,"unmount")
            compare(fake.last.key,v.key)
            verify(!fake.last.whole)
            finishJob({unmountBusy:true})
            tryCompare(dialog,"visible",false)
            verify(child("statusBanner").text.includes("in use"))
            child("statusBanner").visible = false
            mouseClick(stop)
            tryCompare(dialog,"opened",true)
            fake.snapshot = JSON.parse(JSON.stringify([disk]))
            fake.snapshot[0].token = "changed"
            app.refresh()
            tryCompare(dialog,"visible",false)
            compare(fake.operations,start+1)
        }
        function test_mount_without_prompt() {
            app.volumeKey = app.volumes[1].key
            const selected = app.vol
            const button = child("primaryVolumeAction")
            mouseClick(button)
            compare(app.pending,"mount")
            compare(fake.last.key,selected.key)
            compare(fake.last.disk,app.disk.id)
            compare(fake.last.token,app.disk.token)
            verify(!fake.last.whole && !child("operation").visible)
            verify(!button.enabled)
            finishJob({mountCancelled:true})
            verify(!child("statusBanner").visible && !child("operation").visible)
            mouseClick(button)
            compare(app.pending,"mount")
            finishJob({mountDenied:true})
            verify(!child("operation").visible)
            verify(child("statusBanner").text.includes("permission"))
            compare(child("statusBanner").actions.length,0)
            child("statusBanner").visible = false
            mouseClick(button)
            compare(app.pending,"mount")
            const devices = fixture(3,3)
            devices[0].volumes[1].mount = "/mounted"
            fake.snapshot = devices
            finishJob({message:"Mounted at /mounted"})
            tryCompare(button,"symbol","media-playback-stop")
            verify(!child("operation").visible)
            child("statusBanner").visible = false
        }
        function test_volume_action_icon() {
            const button = child("primaryVolumeAction")
            const dark = button.palette.window.hslLightness < 0.5
            for (const mounted of [false, true]) {
                const devices = fixture(1, 1)
                if (mounted) devices[0].volumes[0].mount = "/mounted"
                app.drives = devices
                compare(button.symbol, mounted ? "media-playback-stop" : "media-playback-start")
                button.forceActiveFocus(Qt.TabFocusReason)
                wait(60)
                // QtTest samples the window in physical pixels.
                const center = button.mapToItem(scene, button.width / 2, button.height / 2)
                const scale = scene.Screen.devicePixelRatio
                tryVerify(() => {
                    const icon = grabImage(scene).pixel(Math.floor(center.x * scale), Math.floor(center.y * scale))
                    return dark ? icon.toString() === "#ffffff" : icon.hslLightness < 0.5
                })
            }
        }
        function test_attach_image_menu_and_shortcut() {
            verify(!findChild(app, "attachImageButton"))
            const menu = child("imageMenu")
            const button = child("imageMenuButton")
            mouseClick(button)
            tryCompare(menu, "opened", true)
            verify(menu.y >= button.height)
            compare(menu.count, 2)
            const attach = menu.itemAt(1)
            compare(attach.text, "Attach Disk Image...")
            mouseClick(attach)
            const form = child("operation")
            tryCompare(form, "visible", true)
            compare(form.op, "attach")
            form.close()
            tryCompare(form, "visible", false)
            keyClick(Qt.Key_O, Qt.ControlModifier)
            tryCompare(form, "visible", true)
            compare(form.op, "attach")
        }
        function test_live_system_images() {
            const disk = fixture(1,3)[0]
            Object.assign(disk, {system:true,busy:true,model:"System SSD"})
            Object.assign(disk.volumes[0],{fs:"vfat",mount:"/boot",busy:true,system:true})
            Object.assign(disk.volumes[1],{fs:"btrfs",mount:"/",busy:true,system:true})
            app.drives = [disk]
            app.selectDrive(disk)
            for (const whole of [true,false]) {
                app.selectVolume(disk.volumes[1].key)
                const menu = child(whole ? "driveMenu" : "volumeMenu")
                const entry = op => menu.itemAt(menu.items.findIndex(row => row[0] === op))
                verify(entry("backup").enabled && !entry("restore").enabled)
                entry("backup").click()
                const dialog = child("operation")
                tryCompare(dialog,"opened",true)
                verify(child("liveImageNote").visible && child("liveImageNote").text.includes("a recovery environment or a Fluff Linux Live session"))
                child("imagePath").text = "/media/other/Backup"
                const button = child("apply")
                verify(button.enabled)
                button.click()
                compare(fake.last.op,"backup")
                compare(fake.last.whole,whole)
                compare(fake.last.file,"/media/other/Backup.img.xz")
                if (!whole) compare(fake.last.key,disk.volumes[1].key)
                finishJob({progress:0.5,checkingImage:true})
                verify(app.checkingImage)
                finishJob({ok:true,sourceChanged:true})
                verify(child("statusBanner").text.includes("source changed"))
                child("statusBanner").visible = false
                tryCompare(dialog,"visible",false)
            }
        }
        function test_image_dialogs() {
            scene.width = app.implicitWidth
            scene.height = app.implicitHeight
            const dialog = child("operation")
            const apply = child("apply")
            const field = child("imagePath")
            const yes = child("confirmYes")
            const no = child("confirmNo")
            for (const whole of [true,false]) {
                if (!whole) {
                    // Applying the whole disk invalidates the old partition selection.
                    compare(app.volumeKey, "")
                    mouseClick(child("tile0"))
                    compare(app.volumeKey,app.volumes[0].key)
                }
                const menu = child(whole ? "driveMenu" : "volumeMenu")
                for (const writing of [false,true]) {
                    const op = writing ? "restore" : "backup"
                    const verb = writing ? "Apply" : "Create"
                    const title = verb + (whole ? " Disk Image" : " Partition Image")
                    const item = menu.itemAt(menu.items.findIndex(row => row[0] === op))
                    compare(item.text,title + "...")
                    verify(item.enabled)
                    item.click()
                    tryCompare(dialog,"opened",true)
                    compare(dialog.title,title)
                    compare(dialog.whole,whole)
                    verify(!dialog.settingsMode && !child("partitionTabs").visible)
                    compare(child("imageChooser").title,(writing ? "Open" : "Save") + (whole ? " Disk Image" : " Partition Image"))
                    const chooser = child("imageChooser")
                    if (!writing) {
                        compare(chooser.nameFilters.length, 1)
                        compare(chooser.nameFilters[0], whole ? "Compressed disk image (*.img.xz)"
                                                              : "Compressed partition image (*.img.xz)")
                        compare(chooser.defaultSuffix, "img.xz")
                        for (const name of ["test", "test.img", "test.img.xz", "test.img.img.xz", "test.img.xz.img.xz"]) {
                            chooser.selectedFile = "file:///tmp/" + name
                            chooser.accepted()
                            compare(field.text, "/tmp/test.img.xz")
                        }
                        field.clear()
                    }
                    verify(child("operationIcon").visible && child("targetTitle").visible)
                    const target = whole ? app.disk : app.vol
                    compare(child("targetDevice").text,app.ltr(target.dev))
                    compare(child("targetTitle").text,whole ? app.title(target) : app.partitionTitle(target))
                    verify(!child("confirmation").visible && !apply.enabled)
                    compare(yes.visible,writing)
                    if (writing) {
                        verify(!yes.enabled && !no.enabled)
                        compare(field.placeholderText, whole ? "Choose an image to apply to the drive"
                                                             : "Choose an image to apply to the partition")
                    }
                    verify(!child("imageSize").visible && !child("imageIssue").visible)
                    compare(apply.text,verb)
                    compare(field.text,"")
                    field.text = "/home/test/תיקייה (Fluff Linux)/Projects.img"
                    field.selectAll()
                    compare(field.selectedText,field.text)
                    field.deselect()
                    if (writing) {
                        verify(no.checked && !apply.enabled && !yes.enabled && !no.enabled)
                        if (whole) compare(child("confirmWarning").text,
                            "Applying this image will overwrite all existing data on this drive.")
                        tryCompare(yes,"enabled",true)
                        verify(no.enabled && !apply.enabled)
                        mouseClick(yes)
                        tryCompare(apply,"enabled",true)
                        verify(!child("imageSize").visible && !child("imageIssue").visible)
                        fake.imageInspected(dialog.imageRequest, JSON.stringify({bytes:target.size+512,identity:"fixture"}))
                        verify(!yes.enabled && !no.enabled && !apply.enabled && child("imageIssue").visible)
                        compare(dialog.imageIssue, "This image is " + app.ltr(app.size(512))
                                + (whole ? " too large for this drive." : " too large for this partition."))
                        field.text = "/tmp/Second.img"
                        verify(no.checked && !apply.enabled && !yes.enabled && !no.enabled)
                        tryCompare(yes,"enabled",true)
                        verify(no.enabled && !apply.enabled)
                        mouseClick(yes)
                    } else {
                        compare(dialog.backupPath("/tmp/Test"),"/tmp/Test.img.xz")
                        compare(dialog.backupPath("/tmp/Test.img.xz"),"/tmp/Test.img.xz")
                        compare(dialog.backupPath("/tmp/Test.XZ"),"/tmp/Test.XZ")
                    }
                    tryCompare(apply,"enabled",true)
                    const scroll = child("dialogScroll")
                    verify(scroll.contentHeight <= scroll.height + 1)
                    mouseClick(apply)
                    compare(fake.last.op,op)
                    compare(fake.last.whole,whole)
                    compare(fake.last.file,writing ? field.text : "/home/test/תיקייה (Fluff Linux)/Projects.img.xz")
                    compare(fake.last.confirm,writing ? target.dev : "")
                    if (writing) compare(fake.last.imageIdentity,"fixture")
                    if (!whole) {
                        compare(fake.last.key,target.key)
                        compare(fake.last.disk,app.disk.id)
                    }
                    finishJob({ok:true})
                    child("statusBanner").visible = false
                    tryCompare(dialog,"visible",false)
                }
            }
        }
        function test_partition_image_target() {
            const dialog = child("operation")
            const menu = child("volumeMenu")
            const disk = fixture(1,2)[0]
            disk.volumes[0].ro = true
            app.drives = [disk]
            app.selectDrive(disk)
            app.selectVolume(disk.volumes[0].key)
            verify(menu.itemAt(1).enabled && !menu.itemAt(2).enabled)
            app.selectVolume(disk.volumes[1].key)
            compare(menu.items.slice(-3).map(item=>item[0]),["backup","restore","format"])
            menu.itemAt(2).click()
            tryCompare(dialog,"opened",true)
            compare(dialog.v.key,disk.volumes[1].key)
            child("imagePath").text = "/tmp/old.img"
            const request = dialog.imageRequest
            fake.snapshot = JSON.parse(JSON.stringify([disk]))
            fake.snapshot[0].token = "replaced"
            app.refresh()
            tryCompare(dialog,"visible",false)
            app.selectVolume(app.volumes[0].key)
            menu.itemAt(1).click()
            tryCompare(dialog,"opened",true)
            fake.imageInspected(request,JSON.stringify({bytes:4096,identity:"old"}))
            verify(!dialog.imageInfo && !child("apply").enabled)
            compare(dialog.v.key,disk.volumes[0].key)
        }
        function test_apply_during_refresh() {
            const form = child("operation")
            const apply = child("apply")
            const path = "/tmp/תמונות (Linux)/flufflinux.iso"
            const start = fake.operations
            function prepare() {
                app.ask("restore","Apply Disk Image",true)
                tryCompare(form,"opened",true)
                child("imagePath").text = path
                tryCompare(child("confirmYes"),"enabled",true)
                mouseClick(child("confirmYes"))
                verify(apply.enabled)
            }
            function scan(token) {
                fake.hold = true
                fake.snapshot = fixture(3,3)
                fake.snapshot[0].token = token
                app.refresh()
                compare(app.pending,"scan")
                verify(apply.enabled, "Inventory refresh disabled Apply")
            }
            function finishScan() {
                fake.snapshot = null
                fake.hold = false
                tryVerify(() => app.pending !== "scan")
            }
            prepare()
            scan("at-scan")
            finishScan()
            verify(apply.enabled && child("confirmYes").checked)
            scan("at-scan")
            mouseClick(apply)
            fake.packet = JSON.stringify({jobId:fake.last.jobId,error:"Inventory unavailable"})
            finishScan()
            verify(form.opened && apply.enabled)
            compare(fake.operations,start)
            child("statusBanner").visible = false
            scan("at-scan")
            mouseClick(apply)
            verify(!apply.enabled)
            mouseClick(child("cancelOperation"))
            finishScan()
            tryCompare(form,"visible",false)
            compare(fake.operations,start)

            prepare()
            scan("replacement")
            mouseClick(apply)
            finishScan()
            tryCompare(form,"visible",false)
            compare(fake.operations,start)

            prepare()
            scan("replacement")
            mouseClick(apply)
            mouseClick(apply)
            compare(fake.operations,start)
            finishScan()
            compare(fake.operations,start + 1)
            compare(fake.last.op,"restore")
            compare(fake.last.token,"replacement")
            compare(fake.last.file,path)
            compare(fake.last.imageIdentity,"fixture")
            finishJob({ok:true})
            child("statusBanner").visible = false
        }
        function test_xz_images() {
            const form = child("operation")
            const field = child("imagePath")
            const apply = child("apply")
            app.ask("restore","Apply Disk Image",true)
            tryCompare(form,"opened",true)
            field.text = "/tmp/תמונות (Linux)/test.img.xz"
            tryVerify(() => !!form.imageInfo)
            verify(!child("imageSize").visible && !child("imageIssue").visible)
            mouseClick(child("confirmYes"))
            verify(apply.enabled)
            fake.imageInspected(form.imageRequest - 1, JSON.stringify({error:"stale"}))
            verify(apply.enabled)
            for (const bytes of [512, app.disk.size / 2, app.disk.size - 512, app.disk.size]) {
                fake.imageInspected(form.imageRequest,JSON.stringify({bytes:bytes,compressed:true,identity:"fixture"}))
                verify(apply.enabled && !child("imageSize").visible && !child("imageIssue").visible)
            }
            for (const bad of [{bytes:app.disk.size+512}, {bytes:513}, {bytes:0}, {error:"Invalid XZ"}]) {
                fake.imageInspected(form.imageRequest,JSON.stringify(Object.assign({identity:"fixture"},bad)))
                verify(!apply.enabled && !!form.imageIssue)
                verify(!child("confirmYes").enabled && !child("confirmNo").enabled)
                verify(!child("imageSize").visible && child("imageIssue").visible)
                if (bad.bytes > app.disk.size) verify(form.imageIssue.includes("too large for this drive"))
            }
            field.clear()
            verify(!child("confirmYes").enabled && !child("confirmNo").enabled && !apply.enabled)
            form.close()
            tryCompare(form,"visible",false)
            simulate("restore")
            finishJob({progress:0.5,checkingImage:true})
            verify(app.checkingImage)
            finishJob({progress:0})
            verify(!app.checkingImage)
            finishJob({ok:true})
            child("statusBanner").visible = false
        }
        function test_read_error_warning() {
            const dialog = child("imageRecovery")
            const before = fake.discarded
            for (const button of ["keepImage","discardImage"]) {
                simulate("backup")
                finishJob({progress:0.4,unreadableSectors:16})
                compare(app.unreadableSectors,16)
                finishJob({ok:true,imagePath:"/tmp/תמונות/test.img",unreadableSectors:16,unreadableBytes:8192,imageBytes:8388608})
                tryCompare(dialog,"opened",true)
                verify(child("recoverySummary").text.includes("16"))
                mouseClick(child(button))
                tryCompare(dialog,"visible",false)
                compare(fake.discarded,before+(button==="keepImage"?0:1))
            }
        }
        function test_backup_filename() {
            const form = child("operation")
            const date = new Date(2027, 0, 9, 0, 5)
            const disk = fixture(1,1)[0]
            Object.assign(disk, {vendor:"SanDisk", model:"Cruzer Blade"})
            Object.assign(disk.volumes[0], {label:" גיבוי (Work) #1 ", name:"Basic data partition"})
            app.drives = [disk]
            app.selectDrive(disk)
            app.selectVolume(disk.volumes[0].key)
            app.ask("backup","Create Disk Image",true)
            tryCompare(form,"opened",true)
            compare(form.backupFilename(date),"SanDisk Cruzer Blade - 2027-01-09.img.xz")
            form.close()
            tryCompare(form,"visible",false)
            app.ask("backup","Create Partition Image",false)
            tryCompare(form,"opened",true)
            compare(form.backupFilename(date),"גיבוי (Work) #1 - 2027-01-09.img.xz")
            const picker = child("imageChooser")
            picker.selectedFile = form.backupUrl("/tmp/תיקייה #1/")
            picker.accepted()
            const field = child("imagePath")
            const expected = "/tmp/תיקייה #1/גיבוי (Work) #1 - " + Qt.formatDate(new Date(),"yyyy-MM-dd") + ".img.xz"
            compare(field.text,expected)
            field.select(0,expected.length)
            compare(field.selectedText,expected)
            field.cursorPosition = expected.lastIndexOf("/") + 1
            compare(field.cursorPosition,expected.lastIndexOf("/") + 1)
            picker.selectedFile = form.backupUrl("/tmp/Custom #2.img.xz")
            picker.accepted()
            compare(field.text,"/tmp/Custom #2.img.xz")
            verify(decodeURIComponent(form.backupUrl("Custom #3")).endsWith("/Custom #3.img.xz"))
            form.v = {label:"  ", name:"Basic data partition", dev:"/dev/sda1"}
            compare(form.backupFilename(date),"2027-01-09.img.xz")
            form.v = {cleartext:{label:"Home/Work"}}
            compare(form.backupFilename(date),"Home-Work - 2027-01-09.img.xz")
        }
        function test_image_controls() {
            app.drives = []
            const form = child("operation")
            const path = child("imagePath")
            const apply = child("apply")
            app.ask("newImage", "New Disk Image")
            tryCompare(form, "opened", true)
            const slider = child("partitionSlider")
            const units = child("partitionUnit")
            const size = child("partitionMiB")
            verify(slider.visible && !apply.enabled && !child("volumeLabel").visible)
            verify(!slider.enabled && !size.enabled && !units.enabled)
            verify(!child("targetDevice").visible)
            path.text = "relative.img"
            verify(!apply.enabled && !slider.enabled)
            path.text = "/tmp/"
            verify(!apply.enabled && !slider.enabled)
            path.text = "/tmp/בדיקה (Fluff Linux)"
            path.select(5,10)
            compare(path.selectedText, "בדיקה")
            path.deselect()
            tryVerify(() => apply.enabled)
            compare(fake.inspectedPath, path.text + ".img")
            compare(slider.to, 8192)
            compare(units.currentText, "GiB")
            compare(size.mib, 1024)
            verify(size.enabled && units.enabled && slider.enabled)
            slider.forceActiveFocus()
            for (let i = 0; i <= 20; ++i) {
                const tick = slider.mirrored ? 20 - i : i
                // Click the outer edges for the endpoints. At fractional
                // scales the handle centre can be between two device pixels.
                const x = tick === 0 ? 1 : tick === 20 ? slider.width - 1
                    : slider.leftPadding + slider.handle.width / 2
                        + (slider.availableWidth - slider.handle.width) * tick / 20
                mouseClick(slider, x, slider.height/2)
                if (i === 0) compare(size.mib, 1)
                verify(Math.abs(size.mib - (1 + i * 8191 / 20)) < 90)
                verify(apply.enabled)
            }
            compare(size.mib, 8192)
            size.text = size.sizeText(8193)
            verify(!apply.enabled)
            size.text = "0"
            verify(!apply.enabled)
            units.currentIndex = 1
            size.text = size.sizeText(1536)
            compare(size.mib, 1536)
            verify(apply.enabled)
            form.perform()
            compare(fake.last.mib, 1536)
            compare(fake.last.file, "/tmp/בדיקה (Fluff Linux).img")
            verify(!fake.last.disk)
            finishJob({ok:true})
            tryCompare(form, "visible", false)
            for (const ro of [true, false]) {
                app.ask("attach", "Attach Disk Image")
                tryCompare(form, "opened", true)
                verify(!slider.visible && !apply.enabled)
                const box = child("attachReadOnly")
                verify(box.visible && box.checked)
                if (!ro) mouseClick(box)
                path.text = "/tmp/backup.img.xz"
                tryVerify(() => apply.enabled)
                verify(!box.enabled && box.checked)
                const stale = form.imageRequest
                path.text = "/tmp/תמונה (Fluff Linux).iso"
                fake.imageInspected(stale, JSON.stringify({identity:"old", bytes:512}))
                verify(!apply.enabled)
                tryVerify(() => apply.enabled)
                verify(box.enabled)
                compare(box.checked, ro)
                compare(child("targetTitle").text, app.ltr("תמונה (Fluff Linux).iso"))
                form.perform()
                compare(fake.last.imageIdentity, "fixture")
                compare(fake.last.readOnly, ro)
                verify(!fake.last.disk)
                finishJob({ok:true})
                tryCompare(form, "visible", false)
            }
        }
        function test_attached_archive() {
            const form = child("operation")
            app.ask("attach", "Attach Disk Image")
            tryCompare(form, "opened", true)
            const path = child("imagePath")
            mouseClick(child("attachReadOnly"))
            path.text = "/tmp/תמונה (USB).img.xz"
            tryVerify(() => child("apply").enabled)
            form.perform()
            verify(fake.last.readOnly)
            compare(fake.last.file, "/tmp/תמונה (USB).img.xz")
            finishJob({progress:0.45})
            verify(child("cancelJob").visible)
            finishJob({attachCancelled:true})
            tryVerify(() => !app.pending)
            const disk = Object.assign(fixture(1,1)[0],{file:"/tmp/#102 (deleted)",archive:"/tmp/תמונה (USB).img.xz"})
            compare(app.driveModel(disk),"תמונה (USB).img.xz")
        }
        function test_image_destination_changes() {
            const form = child("operation")
            app.ask("newImage", "New Disk Image")
            tryCompare(form, "opened", true)
            const slider = child("partitionSlider")
            const size = child("partitionMiB")
            const path = child("imagePath")
            const apply = child("apply")
            const units = child("partitionUnit")
            let stale = form.imageRequest
            for (const available of [1100000, 321, 1, 0, -1, 1024, 2048]) {
                fake.availableMiB = available
                path.text = "/tmp/image-" + available + ".img"
                fake.imageInspected(stale, JSON.stringify({availableMiB:9000}))
                verify(!size.enabled && !slider.enabled && !apply.enabled)
                tryVerify(() => !!form.imageInfo)
                compare(slider.enabled, available > 1)
                compare(size.enabled, available > 0)
                compare(apply.enabled, available > 0)
                compare(units.count, available >= 1048576 ? 3 : available >= 1024 ? 2 : 1)
                if (available > 0) {
                    compare(slider.to, available)
                    verify(size.mib > 0 && size.mib <= available)
                    compare(form.imageIssue, "")
                } else verify(!!form.imageIssue)
                stale = form.imageRequest
            }
            size.showMiB(1500)
            fake.availableMiB = 1480
            tryCompare(slider, "to", 1480, 6000)
            compare(size.mib, 1500)
            verify(!apply.enabled)
            size.showMiB(1480)
            verify(apply.enabled)
            path.clear()
            verify(!slider.enabled && !size.enabled && !units.enabled && !apply.enabled)
            form.close()
        }
        function test_disk_image_picker() {
            const form = child("operation")
            const picker = child("imageChooser")
            verify(!(picker.options & Dialogs.FileDialog.DontUseNativeDialog))
            const path = child("imagePath")
            const filename = "בדיקה (Fluff Linux) #1.img"
            const existing = Qt.resolvedUrl("tst_workspace.qml").toString()
            for (const op of ["attach", "newImage", "restore", "backup"]) {
                app.ask(op, "Disk Image")
                tryCompare(form, "opened", true)
                verify(child("browseImage").visible)
                compare(picker.parentWindow, form.dialogWindow)
                const save = op === "newImage" || op === "backup"
                compare(picker.fileMode, save ? Dialogs.FileDialog.SaveFile : Dialogs.FileDialog.OpenFile)
                compare(picker.defaultSuffix, op === "backup" ? "img.xz" : save ? "img" : "")
                if (op === "newImage") {
                    compare(picker.nameFilters[0], "Disk image (*.img)")
                    verify(form.backupFilename(new Date()).endsWith(".img"))
                    for (const name of ["test", "test.img", "test.img.xz", "test.XZ", "test.img.xz.img"])
                        compare(form.backupPath("/tmp/" + name), "/tmp/test.img")
                }
                if (op === "attach") verify(picker.nameFilters[0].includes("*.xz"))
                picker.selectedFile = save ? "file:///tmp/" + encodeURIComponent(filename) : existing
                picker.accepted()
                compare(path.text, save ? "/tmp/" + filename + (op === "backup" ? ".xz" : "") : decodeURIComponent(existing.slice(7)))
                form.close()
                tryCompare(form, "visible", false)
            }
        }
        function test_about() {
            const original=Qt.application.version
            const organization=Qt.application.organization
            Qt.application.version="2027.1-3"
            Qt.application.organization="FluffNet LLC"
            app.drives = []
            scene.width = app.implicitWidth; scene.height = app.implicitHeight
            wait(80)
            const button = child("aboutButton")
            verify(button.mapToItem(app, 0, button.height / 2).y < 60)
            mouseClick(button)
            let dialog=child("aboutDialog")
            tryCompare(dialog,"opened",true)
            compare(findChild(dialog,"aboutAppName").text, "Drives")
            verify(findChild(dialog,"releaseVersion").text.includes("2027.1-3"))
            const copyright = findChild(dialog,"aboutCopyright")
            compare(copyright.text, "Copyright © 2027 " + app.ltr("FluffNet LLC"))
            verify(!copyright.truncated && dialog.height <= scene.height)
            const github = findChild(dialog,"githubPageButton")
            verify(github.visible && github.enabled && github.width >= github.implicitWidth)
            compare(github.text,"GitHub Page")
            compare(github.icon.name,"internet-web-browser")
            mouseClick(findChild(dialog,"aboutOk"))
            tryCompare(dialog,"visible",false)
            Qt.application.version=original
            Qt.application.organization=organization
        }
        function test_drive_job_switching() {
            const panel = child("jobPanel")
            const details = child("details")
            const fullHeight = details.height
            const spinner = child("driveSpinner1")
            mouseClick(child("drive1"))
            verify(app.submit({op:"restore",disk:"d1",whole:true}, "Apply Disk Image"))
            finishJob({progress:0.14,bytesPerSecond:13500000,secondsLeft:180})
            tryVerify(() => panel.visible && details.height < fullHeight)
            verify(spinner.visible && !!spinner.item && !child("driveSpinner0").active)
            compare(spinner.item.stroke, Qt.color(app.surface.hslLightness < 0.5 ? "white" : "black"))
            for (let step = 2; step <= 5; ++step) {
                mouseClick(child("drive0"))
                tryVerify(() => !panel.visible && details.height === fullHeight)
                finishJob({progress:step/10})
                verify(!panel.visible && spinner.visible && !child("driveSpinner0").active)
                mouseClick(child("drive1"))
                tryVerify(() => panel.visible && details.height < fullHeight)
                compare(child("jobProgress").value,step/10)
            }
            mouseClick(child("cancelJob"))
            verify(!child("cancelJob").enabled && spinner.visible)
            finishJob({applyCancelled:true,whole:true})
            verify(!panel.visible && !spinner.active)
            compare(child("statusBanner").text,"Apply disk image was cancelled")
            child("statusBanner").visible = false
        }
        function test_apply_layout_preview() {
            const map = child("volumeMap")
            const before = app.drives[0]
            const parts = [{key:"image-0",label:"Fluff Linux Server",size:1024**3,fs:"iso9660"},
                           {key:"image-1",label:"ARCHISO_EFI",size:24*1024**2,fs:"vfat",version:"FAT16"},
                           {key:"gap",free:true,size:2*1024**3-24*1024**2}]
            verify(app.submit({op:"restore",disk:before.id,whole:true},"Apply Disk Image"))
            verify(!map.visible && child("previewLoading").visible)
            finishJob({progress:0.4,checkingImage:true})
            app.selectDrive(app.drives[1])
            finishJob({imagePreview:parts})
            compare(app.jobFor(before).progress,0.4)
            verify(app.jobFor(before).checkingImage && !child("driveView").applying)
            compare(child("partitionTitle0").text,"Data 0")
            app.selectDrive(before)
            tryCompare(child("partitionTitle0"),"text","Fluff Linux Server")
            compare(child("driveOverview").text,"Drive overview:")
            verify(map.opacity < 1)
            verify(map.visible && !child("previewLoading").visible)
            verify(!child("tile0").enabled && !child("partitionDetail0").visible)
            verify(!child("volumeFacts").visible && !child("partitionActions").visible)
            compare(child("partitionTitle2").text,"Free space")
            compare(app.disk.volumes[0].label,"Data 0")
            finishJob({applyCancelled:true,whole:true})
            tryCompare(child("partitionTitle0"),"text","Data 0")
            verify(child("tile0").enabled && !app.imagePreview)
            child("statusBanner").visible = false
            verify(app.submit({op:"restore",disk:before.id,whole:true},"Apply Disk Image"))
            finishJob({imagePreview:null})
            verify(map.visible && !child("previewLoading").visible && !child("tile0").enabled)
            finishJob({ok:true})
            child("statusBanner").visible = false
            verify(app.submit({op:"restore",disk:before.id,whole:false},"Apply Partition Image"))
            verify(!child("driveView").applying)
            finishJob({ok:true})
            child("statusBanner").visible = false
        }
        function test_encryption_progress() {
            scene.width = app.implicitWidth
            scene.height = app.implicitHeight
            verify(app.submit({op:"encrypt",disk:app.disk.id}, "Encrypt Partition"))
            verify(child("jobTrack").visible && !child("jobPercent").visible)
            verify(!child("cancelJob").visible)
            finishJob({progress:0.25,bytesPerSecond:5*1024**2,secondsLeft:2270})
            compare(child("jobProgress").value,0.25)
            compare(child("jobPercent").text,app.ltr("25%"))
            compare(child("jobRate").text,app.ltr(app.size(5*1024**2)+"/s"))
            compare(child("jobTimeLeft").text,app.ltr("37")+" min "+app.ltr("50")+" s left")
            for (const name of ["jobPercent","jobRate","jobTimeLeft"]) {
                const label=child(name)
                tryVerify(()=>label.visible && !label.truncated && label.width>0)
            }
            tryCompare(child("jobWait"),"visible",true,5500)
            verify(!child("jobTimeLeft").visible)
            finishJob({progress:0.35,bytesPerSecond:4000000,secondsLeft:2410})
            verify(!child("jobWait").visible && child("jobTimeLeft").visible)
            finishJob({progress:1})
            compare(child("jobLabel").text,"Finishing encryption...")
            verify(!child("jobRate").visible && !child("jobTimeLeft").visible && !child("cancelJob").visible)
            finishJob({ok:true})
            child("statusBanner").visible=false
        }
        function test_apply_progress() {
            scene.width = app.implicitWidth
            scene.height = app.implicitHeight
            const cancel = child("cancelJob")
            verify(app.submit({op:"restore"}, "Apply Disk Image"))
            finishJob({progress:0.6,checkingImage:true,bytesPerSecond:50000000,secondsLeft:3})
            compare(child("jobLabel").text,"Verifying XZ image...")
            finishJob({progress:0})
            verify(!child("jobRate").visible && !child("jobTimeLeft").visible)
            finishJob({progress:0.86,bytesPerSecond:14000000,secondsLeft:34})
            compare(child("jobPercent").text,app.ltr("86%"))
            tryCompare(child("jobWait"),"visible",true,5500)
            verify(!child("jobRate").visible && !child("jobTimeLeft").visible)
            finishJob({progress:0.87,bytesPerSecond:13000000,secondsLeft:33})
            verify(!child("jobWait").visible && child("jobRate").visible)
            mouseClick(cancel)
            verify(!cancel.enabled && child("jobWait").text.includes("current write"))
            finishJob({progress:0.88,bytesPerSecond:13000000,secondsLeft:32})
            verify(!cancel.enabled && !child("jobRate").visible)
            finishJob({applyCancelled:true,whole:false})
            compare(child("statusBanner").text,"Apply partition image was cancelled")
            child("statusBanner").visible = false
            verify(app.submit({op:"restore"}, "Apply Disk Image"))
            verify(cancel.enabled)
            finishJob({progress:1,finishingImage:true})
            verify(!cancel.visible && child("jobLabel").text === "Finishing...")
            finishJob({ok:true})
            child("statusBanner").visible = false
        }
        function test_indeterminate_glide() {
            const track = child("jobTrack")
            const segment = child("jobSegment")
            verify(app.submit({op:"backup",disk:app.disk.id}, "Create Disk Image"))
            tryVerify(() => track.visible && track.width > 0)
            compare(segment.width, Math.round(track.width * 0.22))
            compare(segment.color, scene.kdeAccent)
            tryVerify(() => track.phase > 0.9, 2500)
            verify(app.rtl ? segment.x < track.width * 0.1 : segment.x > track.width * 0.6)
            tryVerify(() => track.phase < 0.1, 2500)
            finishJob({progress:0.25})
            verify(!track.visible && child("jobProgress").visible)
            compare(child("jobProgress").mirrored, app.rtl)
            compare(child("jobProgress").value,0.25)
            wait(80)
            const bar = child("jobProgress")
            verify(bar.height >= 9 && bar.width > 0)
            const frame = grabImage(scene)
            const scale = scene.Screen.devicePixelRatio
            function sample(fraction) {
                const p = bar.mapToItem(scene, bar.width * fraction, bar.height / 2)
                return frame.pixel(Math.floor(p.x * scale), Math.floor(p.y * scale)).toString()
            }
            compare(sample(app.rtl ? 0.875 : 0.125), bar.palette.highlight.toString())
            verify(sample(app.rtl ? 0.125 : 0.875) !== bar.palette.highlight.toString())
            finishJob({ok:true})
            child("statusBanner").visible = false
        }
        function test_parallel_drive_jobs() {
            const drives = fixture(5,2)
            drives[0].volumes[0].cleartext = {id:"mapped",token:"inner"}
            drives[0].drive = drives[4].drive = "/drives/same"
            app.drives = drives
            const start = (d,op) => app.submit({op, disk:d.id, whole:true, file:"/tmp/shared.img.xz"},op)
            for (let round=0;round<20;++round) {
                app.selectDrive(drives[0])
                verify(start(drives[0],"restore"))
                const a = fake.last.jobId
                verify(!start(drives[0],"delete") && !start(drives[4],"mount"))
                verify(!start({id:"mapped"},"unmount"))
                app.selectDrive(drives[1])
                verify(!app.working && app.anyWorking)
                verify(start(drives[1],"restore"))
                const b = fake.last.jobId
                verify(start(drives[2],"encrypt"))
                const c = fake.last.jobId
                verify(start(drives[3],"benchmark"))
                const bench = fake.last.jobId
                app.finish({jobId:c,progress:0.6,secondsLeft:20})
                app.finish({jobId:b,progress:0.25,bytesPerSecond:456})
                app.finish({jobId:a,progress:0.75,bytesPerSecond:123})
                app.finish({jobId:a,imagePreview:[]})
                compare(app.progress,0.25)
                compare(app.imagePreview,null)
                compare(app.bytesPerSecond,456)
                verify(child("driveSpinner0").active && child("driveSpinner1").active)
                simulate("scan")
                app.finish({jobId:app.jobs[4].jobId,drives:drives})
                compare(app.jobs.length,4)
                child("cancelJob").click()
                compare(fake.cancelledId,b)
                app.selectDrive(drives[0])
                verify(!app.cancelRequested && app.working && app.applyingDisk)
                compare(app.progress,0.75)
                compare(app.bytesPerSecond,123)
                app.finish({jobId:b,applyCancelled:true,whole:true})
                verify(!start(drives[1],"benchmark"))
                verify(start(drives[1],"mount"))
                const fresh = fake.last.jobId
                app.finish({jobId:b,progress:1})
                app.finish({jobId:b,ok:true})
                compare(app.jobFor(drives[1]).progress,-1)
                app.finish({jobId:fresh,ok:true})
                app.finish({jobId:a,ok:true})
                verify(!app.working && app.anyWorking)
                app.selectDrive(drives[2])
                compare(app.secondsLeft,20)
                app.finish({jobId:c,error:"Test failure"})
                app.finish({jobId:bench,cancelled:true})
                app.notices = []
                child("statusBanner").visible = false
                verify(!app.anyWorking && !app.benchmarking)
            }
            child("statusBanner").visible = false
        }
        function test_parallel_results() {
            const [a,b] = app.drives
            const banner = child("statusBanner")
            verify(app.submit({op:"backup",disk:a.id},"Create Disk Image"))
            verify(app.submit({op:"backup",disk:b.id},"Create Disk Image"))
            app.finish({jobId:app.jobFor(b).jobId,error:"Read failed"})
            app.finish({jobId:app.jobFor(a).jobId,message:"Saved"})
            verify(banner.text.includes(b.dev) && banner.text.includes("Read failed"))
            banner.visible = false
            tryVerify(() => banner.visible && banner.text.includes(a.dev) && banner.text.includes("Saved"))
            banner.visible = false
            const warning = child("imageRecovery")
            for (const d of [a,b]) verify(app.submit({op:"backup",disk:d.id},"Create Disk Image"))
            const first = app.jobFor(a).jobId, second = app.jobFor(b).jobId
            for (const id of [second,first])
                app.finish({jobId:id,ok:true,imagePath:"/tmp/"+id,unreadableSectors:1,unreadableBytes:512,imageBytes:4096})
            tryCompare(warning,"opened",true)
            compare(warning.report.jobId,second)
            child("keepImage").click()
            tryVerify(() => warning.opened && warning.report.jobId === first)
            child("discardImage").click()
            tryCompare(warning,"visible",false)
            compare(fake.discardedId,first)
            for (const d of [a,b]) {
                verify(app.submit({op:"backup",disk:d.id},"Create Disk Image"))
                app.finish({jobId:fake.last.jobId,ok:true,imagePath:d.dev,unreadableSectors:1,unreadableBytes:512,imageBytes:4096})
            }
            tryCompare(warning,"opened",true)
            warning.reject()
            tryVerify(() => warning.opened && warning.report.imagePath === b.dev)
            warning.reject()
            tryCompare(warning,"visible",false)
            compare(fake.discardedId,first)
        }
        function test_parallel_scan_clicks() {
            const drives = fixture(3,2)
            app.drives = drives
            app.selectDrive(drives[0])
            fake.hold = true
            fake.snapshot = drives
            app.refresh()
            const before = fake.operations
            for (const d of drives) {
                app.selectDrive(d)
                app.selectVolume(d.volumes[0].key)
                app.ask("mount","Mount")
                verify(app.working)
            }
            compare(app.queuedActions.length,3)
            fake.snapshot = null
            fake.hold = false
            tryCompare(fake,"operations",before+3)
            for (const d of drives) {
                const job = app.jobFor(d)
                compare(job.op,"mount")
                app.finish({jobId:job.jobId,ok:true})
            }
            verify(!app.anyWorking)
            child("statusBanner").visible = false
        }
        function test_job_panel_follows_active_view() {
            const details = child("details")
            const list = child("driveList")
            const panel = child("jobPanel")
            const bar = child("jobProgress")
            const cancel = child("cancelJob")
            const label = child("jobLabel")
            const fullHeight = details.height
            compare(details.mapToItem(app, 0, fullHeight).y, app.height)
            function checkFooter(item, view) {
                const p = item.mapToItem(app, 0, 0)
                const v = view.mapToItem(app, 0, 0)
                verify(item.visible && view.visible && view.height > 0)
                verify(p.x >= v.x + 16 && p.x + item.width <= v.x + view.width - 16)
                verify(p.y >= v.y + view.height && p.y + item.height <= app.height)
            }
            verify(app.submit({op:"backup"}, "Create Disk Image"))
            compare(cancel.icon.name, "dialog-cancel")
            verify(bar.indeterminate)
            finishJob({progress:0.8,bytesPerSecond:14*1024**2,secondsLeft:101})
            compare(bar.value, 0.8)
            compare(child("jobPercent").text,app.ltr("80%"))
            compare(child("jobRate").text,app.ltr(app.size(14*1024**2)+"/s"))
            compare(child("jobTimeLeft").text,app.ltr("1")+" min "+app.ltr("41")+" s left")
            for (const [w,h] of [[1000,700], [app.implicitWidth,app.implicitHeight], [1600,800]]) {
                scene.width = w
                scene.height = h
                wait(80)
                verify(list.visible)
                checkFooter(panel, details)
                verify(bar.width > 0 && bar.height > 0 && cancel.visible)
                verify(!label.truncated && label.paintedWidth <= label.width + 1)
                for (const name of ["jobRate","jobTimeLeft","jobPercent"]) {
                    const item = child(name)
                    verify(item.visible && item.paintedWidth <= item.width + 1)
                }
                const b = bar.mapToItem(panel, 0, 0)
                const c = cancel.mapToItem(panel, 0, 0)
                verify(b.x + bar.width <= c.x || c.x + cancel.width <= b.x)
                verify(c.x >= 0 && c.x + cancel.width <= panel.width)
            }
            scene.width = 1000; scene.height = 700
            wait(80)
            mouseClick(cancel)
            verify(fake.cancelled)
            verify(!cancel.enabled && cancel.text === "Canceling..." && child("jobWait").visible)
            verify(!child("jobRate").visible && !child("jobTimeLeft").visible)
            finishJob({message:"Cancelled"})
            wait(150)
            verify(!panel.visible)
            const banner = child("statusBanner")
            verify(banner.visible && banner.mapToItem(details, 0, 0).y < details.height)
            compare(details.height, fullHeight)
            child("statusBanner").visible = false
            tryCompare(details, "height", fullHeight)

            app.drives = []
            scene.width = app.implicitWidth; scene.height = app.implicitHeight
            verify(app.submit({op:"newImage"}, "New Disk Image"))
            wait(80)
            checkFooter(panel, child("emptyDrivePane"))
            verify(!cancel.visible && bar.indeterminate)
            finishJob({staleTarget:true})
        }
        function test_benchmark() {
            const menu = child("driveMenu")
            mouseClick(child("driveOptionsButton"))
            tryCompare(menu, "opened", true)
            compare(menu.itemAt(0).text, "Benchmark Drive...")
            mouseClick(menu.itemAt(0))
            let d = child("benchmark")
            const item = name => findChild(d, name)
            tryCompare(d, "opened", true)
            compare(d.title,"Benchmark Drive")
            verify(!item("benchmarkDevice"))
            verify(!item("benchmarkNotice").visible)
            compare(item("benchmarkStart").icon.name,"media-playback-start")
            compare(item("benchmarkStart").height,item("benchmarkClose").height)
            compare(item("benchmarkSubtitle").text,app.subtitle(app.disk))
            const fits = () => d.contentItem.contentHeight <= d.contentItem.height
            tryVerify(fits)
            compare(d.runs,3)
            compare(d.mib,1024)
            const originalDrive = d.drive
            d.drive = {table:"gpt",size:4096*1048576,volumes:[{size:512*1048576},{free:true,size:1152*1048576}]}
            verify(d.temporary)
            verify(!item("benchmarkNotice").visible)
            d.mode = "read"
            verify(!d.temporary)
            d.mode = "both"
            d.drive = {table:"dos",volumes:[{free:true,size:600*1048576},{size:512*1048576},{free:true,size:600*1048576}]}
            verify(!d.temporary)
            d.drive = originalDrive
            compare(d.rows.map(r=>r.queue).join(","),"Q8T1,Q1T1,Q32T1,Q1T1")
            mouseClick(item("benchmarkStart"))
            compare(fake.last.op,"benchmark")
            verify(fake.last.whole && fake.last.automatic && !fake.last.writeTest)
            compare(fake.last.test,"all")
            verify(!child("jobPanel").visible)
            const readCell = findChild(d.contentItem,"read-seq8")
            for (let pass = 0; pass <= d.runs; ++pass) {
                finishJob({progress:pass * 0.03,test:"seq8",mode:"read",pass:pass,scratch:"/dev/test0"})
                verify(readCell.active && !readCell.score && !d.hasResults)
            }
            const sample={bytesPerSecond:234567890,iops:224,micros:450}
            const completed = value => Object.assign({},value,{runs:[1,2,3].map(run => Object.assign({},value,{
                samples:Array.from({length:25}, (_,i)=>Object.assign({},value,{
                    run:run,index:i,bytesPerSecond:value.bytesPerSecond - run*1000000 - i
                }))
            }))})
            const scores = {seq8:{read:completed(sample)}}
            finishJob({progress:0.125,scores:scores,scratch:"/dev/test0"})
            verify(!readCell.active && !!readCell.score && d.running)
            finishJob({progress:0.2,test:"seq1",mode:"read",pass:1,scratch:"/dev/test0"})
            compare(d.current,"seq1read")
            compare(d.value(d.scores.seq8.read),234.56789)
            item("benchmarkUnit").currentIndex=2
            compare(d.value(d.scores.seq8.read),224)
            const writeSample={bytesPerSecond:100000000,iops:95,micros:410}
            scores.seq8.write=completed(writeSample)
            finishJob({scores:scores,scratch:"/dev/test0"})
            verify(d.hasResults && !d.running)
            const summary = item("benchmarkSummary")
            const sizeText = size => app.rtl ? app.ltr(size) : size
            verify(summary.visible)
            compare(item("benchmarkSize").currentText,sizeText("1 GiB"))
            compare(summary.text,"3 runs, " + sizeText("1 GiB") + " sample size")
            item("benchmarkUnit").currentIndex=0
            wait(90)
            fake.cancelled=false
            tryVerify(fits)
            verify(!item("benchmarkStart").visible)
            verify(!item("benchmarkWorkload").visible)
            verify(!findChild(d.contentItem,"run-rnd1"))
            for (const row of d.rows) {
                const label = findChild(d.contentItem,"workload-" + row.key)
                const button = findChild(d.contentItem,"graph-" + row.key)
                const read = findChild(d.contentItem,"read-" + row.key)
                const write = findChild(d.contentItem,"write-" + row.key)
                const gap = app.rtl ? read.x - write.x - write.width : write.x - read.x - read.width
                compare(gap, d.columnGap)
                verify(app.rtl ? read.x + read.width <= button.x && button.x + button.width <= label.x
                               : label.x + label.width <= button.x && button.x + button.width <= read.x)
            }
            mouseClick(findChild(d.contentItem,"graph-seq8"))
            tryVerify(()=>!!d.chart)
            const plot = item("benchmarkPlot")
            tryCompare(plot,"visible",true)
            compare(item("benchmarkSubtitle").text,app.subtitle(app.disk))
            tryVerify(fits)
            tryVerify(()=>plot.innerHeight > 200 && plot.span > 650)
            const graph = item("benchmarkGraph")
            const passes = item("graphRun")
            compare(passes.currentText, "All runs")
            compare(graph.visibleRuns, 3)
            compare(plot.series.length, 2)
            const read = graph.ink("read")
            const write = Qt.color(graph.ink("write"))
            if (!d.dark) {
                verify(contrast(read, d.surface) >= 3)
                verify(contrast(write, d.surface) >= 3)
            }
            verify(Math.abs(read.hslHue - write.hslHue) > 0.1)
            for (const line of plot.series) compare(line.values.length, 75)
            for (let i = 0; i < graph.visibleRuns; ++i) {
                const label = findChild(plot,"graphRunLabel-" + i)
                compare(label.text, "Run " + (i+1))
                const start = plot.plotLeft + plot.runWidth * i
                verify(label.x > start && label.x + label.width < start + plot.runWidth)
                plot.inspect(start + 0.1)
                compare(graph.at("read").run, i+1)
                compare(graph.at("read").index, 0)
                compare(plot.series[0].values[25*i], d.value(graph.at("read")))
                plot.inspect(start + plot.runWidth - 0.1)
                compare(graph.at("write").run, i+1)
                compare(graph.at("write").index, 24)
                compare(plot.series[1].values[25*i+24], d.value(graph.at("write")))
            }
            passes.currentIndex = 2
            compare(plot.pointer, -1)
            compare(graph.visibleRuns, 1)
            compare(plot.series[0].values.length, 25)
            compare(findChild(plot,"graphRunLabel-0").text, "Run 2")
            plot.inspect(plot.plotLeft + plot.span / 2)
            compare(graph.at("read").run, 2)
            compare(graph.at("read").index, 12)
            compare(plot.series[0].values[12], d.value(graph.at("read")))
            passes.currentIndex = 0
            compare(plot.pointer, -1)
            compare(graph.at("read").bytesPerSecond, sample.bytesPerSecond)
            const checkReadings = index => {
                const boxes = ["read","write"].map(side => {
                    const value = findChild(d.contentItem,"graphValue-" + side)
                    const unit = findChild(d.contentItem,"graphUnit-" + side)
                    compare(unit.text,d.units[index])
                    const left = value.mapToItem(plot,0,0).x
                    const unitX = unit.mapToItem(plot,0,0).x
                    verify(left + value.width <= unitX)
                    return {left:left, right:unitX + unit.width}
                })
                verify(app.rtl ? boxes[1].right < boxes[0].left : boxes[0].right < boxes[1].left)
            }
            checkReadings(0)
            const fullHeight = plot.innerHeight
            d.dialogWindow.height=566
            tryVerify(()=>plot.innerHeight < fullHeight && plot.innerHeight > 100)
            tryVerify(fits)
            d.dialogWindow.width=378; d.dialogWindow.height=408
            wait(120)
            tryVerify(fits)
            verify(plot.innerHeight >= 55 && plot.span >= 260 && plot.span < 350)
            for (let index=0;index<4;++index) {
                item("graphUnit").currentIndex=index
                wait(50)
                checkReadings(index)
                const value = d.value(sample,index)
                const upper = item("benchmarkGraph").upper
                verify(upper > value && upper < value * 1.3)
                verify(plot.yPos(value) > plot.plotTop && plot.yPos(value) < plot.plotBottom)
            }
            compare(d.unitIndex,0)
            compare(item("graphBack").text, "Back")
            mouseClick(item("graphBack"))
            tryVerify(()=>!d.chart)
            wait(120)
            tryVerify(fits)
            verify(summary.visible && !summary.truncated)
            scene.width=1000; scene.height=700
            d.close()
            tryVerify(() => !d?.visible)
            d = app.ask("benchmark","Benchmark Drive",true)
            tryCompare(d,"opened",true)
            item("benchmarkRuns").currentIndex=0
            item("benchmarkSize").currentIndex=5
            item("benchmarkWorkload").currentIndex=4
            mouseClick(item("benchmarkStart"))
            compare(fake.last.test,"rnd1")
            compare(item("benchmarkSummary").text,"1 run, " + sizeText("512 MiB") + " sample size")
            keyClick(Qt.Key_Escape)
            verify(d.visible)
            d.dialogWindow.close()
            verify(d.dialogWindow.visible && d.visible)
            mouseClick(item("benchmarkClose"))
            verify(fake.cancelled)
            finishJob({cancelled:true})
            compare(d.status,"Stopped")
            d.close()
            tryVerify(() => !d?.visible)
            scene.width=390; scene.height=420
            d = app.ask("benchmark","Benchmark Drive",true)
            tryCompare(d,"opened",true)
            compare(d.title,"Benchmark Drive")
            verify(d.width<=scene.width && d.height<=scene.height)
            verify(!d.hasResults)
            tryVerify(fits)
            d.start("seq1")
            verify(fake.last.whole && fake.last.key === undefined)
            finishJob({staleTarget:true})
            tryVerify(() => !d?.visible)
        }
        function test_benchmark_size_and_advanced() {
            const d = app.ask("benchmark","Benchmark Drive",true)
            const item = name => findChild(d, "benchmark" + name)
            tryCompare(d, "opened", true)
            const size = item("Size")
            const list = size.popup.contentItem
            const advanced = item("Advanced")
            verify(!advanced.checked && !item("Preset").visible)
            compare(size.y,item("Workload").y)
            wait(60)
            const initial = d.dialogWindow.height
            for (const expanded of [true,false]) {
                advanced.click()
                tryCompare(item("Preset"), "visible", expanded)
                wait(60)
                compare(d.dialogWindow.height, initial)
            }
            const checkMenu = () => {
                size.forceActiveFocus()
                mouseClick(size)
                tryCompare(size.popup,"opened",true)
                compare(size.popup.width,size.width)
                const edge = size.mapToItem(d.dialogWindow.contentItem,0,size.height).y
                const top = list.mapToItem(d.dialogWindow.contentItem,0,0).y - size.popup.topPadding
                verify(Math.abs(top-edge) <= 1, "Test size must open directly below the field")
                verify(top + size.popup.height <= d.dialogWindow.height)
                verify(list.interactive && list.contentHeight>list.height)
                const bar = list.ScrollBar.vertical
                tryVerify(() => bar.visible && bar.contentItem.width === 8)
                verify(size.popup.width - list.width >= 28)
                tryVerify(()=>list.currentItem && list.currentItem.y >= list.contentY-1
                    && list.currentItem.y+list.currentItem.height <= list.contentY+list.height+1)
            }
            checkMenu()
            keyClick(Qt.Key_Down)
            keyClick(Qt.Key_Return)
            tryCompare(size.popup,"visible",false)
            compare(d.mib,2048)
            d.dialogWindow.width=378; d.dialogWindow.height=408
            wait(160)
            checkMenu()
            const before = list.contentY
            mouseWheel(list,25,25,0,-120)
            tryVerify(()=>list.contentY>before)
            keyClick(Qt.Key_Escape)
            tryCompare(size.popup,"visible",false)
            compare(d.mib,2048)
            verify(d.visible)
            advanced.forceActiveFocus()
            keyClick(Qt.Key_Space)
            tryVerify(()=>item("Preset").visible)
            tryVerify(() => d.contentItem.contentHeight >= item("Mixed").mapToItem(d.contentItem.contentItem,0,item("Mixed").height).y)
            const choose = (name,index) => {
                const picker = item(name)
                picker.currentIndex=index
                picker.activated(index)
            }
            choose("Preset",1)
            compare(d.rows[1].key,"seq128")
            d.selected = "all"
            for (const profile of [2,1]) {
                choose("Profile",profile)
                compare(d.rows.length,2)
                compare(d.reportRows.map(row => row.metric), [0,0,2,3])
                compare(d.reportRows.map(row => row.key), profile === 1
                    ? ["seq8","rnd32","rnd32","rnd32"] : ["seq1","rnd1","rnd1","rnd1"])
            }
            mouseClick(item("Mixed"))
            tryVerify(()=>item("Ratio").visible)
            choose("Ratio",3)
            compare(d.mixWrite,40)
            choose("Mode",1)
            verify(!d.mixed && !item("Ratio").visible && !item("Mixed").enabled)
            choose("Mode",0)
            choose("Profile",0)
            choose("Preset",0)
            choose("Ratio",2)
            mouseClick(advanced)
            tryVerify(()=>!item("Preset").visible)
        }
        function test_health_shortcut_and_live_updates() {
            scene.width = app.implicitWidth
            scene.height = app.implicitHeight
            const view = child("driveView")
            const d = Object.assign({},app.disk,{smart:true,smartEnabled:true,updated:1,mediaType:"hdd",badSectors:2,ata:true,
                ataRows:[{id:"05",name:"reallocated-sector-ct",current:100,worst:99,threshold:5,value:"2",unit:3,level:0}]})
            app.drives = [d]
            compare(view.assessment,"Healthy")
            verify(!findChild(app,"healthShortcut"))
            app.drives = [Object.assign({},d,{healthLevel:1,healthIssues:["selftest"],badSectors:512})]
            compare(view.displayAssessment,"Warning")
            wait(140)
            compare(child("driveSummary0").lineCount,1)
            compare(child("healthShortcut").text,"Check Drive Health")
            mouseClick(child("healthShortcut"))
            const report = child("results")
            tryCompare(report,"visible",true)
            compare(report.d.badSectors,512)
            compare(report.tolerance,"")
            const localNumber = n => n.toLocaleString(Qt.locale(),"f",0)
            compare(report.badSectorCount,localNumber(512))
            compare(report.rows[0].cells.join("/"),"/Bad sectors (total)////" + localNumber(512))
            compare(report.rows[0].level,0)
            verify(!findChild(report.contentItem,"badSectorValue").font.bold)
            compare(report.rows[1].cells.join("/"),"05/Reallocated sector ct/" + [100,99,5,2].map(localNumber).join("/"))
            verify(report.explanations.join(" ").includes("self-test failed"))
            app.drives = [Object.assign({},d,{badSectors:512,badSectorLevel:1,pendingSectors:4,
                healthLevel:1,healthIssues:["pending"],ataRows:[
                    Object.assign({},d.ataRows[0],{value:"508"}),
                    {id:"C5",name:"current-pending-sector",current:100,worst:98,threshold:0,value:"4",unit:3,level:1}
                ]})]
            compare(report.rows[0].level,1)
            compare(report.rows[1].level,0)
            compare(report.rows[2].level,1)
            const count = findChild(report.contentItem,"badSectorValue")
            verify(count.font.bold)
            compare(count.color,report.tone(1))
            app.drives = [Object.assign({},d,{healthLevel:2,healthIssues:["failure"],badSectors:1})]
            compare(view.displayAssessment,"Critical")
            compare(report.d.badSectors,1)
            compare(report.badSectorCount,localNumber(1))
            verify(report.explanations.join(" ").includes("predicts"))
            app.drives = [Object.assign({},d,{badSectors:0})]
            compare(report.badSectorCount,localNumber(0))
            app.drives = [Object.assign({},d,{badSectors:-1})]
            compare(report.badSectorCount,"")
            simulate("scan")
            finishJob({drives:[Object.assign({},d,{token:"changed"})]})
            tryVerify(() => !report?.visible)
        }
        function test_health_test_actions_and_history() {
            const d = Object.assign({}, app.disk, {smart:true,smartEnabled:true,nvme:true,updated:1,
                lifeRemaining:94, testStatus:"success"})
            app.drives = [d]
            let report = app.ask("smart","",true)
            tryCompare(report,"opened",true)
            const picker = findChild(report.contentItem,"selfTestType")
            let button = findChild(report.contentItem,"selfTestButton")
            compare(report.tolerance,"94% left")
            compare(report.badSectorCount,"")
            compare(report.lastTest,"No result recorded by Drives")
            compare(picker.currentText,"Short")
            picker.currentIndex=1
            mouseClick(button)
            compare(fake.last.op,"selftest")
            compare(fake.last.kind,"extended")
            verify(fake.last.whole && fake.last.token===d.token && fake.last.disk===d.id)
            verify(!button.enabled)
            finishJob({ok:true})
            app.drives = [Object.assign({},d,{testStatus:"inprogress",testRemaining:64})]
            wait(80)
            verify(!picker.visible && report.visible)
            compare(button.text,"Stop Test")
            compare(report.lastTest,"In progress, 36% complete")
            app.drives = [Object.assign({},d,{testStatus:"inprogress",testRemaining:null})]
            compare(report.lastTest,"In progress")
            mouseClick(button)
            compare(fake.last.op,"abortTest")
            verify(fake.last.whole)
            finishJob({ok:true})
            app.drives = [Object.assign({},d,{testStatus:"aborted",testObserved:1767225600})]
            const date = new Date(1767225600000).toLocaleDateString(Qt.locale(), Locale.ShortFormat)
            verify(report.lastTest.includes(date) && report.lastTest.includes("Aborted"))
            report.close()
            tryVerify(() => !report?.visible)
            report = app.ask("smart","",true)
            tryCompare(report,"opened",true)
            button = findChild(report.contentItem,"selfTestButton")
            mouseClick(button)
            compare(fake.last.kind,"short")
            finishJob({error:"Test unavailable"})
            compare(report.lastTest,"Test unavailable")
            verify(button.enabled && report.visible)
            app.drives = [Object.assign({},d,{smartEnabled:false})]
            verify(!button.visible && !report.tolerance)
            app.drives = [d]
            mouseClick(button)
            compare(app.pending,"selftest")
            report.close()
            tryVerify(() => !report?.visible)
            finishJob({ok:true})
            compare(child("statusBanner").text,"Self-test requested.")
            child("statusBanner").visible = false
        }
        function test_drive_menu_self_test_controls() {
            const menu = child("driveMenu")
            const drive = Object.assign({},app.disk,{ata:true,smart:true})
            for (const status of ["success","inprogress","aborted","disabled"]) {
                app.drives = [Object.assign({},drive,{smartEnabled:status !== "disabled",testStatus:status})]
                compare(menu.items[0][0], "benchmark")
                verify(menu.items.some(action => action[0] === "smart"))
                verify(!menu.items.some(action => ["smartEnable","selftest","abortTest"].includes(action[0])))
            }
        }
        function test_health_menu_and_nvme_details() {
            app.drives = [Object.assign({},app.disk,{smart:true,smartEnabled:true,updated:1,nvme:true,lifeRemaining:10,wearLevel:2,
                healthLevel:2,healthIssues:["wear"],nvmeStats:{percent_used:90,media_errors:"0",power_cycles:150,sensors:[309,310,311,312,313,314,315,316,0]}})]
            compare(child("driveView").assessment,"Critical")
            mouseClick(child("driveOptionsButton"))
            let menu = child("driveMenu")
            tryCompare(menu,"visible",true)
            let i = menu.items.findIndex(a=>a[0]==="smart")
            compare(menu.itemAt(i).text,"Drive Health Status")
            wait(180)
            mouseClick(menu.itemAt(i))
            let report = child("results")
            tryCompare(report,"visible",true)
            compare(report.tolerance,"10% left")
            compare(report.rows[0].level,2)
            compare(report.rows[0].cells[1],"Life used")
            compare(report.rows[0].cells[2],"90%")
            compare(report.rows.length,11)
            scene.width = app.implicitWidth
            scene.height = app.implicitHeight
            tryCompare(report,"opened",true)
            tryCompare(child("driveView"),"assessment","Critical")
            wait(300)
            const scroll = child("healthScroll")
            verify(scroll.contentHeight > scroll.height)
            compare(scroll.gutter,28)
            compare(scroll.ScrollBar.vertical.contentItem.width,8)
            mouseMove(scroll,60,60)
            wait(80)
            mouseWheel(scroll,60,60,0,-120)
            tryVerify(()=>scroll.contentY > 0)
            report.close()
        }
        function test_reports_and_cancellation() {
            const before = fake.operations
            let dialog = app.ask("smart","Drive Health Status",true)
            tryCompare(dialog,"visible",true)
            wait(100)
            dialog.close()
            tryVerify(()=>!app.pending)
            app.ask("delete","Delete Partition")
            let operation=child("operation")
            tryCompare(operation,"opened",true)
            tryCompare(operation.dialogWindow, "active", true)
            keyClick(Qt.Key_Escape)
            tryCompare(operation,"visible",false)
            compare(fake.operations,before)
        }
        function test_drive_overview_wording() {
            compare(child("driveOverview").text, "Drive overview:")
            compare(child("partitionOptionsButton").hint, "Partition options")
            compare(app.driveSummary({backing:"/dev/test",size:1024**3}),
                    app.size(1024**3) + " Unlocked partition")
        }
        function test_unnamed_partition_tile() {
            scene.width = app.implicitWidth
            scene.height = app.implicitHeight
            const disk = fixture(1, 5)[0]
            const parts = disk.volumes
            Object.assign(parts[0], {label:"", name:"", dev:"/dev/sda1", size:1536 * 1024 ** 2})
            Object.assign(parts[1], {label:"  ", name:"Boot", mount:"/boot",fs:"vfat",version:"FAT32",size:8 * 1024 ** 3})
            Object.assign(parts[2], {free:true, label:""})
            Object.assign(parts[3], {label:"", dev:"/dev/nvme0n1p4", mount:"/data"})
            app.drives = [disk]
            app.selectDrive(disk)
            wait(100)
            const title = child("partitionTitle0")
            compare(title.text, app.ltr(app.size(parts[0].size)) + " " + app.ltr("ext4") + " Partition")
            verify(title.lineCount > 1 && !title.truncated)
            verify(!child("partitionDetail0").truncated)
            verify(!child("partitionStatus0").visible)
            verify(child("partitionStatus3").visible)
            compare(child("tile1").name, "Boot")
            const namedTitle = child("partitionTitle1")
            verify(namedTitle.font.bold && namedTitle.font.weight === title.font.weight)
            compare(namedTitle.font.pixelSize, title.font.pixelSize)
            verify(!namedTitle.truncated)
            const summary = child("partitionSize1")
            compare(summary.font.pixelSize, child("partitionDetail1").font.pixelSize)
            compare(summary.text, app.ltr("FAT32") + " " + app.ltr(app.compactSize(parts[1].size)))
            compare(summary.lineCount, 1)
            verify(!summary.truncated)
            compare(child("tile2").name, "Free space")
            compare(child("tile4").name, parts[4].label)
            for (const i of [1,2,4]) verify(child("partitionSize"+i).visible)
            verify(!child("partitionDetail2").visible)
            for (const i of [0,1,3,4]) {
                const tile = child("tile"+i)
                const line = child("partitionDetail"+i)
                verify(line.visible)
                compare(child("partitionSize"+i).visible, !!app.partitionLabel(parts[i]))
                compare(line.text, app.ltr(parts[i].dev))
                verify(tile.Accessible.name.endsWith(line.text))
                const start = line.mapToItem(tile, 0, 0)
                verify(start.x >= 0 && start.x + line.width <= tile.width)
                verify(start.y + line.height <= tile.height)
                verify(Math.abs(start.x + line.width / 2 - tile.width / 2) <= 1)
                if (parts[i].mount) {
                    const icon = child("partitionStatus"+i)
                    const corner = icon.mapToItem(tile, 0, 0)
                    verify(icon.visible && corner.y >= start.y + line.height)
                    compare(tile.width - corner.x - icon.width, 5)
                    compare(tile.height - corner.y - icon.height, 4)
                }
            }
            mouseClick(child("tile3"))
            compare(app.vol.key, parts[3].key)
        }
        function test_media_name_order() {
            const usb = qsTranslate("Workspace", "USB Drive")
            const sd = qsTranslate("Workspace", "SD card")
            const disk = Object.assign(fixture(1,1)[0], {
                model:"SanDisk Cruzer Blade", mediaType:"usb", size:15669919744, dev:"/dev/sda"
            })
            scene.width = app.implicitWidth
            scene.height = app.implicitHeight
            app.drives = [disk]
            app.selectDrive(disk)
            tryCompare(child("driveSummary0"), "text", app.driveSummary(disk))
            compare(child("headerSummary").text, app.driveSummary(disk))
            for (const [mediaType, name, acronym] of [["usb",usb,"USB"], ["usb_hdd",usb,"USB"], ["sd",sd,"SD"]]) {
                const summary = app.driveSummary(Object.assign({}, disk, {mediaType}))
                verify(summary.includes(name))
                if (!app.rtl) {
                    compare(summary, app.size(disk.size) + " " + name)
                    continue
                }
                // Check actual glyph positions, including the LTR container in the health dialog.
                if (!name.endsWith(" " + acronym)) continue
                for (const text of [summary, app.ltr(summary)]) {
                    copiedPath.text = text
                    const x = word => copiedPath.positionToRectangle(text.indexOf(word) + 1).x
                    verify(x(name) > x(acronym), text)
                }
            }
            copiedPath.clear()
        }
        function test_localized_layout() {
            const lang = Qt.locale().name.split("_")[0]
            const mounted = qsTranslate("Storage","Mounted at %1")
            if (mounted === "Mounted at %1")
                skip("Run with make check-locales")
            const path = "/mnt/Projekt%1 日本語/גיבוי (USB)"
            compare(app.storageMessage("Mounted at " + path),mounted.arg(app.rtl ? app.ltr(path) : path))
            verify(app.storageMessage("Partition decrypted.") !== "Partition decrypted.")
            compare(app.storageMessage("external diagnostic"),"external diagnostic")
            const disk = Object.assign(settingsDrive({standby:null,apm:null,aam:null,cache:null}), {
                serial:"SAMPLE0429221",revision:"HPS4NFXV",smart:true,smartEnabled:true,updated:1,
                healthLevel:1,temperature:312,healthIssues:["pending"],badSectors:512,pendingSectors:4,
                bus:"sata",linkMbps:6000,model:"TOSHIBA DT01ACA200",dev:"/dev/sdb",size:2000398934016})
            const v = disk.volumes[0]
            Object.assign(v,{dev:"/dev/sdb1",size:disk.size-2097152,label:"Projects",name:"Archive",
                partType:"0fc63daf-8483-4772-8e79-3d69d8477de4",mount:"/mnt/Projects",fsUsed:384829044736,
                fsTotal:disk.size-2097152,available:disk.size-2097152-384829044736})
            app.drives = [disk]
            app.selectDrive(disk)
            app.selectVolume(v.key)
            const problems = []
            function inspect(item, tag) {
                if (!item.visible || !item.opacity) return
                if (item instanceof Text && item.text && item.width > 0
                    && (item.truncated || item.contentWidth > item.width + 2 || item.contentHeight > item.height + 2))
                    problems.push([tag,item.text,Math.round(item.width),Math.round(item.contentWidth)].join(" "))
                for (let c of item.children) inspect(c,tag)
            }
            function check(tag, popup) {
                wait(100)
                inspect(popup ? popup.contentItem : app, tag)
                if (popup && popup.footer) inspect(popup.footer, tag)
            }
            scene.width = app.implicitWidth
            scene.height = app.implicitHeight
            check("main")
            compare(app.rtl, ["he","ar","fa","ur","ps","ug"].includes(lang) || Qt.locale().name === "pa_PK")
            compare(child("usageTrack").mirrored, app.rtl)
            if (app.rtl) {
                const usage = child("usageCaption").text
                verify(usage.startsWith("(") && usage.includes(app.ltr(app.compactSize(v.available))))
                if (lang === "he") {
                    verify(usage.startsWith("(פנויים " + app.ltr(app.compactSize(v.available)) + ") "))
                    // Match the LTR wrapper used by Facts and check the rendered positions.
                    const drive = child("driveView")
                    const x = word => {
                        const index = copiedPath.text.indexOf(word)
                        verify(index >= 0, word)
                        return copiedPath.positionToRectangle(index + 1).x
                    }
                    copiedPath.text = app.ltr(drive.table)
                    verify(x("טבלת מחיצות") > x("GUID") && x("GUID") > x("GPT"))
                    copiedPath.text = app.ltr(drive.capacity)
                    const bytes = Number(disk.size).toLocaleString(Qt.locale(), "f", 0)
                    verify(x(app.size(disk.size)) > x(bytes) && x(bytes) > x("בתים"))
                    copiedPath.clear()
                }
                verify(usage.endsWith(") " + app.ltr(app.compactSize(v.fsUsed) + " / " + app.compactSize(v.size))))
                verify(app.driveSummary({nvme:true,size:1024}).endsWith("NVMe SSD"))
                verify(app.driveSummary({mediaType:"ssd",size:1024}).endsWith("SSD"))
                compare(child("factLink").effectiveHorizontalAlignment, TextEdit.AlignRight)
            }
            for (const id of ["driveMenu","volumeMenu","imageMenu"]) {
                const menu = child(id)
                menu.open()
                tryCompare(menu,"opened",true)
                check(id,menu)
                menu.close()
                tryCompare(menu,"visible",false)
            }
            const caption = qsTranslate("DriveView","GPT Label:")
            verify(caption.includes("GPT") && caption.endsWith(":"))
            verify(child("volumeFacts").rows.some(r => r[0] === caption && r[1] === "Archive"))
            scene.width = 1440
            scene.height = 900
            check("large")
            scene.width = app.implicitWidth
            scene.height = app.implicitHeight
            for (const [op,panel] of [["smart","results"],["benchmark","benchmark"],["settings","driveSettings"]]) {
                app.ask(op,"",true)
                const popup = child(panel)
                tryCompare(popup,"opened",true)
                check(op,popup)
                if (op === "benchmark") {
                    child("benchmarkAdvanced").click()
                    check("advanced",popup)
                    const sample = {bytesPerSecond:234567890,iops:224,micros:450}
                    const score = Object.assign({},sample,{runs:[1,2,3].map(() =>
                        Object.assign({},sample,{samples:Array(25).fill(sample)}))})
                    popup.scores = {seq8:{read:score,write:score}}
                    popup.report = true
                    check("results",popup)
                    const closeButton = findChild(popup, "benchmarkClose")
                    const back = findChild(popup, "graphBack")
                    const closeOnLeft = () => closeButton.x < closeButton.parent.width / 2
                    compare(closeOnLeft(), app.rtl)
                    popup.showGraph(popup.rows[0])
                    check("graph",popup)
                    verify(back.visible && back.x + back.width <= closeButton.x)
                    compare(closeOnLeft(), false)
                    compare(back.mirrored, false)
                    compare(back.icon.name, "go-previous")
                    compare(back.text, qsTranslate("BenchmarkDialog", "Back"))
                    verify(back.text.length > 0 && back.text !== "Back")
                    back.click()
                    tryVerify(() => !popup.chart && !back.visible && closeOnLeft() === app.rtl)
                }
                if (op === "settings") {
                    const tabs = child("settingsTabs")
                    for(let index=1;index<tabs.count;index++) {
                        tabs.currentIndex=index
                        check("drive-"+index,popup)
                    }
                }
                popup.close()
                tryVerify(() => !popup?.visible)
            }
            const dialog = child("operation")
            app.openPartitionSettings(child("volumeMenu").tools)
            tryCompare(dialog,"opened",true)
            for (const group of dialog.pages) {
                for (const action of group.actions) {
                    choosePartitionTool(action.op)
                    check(action.op,dialog)
                }
            }
            dialog.close()
            tryCompare(dialog,"visible",false)
            for (const op of ["format","initialize","delete","backup","restore"]) {
                const title = op === "delete" ? qsTranslate("DriveView","Delete Partition")
                    : op === "initialize" ? qsTranslate("Operations","Format Drive...")
                    : child("volumeMenu").items.find(item => item[0] === op)?.[1] || op
                app.ask(op,title.replace(/\.\.\.$/, ""),op === "initialize")
                tryCompare(dialog,"opened",true)
                check(op,dialog)
                if (op === "initialize" && app.rtl)
                    verify(findChild(dialog, "tableGPT").text.startsWith("\u200fGPT ("))
                if (op === "format") {
                    const enc = dialog.encryptionDialog
                    enc.configure(false,true)
                    enc.open()
                    tryCompare(enc,"opened",true)
                    check("password",enc)
                    enc.close()
                    tryCompare(enc,"visible",false)
                }
                dialog.close()
                tryCompare(dialog,"visible",false)
            }
            const gap = fixture(1,1)[0]
            Object.assign(gap.volumes[0],{free:true, key:"gap", dev:"", fs:"", label:"", filesystem:false})
            app.drives = [gap]
            app.selectDrive(gap)
            app.selectVolume("gap")
            app.ask("create",qsTranslate("DriveView","Create Partition"))
            tryCompare(dialog,"opened",true)
            check("create",dialog)
            if (app.rtl) {
                const name = child("volumeLabel")
                name.forceActiveFocus()
                name.text = "גיבוי (USB 3.0) 2027"
                name.select(7,14)
                compare(name.selectedText, "USB 3.0")
                name.deselect()
                name.cursorPosition = 8
                keyClick(Qt.Key_Right, Qt.ShiftModifier)
                compare(name.selectedText, "U")
                name.cursorPosition = 2
                keyClick(Qt.Key_Left, Qt.ShiftModifier)
                compare(name.selectedText, "ב")
                compare(name.text, "גיבוי (USB 3.0) 2027")
            }
            dialog.close()
            tryCompare(dialog,"visible",false)
            verify(!problems.length,problems.join("\n"))
        }
        function test_gpt_partition_label() {
            const facts = child("volumeFacts")
            const name = "Archive גיבוי (2027)"
            for (const [table, text, number, expected] of [
                ["gpt",name,1,name], ["gpt","",1,""], ["gpt","  ",1,""],
                ["gpt",undefined,1,""], ["dos",name,1,""], ["gpt",name,0,""]
            ]) {
                const d = fixture(1,1)[0]
                d.table = table
                const part = d.volumes[0]
                Object.assign(part,{name:text,number:number})
                app.drives = [d]
                app.selectDrive(d)
                app.selectVolume(part.key)
                compare(facts.rows.filter(r => r[0] === "GPT Label:" && r[1]).map(r => r[1]),
                        expected ? [expected] : [])
                compare(facts.rows[facts.rows.length - 1][0],"UUID:")
                compare(child("tile0").name,part.label)
            }
        }
        function test_partition_format_details() {
            const devices = fixture(1,1)
            const base = Object.assign({}, devices[0].volumes[0], {
                partType:"ebd0a0a2-b9e5-4433-87c0-68b6b72699c7"
            })
            const facts = child("volumeFacts")
            for (const [props, expected] of [
                [{fs:"vfat",version:"FAT32"},"FAT32"],
                [{fs:"ntfs"},"NTFS"],
                [{fs:"btrfs"},"BTRFS"],
                [{fs:"ext4"},"ext4"],
                [{fs:"swap",swap:true},"Swap"],
                [{fs:"crypto_LUKS",encrypted:true,version:"2"},(app.rtl ? app.ltr("LUKS2") : "LUKS2") + " (Encrypted Partition)"],
                [{fs:"crypto_LUKS",encrypted:true,version:""},(app.rtl ? app.ltr("LUKS") : "LUKS") + " (Encrypted Partition)"],
                [{fs:""},"Unknown"],
                [{free:true},""],
                [{container:true},""]
            ]) {
                app.drives = [Object.assign({},devices[0],{volumes:[Object.assign({},base,props)]})]
                compare(facts.rows.filter(r => r[0] === "Partition type:").map(r => r[1]), [expected])
                verify(!facts.rows.some(r => r[0] === "Contents:"))
            }
        }
        function test_partition_selection_and_sizes() {
            const devices = fixture(1, 4)
            const parts = devices[0].volumes
            parts[0].fs = "vfat"
            parts[1].fs = "swap"
            parts[2].encrypted = true
            parts[3].free = true
            app.drives = devices
            app.selectDrive(devices[0])
            wait(60)

            const neutral = child("tile1").background.color.toString()
            const highlight = app.palette.highlight.toString()
            verify(neutral !== highlight)
            const gib = KCoreAddons.Format.formatByteSize(1073741824, 1)
            compare(app.size(0), KCoreAddons.Format.formatByteSize(0, 1))
            compare(app.size(137438953472), KCoreAddons.Format.formatByteSize(137438953472, 1))
            verify(app.subtitle(app.disk).includes(KCoreAddons.Format.formatByteSize(4294967296, 1)))
            for (let selected = 0; selected < parts.length; ++selected) {
                mouseClick(child("tile"+selected))
                for (let i = 0; i < parts.length; ++i) {
                    let tile = child("tile"+i)
                    compare(tile.selected, selected === i)
                    compare(tile.background.color.toString(), selected === i ? highlight : neutral, "selected " + selected + ", tile " + i)
                    const summary = child("partitionSize"+i)
                    const description = parts[i].encrypted ? "Encrypted" : app.ltr(app.format(parts[i]))
                    compare(summary.text, parts[i].free ? gib : description + " "
                        + app.ltr(app.compactSize(parts[i].size)))
                    verify(!summary.truncated)
                }
            }
            app.ask("create","Create Partition")
            compare(findChild(child("operation"),"allocationPreview").text, app.ltr(gib) + " selected")
        }
        function test_partition_capacity_overhead() {
            const mib = 1048576
            const disk = fixture(1,1)[0]
            const part = Object.assign(disk.volumes[0], {
                dev:"/dev/sda1", label:"FL-BOOT", fs:"vfat", version:"FAT32",
                size:1023*mib, mount:"/boot", fsTotal:1070579712,
                fsUsed:71577600, available:999002112
            })
            app.drives = [disk]
            app.selectDrive(disk)
            app.selectVolume(part.key)
            const caption = child("usageCaption")
            const track = child("usageTrack")
            const total = app.compactSize(part.size)
            tryVerify(() => child("partitionSize0").text.includes(total))
            const occupied = part.size - part.available
            verify(caption.text.includes(app.ltr(app.compactSize(occupied) + " / " + total)))
            verify(caption.text.includes(app.ltr(app.compactSize(part.available))))
            fuzzyCompare(track.position, occupied / part.size, 0.000001)
            compare(child("usedPercent").text, app.ltr("7%"))
            const pooled = Object.assign({},part,{fs:"btrfs",fsTotal:2048*mib,fsUsed:1536*mib,available:512*mib})
            app.drives = [Object.assign({},disk,{volumes:[pooled]})]
            compare(track.position, 0.75)
            verify(caption.text.includes(app.compactSize(pooled.fsTotal)))
        }
        function test_partition_usage() {
            // QtTest crops the offscreen capture to logical dimensions. Leave
            // room for the physical pixel sampled below on high-DPI screens.
            const scale = scene.Screen.devicePixelRatio
            scene.width = Math.ceil(app.implicitWidth * scale)
            scene.height = Math.ceil(app.implicitHeight * scale)
            const devices = fixture(1,4)
            const gib = 1024**3
            const parts = devices[0].volumes
            Object.assign(parts[0],{size:512*gib,mount:"/data",fsTotal:512*gib,fsUsed:128*gib,available:300*gib})
            Object.assign(parts[1],{mount:"/full",fsTotal:gib,fsUsed:gib,available:0})
            Object.assign(parts[2],{mount:"/empty",fsTotal:gib,fsUsed:0,available:gib})
            app.drives = devices
            app.selectDrive(app.disk)
            app.volumeKey = app.volumes[0].key
            wait(120)
            const caption = child("usageCaption")
            const sizes = "\u2066" + app.compactSize(128*gib) + " / " + app.compactSize(512*gib) + "\u2069"
            compare(caption.text, sizes + " (\u2066" + app.compactSize(300*gib) + "\u2069 free)")
            compare(caption.lineCount,1)
            const usage = child("partitionUsage")
            const track = child("usageTrack")
            const percent = child("usedPercent")
            const visibleLabels = () => child("volumeFacts").rows.filter(row => row[1]).map(row => row[0])
            // When mounted, the usage bar supplies the Size row above the facts.
            compare(visibleLabels(),["Mounted at:","Device:","Partition type:","UUID:"])
            compare(child("volumeFacts").rows[0][1],"")
            const fill = track.mapToItem(scene,track.width * (app.rtl ? 7/8 : 1/8),track.height / 2)
            const frame = grabImage(scene)
            compare(frame.pixel(Math.floor(fill.x * scale), Math.floor(fill.y * scale)).toString(),
                    app.palette.highlight.toString())
            compare(app.rtl ? track.parent.x + track.parent.width : track.parent.x,
                    app.rtl ? caption.x + caption.width : caption.x)
            compare(track.palette.highlight, app.palette.highlight)
            verify(usage.y + usage.height <= child("volumeFacts").y)
            for (const [index, fraction] of [[0,0.25],[1,1],[2,0]]) {
                mouseClick(child("tile"+index))
                wait(40)
                verify(usage.visible)
                compare(track.position, fraction)
                compare(track.visualPosition, app.rtl ? 1 - fraction : fraction)
                compare(percent.text,app.ltr(String(fraction*100)+"%"))
                verify((app.rtl ? percent.x + percent.width <= track.x : percent.x >= track.x + track.width) && !percent.truncated)
                compare(track.width, Math.round(caption.contentWidth) + 5)
                compare(child("partitionSize"+index).text,app.ltr("ext4") + " " + app.ltr(app.compactSize(parts[index].size)))
                compare(caption.lineCount,1)
            }
            mouseClick(child("tile3"))
            verify(!usage.visible)
            verify(child("volumeFacts").visible)
            verify(!findChild(app,"factLink"))
            compare(child("volumeFacts").rows[0][1],app.size(gib))
            compare(visibleLabels(),["Size:","Device:","Partition type:","UUID:"])
            mouseClick(child("tile0"))
            const changed = JSON.parse(JSON.stringify(devices))
            Object.assign(changed[0].volumes[0],{fsUsed:256*gib,available:172*gib})
            changed[0].volumes[1].mount = ""
            app.drives = changed
            wait(80)
            compare(track.position,0.5)
            mouseClick(child("tile1"))
            verify(!usage.visible)
        }
        function test_solid_selection_on_mounted_partition() {
            const devices = fixture(1, 3)
            const volume = devices[0].volumes[0]
            volume.mount = "/mounted"
            volume.available = volume.size / 4
            volume.fsTotal = volume.size
            volume.fsUsed = volume.size - volume.available
            app.drives = devices
            app.selectDrive(devices[0])
            app.volumeKey = app.volumes[0].key
            wait(100)
            const tile = child("tile0")
            verify(tile.selected)
            const origin = tile.mapToItem(scene, 0, 0)
            const snapshot = grabImage(scene)
            const scale = scene.Screen.devicePixelRatio
            for (let y of [12, 48, 94])
                compare(snapshot.pixel(Math.round((origin.x + 18) * scale), Math.round((origin.y + y) * scale)).toString(),
                        app.palette.highlight.toString())
        }
        function test_only_partition_selection() {
            const disk = fixture(1,1)[0]
            const part = disk.volumes[0]
            const gap = {key:"gap", free:true, size:1048576}
            for (const volumes of [[part],[part,gap],[gap,part],[gap],[]]) {
                app.drives = [Object.assign({},disk,{volumes})]
                app.selectDrive(app.disk)
                const single = volumes.length === 1 && volumes[0] === part
                compare(app.volumeKey, single ? part.key : "")
                compare(child("volumeFacts").visible,single)
                if (volumes.length > 1) {
                    fake.snapshot = app.drives
                    app.refresh()
                    tryCompare(app,"pending","")
                    compare(app.volumeKey,"")
                    app.selectVolume(gap.key)
                    app.refresh()
                    tryCompare(app,"pending","")
                    compare(app.volumeKey,gap.key)
                }
            }
        }
        function test_detach_image_button() {
            const disk = Object.assign(fixture(1,1)[0], {file:"/run/archiso/airootfs.sfs",ro:true})
            app.drives = [disk]
            app.selectDrive(disk)
            const detach = child("detachImage")
            verify(detach.visible && detach.flat)
            compare(detach.symbol, "media-eject")
            compare(detach.hint, "Detach Disk Image")
            verify(!child("ejectDrive").visible)
        }
        function test_detach_image_dialog() {
            const form = child("operation")
            const action = child("apply")
            const start = fake.operations
            const disk = Object.assign(fixture(1,1)[0], {dev:"/dev/loop0", file:"/home/shy/Projects/e.img"})
            app.drives = [disk]
            app.selectDrive(disk)
            waitForRendering(child("detachImage"))
            mouseClick(child("detachImage"))
            tryCompare(form,"opened",true)
            compare(form.title, child("detachImage").hint)
            verify(child("operationIcon").visible)
            compare(child("targetTitle").text,app.ltr("e.img"))
            compare(child("targetSummary").text,app.subtitle(disk))
            compare(child("targetDevice").text,app.ltr(disk.dev))
            compare(child("detachPath").text,app.ltr(disk.file))
            verify(child("detachPath").visible && !child("imagePath").visible)
            verify(action.enabled && action.visible)
            compare(action.icon.name,"media-eject")
            compare(action.text,qsTranslate("OperationDialog","Detach"))
            verify(action.width >= action.implicitWidth - 1)
            mouseClick(child("cancelOperation"))
            tryCompare(form,"visible",false)
            compare(fake.operations,start)

            const name = "תמונה (USB).img.xz"
            const archive = "/home/shy/" + "Work גיבוי/".repeat(10) + name
            const packed = Object.assign({}, disk, {file:"/tmp/#123 (deleted)", archive, ro:true, busy:true})
            packed.volumes = [Object.assign({}, disk.volumes[0], {dev:"/dev/loop0p1", busy:true, mount:"/mnt/data"})]
            app.drives = [packed]
            app.selectDrive(packed)
            waitForRendering(child("detachImage"))
            mouseClick(child("detachImage"))
            tryCompare(form,"opened",true)
            compare(child("targetTitle").text,app.ltr(name))
            compare(child("targetSummary").text,app.subtitle(packed))
            const path = child("detachPath")
            compare(path.text,app.ltr(archive))
            tryVerify(() => path.lineCount > 1 && path.contentWidth <= path.width + 1)
            verify(action.enabled && !findChild(form,"detachInUse"))
            mouseClick(action)
            tryCompare(form,"visible",false)
            compare(fake.operations,start+1)
            compare(fake.last.op,"detach")
            compare(fake.last.disk,packed.id)
            compare(fake.last.token,packed.token)
            verify(fake.last.whole && !fake.last.file)
            finishJob({ok:true})
        }
        function test_detach_unlocked_image() {
            const disk = Object.assign(fixture(1,1)[0], {dev:"/dev/loop0", file:"/tmp/vault.img", busy:true})
            Object.assign(disk.volumes[0], {dev:"/dev/loop0p1", busy:true, encrypted:true,
                unlocked:true, mount:"", cleartext:{id:"mapped", mount:"", fs:"btrfs"}})
            app.drives = [disk]
            app.selectDrive(disk)
            const button = child("detachImage")
            waitForRendering(button)
            mouseClick(button)
            const form = child("operation")
            tryCompare(form,"opened",true)
            verify(!findChild(form,"detachInUse") && !child("toolUnavailable").visible)
            verify(child("apply").enabled)
            mouseClick(child("apply"))
            tryCompare(form,"visible",false)
            compare(fake.last.op,"detach")
            compare(fake.last.disk,disk.id)
            verify(fake.last.whole)
            finishJob({ok:true})
            const system = Object.assign({},disk,{system:true})
            app.drives = [system]
            app.selectDrive(system)
            verify(!button.enabled)
        }
        function test_unselected_partition_map() {
            scene.width = app.implicitWidth
            scene.height = app.implicitHeight
            const disk = fixture(1,3)[0]
            const parts = disk.volumes
            Object.assign(parts[0], {label:"",name:"Microsoft reserved partition",size:16*1048576,fs:"",filesystem:false})
            Object.assign(parts[1], {label:"",name:"Basic data partition",size:3199830000000,fs:"ntfs"})
            Object.assign(parts[2], {label:"",size:741*1048576,fs:"ntfs"})
            parts.forEach((part,i) => part.dev = "/dev/nvme0n1p" + (i+1))
            app.drives = [disk]
            app.selectDrive(disk)
            wait(100)
            verify(child("volumeMap").visible)
            verify(!child("partitionActions").visible && !child("volumeFacts").visible)
            for (let i=0; i<3; ++i) {
                verify(!child("tile"+i).selected)
                verify(!child("partitionTitle"+i).truncated && !child("partitionDetail"+i).truncated)
            }
            verify(child("partitionTitle0").lineCount > 1)
            mouseClick(child("tile1"))
            tryCompare(child("partitionActions"), "visible", true)
            verify(child("volumeFacts").visible)
            const mount = child("primaryVolumeAction")
            const trash = child("deleteVolumeAction")
            compare(trash.iconColor.toString(), "#d84050")
            const settings = child("partitionOptionsButton")
            tryVerify(() => app.rtl ? mount.x < settings.x && settings.x < trash.x
                                    : trash.x < settings.x && settings.x < mount.x)
            mouseClick(child("tile0"))
            verify(!child("partitionTitle0").truncated)
            verify(!mount.visible)
        }
        function test_selection() {
            mouseClick(child("drive1"))
            compare(app.disk.id,"d1")
            verify(!app.vol.key)
            mouseClick(child("tile2"))
            compare(app.vol.key,"d12")
            let m=child("volumeMenu")
            compare(m.items.map(item => item[0]),["partitionSettings","backup","restore","format"])
            m.open();wait(80);verify(m.visible);m.close()
            app.drives=[app.drives[2]]
            compare(app.disk.id,"d2")
        }
        function test_continuous_partition_map() {
            const map = child("volumeMap")
            const frame = child("volumeFrame")
            compare(frame.color.a, 1)
            verify(frame.color !== app.palette.window)
            for (const count of [1, 2, 3, 20]) {
                const devices = fixture(1, count)
                const disk = devices[0]
                disk.volumes[count - 1].size *= 5
                disk.size = (count + 4) * 1024**3 + 64 * 1024**2
                app.drives = devices
                app.selectDrive(disk)
                for (const width of [1001, app.implicitWidth]) {
                    scene.width = width
                    wait(70)
                    compare(frame.width, map.contentWidth)
                    const bar = child("partitionScroll")
                    compare(bar.visible,count === 20)
                    if (bar.visible) {
                        compare(bar.contentItem.height,8)
                        verify(bar.y >= frame.height + 12)
                    }
                    let edge = 2
                    for (let i = 0; i < count; ++i) {
                        const tile = child("tile" + i)
                        const summary = child("partitionSize" + tile.index)
                        verify(summary.visible && summary.text.includes("ext4"))
                        verify(summary.text.includes(app.compactSize(disk.volumes[tile.index].size)))
                        const origin = tile.mapToItem(frame, 0, 0)
                        compare(origin.x, edge)
                        compare(origin.y, 2)
                        compare(tile.height, frame.height - 4)
                        compare(tile.background.width, tile.width)
                        compare(tile.background.topLeftRadius > 0, i === 0)
                        compare(tile.background.topRightRadius > 0, i === count - 1)
                        compare(tile.background.bottomLeftRadius, tile.background.topLeftRadius)
                        compare(tile.background.bottomRightRadius, tile.background.topRightRadius)
                        edge += tile.width
                    }
                    compare(edge, frame.width - 2)
                    compare(map.contentWidth > map.width, count === 20)
                }
            }
        }
        function test_active_format_menus() {
            const driveMenu = child("driveMenu")
            const volumeMenu = child("volumeMenu")
            const d = fixture(1,2)[0]
            Object.assign(d,{busy:true,smart:true,ata:true,file:"/tmp/test.img"})
            Object.assign(d.volumes[0],{busy:true,mount:"/run/media/test"})
            app.drives = [d]
            app.selectDrive(d)
            app.volumeKey = app.volumes[0].key
            wait(60)
            function last(menu, op) {
                compare(menu.items[menu.items.length - 1][0], op)
                return menu.itemAt(menu.count - 1)
            }
            verify(last(driveMenu,"initialize").enabled)
            const caption = qsTranslate("Operations", "Format Disk Image...")
            compare(last(driveMenu,"initialize").text, caption)
            verify(!driveMenu.items.some(a => ["autoclear","benchmark"].includes(a[0])))
            compare(app.openTool("benchmark"), null)
            verify(last(volumeMenu,"format").enabled)
            verify(!driveMenu.items.find(item => item[0] === "restore")[4])
            driveMenu.open()
            tryCompare(driveMenu,"opened",true)
            mouseClick(last(driveMenu,"initialize"))
            const dialog = child("operation")
            tryCompare(dialog,"opened",true)
            verify(dialog.initializing && !findChild(dialog,"apply").enabled)
            compare(dialog.title, caption.slice(0,-3))
            verify(child("confirmQuestion").text.includes("GPT"))
            compare(child("confirmWarning").text, qsTranslate("OperationDialog", "All partitions and files in this disk image will be removed."))
            mouseClick(child("tableNone"))
            verify(child("confirmQuestion").text.includes(qsTranslate("Workspace", "No partition table")))
            compare(app.pending,"")
            dialog.close()
            tryCompare(dialog,"visible",false)
            app.drives = [Object.assign({},d,{ro:true})]
            verify(!last(driveMenu,"initialize").enabled && !last(volumeMenu,"format").enabled)
            app.drives = [Object.assign({},d,{system:true,volumes:[Object.assign({},d.volumes[0],{system:true})]})]
            verify(!last(driveMenu,"initialize").enabled && !last(volumeMenu,"format").enabled)
            app.drives = [Object.assign({}, d, {file:""})]
            compare(last(driveMenu,"initialize").text, qsTranslate("Operations", "Format Drive..."))
            verify(driveMenu.items.some(a => a[0] === "benchmark"))
        }
        function test_delete_partition() {
            scene.width = app.implicitWidth
            scene.height = app.implicitHeight
            const disk = fixture(1, 2)[0]
            const part = disk.volumes[1]
            Object.assign(part, {label:"מסמכים (Fluff Linux)", busy:true, mount:"/media/test"})
            app.drives = [disk]
            app.selectDrive(disk)
            app.volumeKey = part.key
            const dialog = child("operation")
            const remove = child("deleteVolumeAction")
            const apply = findChild(dialog, "apply")
            const yes = findChild(dialog, "confirmYes")
            const no = findChild(dialog, "confirmNo")
            const scroll = findChild(dialog, "dialogScroll")
            verify(remove.enabled)
            mouseClick(remove)
            tryCompare(dialog, "opened", true)
            verify(no.checked && !yes.checked && !apply.enabled)
            verify(!findChild(dialog, "confirmation").visible && !findChild(dialog, "tableGPT").visible)
            verify(!findChild(dialog, "zeroDrive").visible)
            compare(findChild(dialog, "targetTitle").text, part.label)
            compare(findChild(dialog, "targetDevice").text, app.ltr(part.dev))
            verify(findChild(dialog, "targetSummary").visible)
            verify(findChild(dialog, "targetSummary").text.includes(app.size(part.size)))
            verify(findChild(dialog, "confirmQuestion").text.includes(disk.model))
            compare(findChild(dialog, "confirmWarning").text, "All files on this partition will be removed.")
            verify(scroll.contentHeight <= scroll.height)
            compare(apply.text, "Delete")
            compare(apply.icon.name, remove.symbol)
            compare(apply.icon.color, remove.iconColor)
            dialog.perform()
            verify(dialog.visible && !app.pending)
            mouseClick(yes)
            verify(apply.enabled && dialog.visible && !app.pending)
            mouseClick(no)
            verify(!apply.enabled)
            mouseClick(yes)
            mouseClick(findChild(dialog, "cancelOperation"))
            tryCompare(dialog, "visible", false)
            verify(!app.pending)
            mouseClick(remove)
            tryCompare(dialog, "opened", true)
            verify(no.checked && !apply.enabled)
            mouseClick(yes)
            mouseClick(apply)
            compare(fake.last.op, "delete")
            compare(fake.last.key, part.key)
            compare(fake.last.confirm, part.dev)
            verify(!fake.last.whole && fake.last.disk === disk.id && fake.last.token === disk.token)
            finishJob({staleTarget:true})
            tryCompare(dialog, "visible", false)
            tryVerify(() => !app.pending)
        }
        function test_delete_partition_protections() {
            const disk = fixture(1, 1)[0]
            const part = disk.volumes[0]
            for (const flag of ["system","ro","held","container","free"])
                verify(!app.canDeletePartition(disk, Object.assign({}, part, {[flag]:true})))
            verify(!app.canDeletePartition(Object.assign({}, disk, {ro:true}), part))
            Object.assign(part, {label:"",name:"",size:1536 * 1024 ** 2,dev:"/dev/sda1"})
            app.drives = [disk]
            app.selectDrive(disk)
            app.volumeKey = app.volumes[0].key
            app.ask("delete", "Delete Partition")
            const dialog = child("operation")
            tryCompare(dialog, "opened", true)
            const title = findChild(dialog, "targetTitle")
            const device = findChild(dialog, "targetDevice")
            compare(title.text, app.ltr(app.size(part.size)) + " " + app.ltr("ext4") + " Partition")
            verify(!findChild(dialog, "targetSummary").visible)
            compare(device.text, app.ltr(part.dev))
            verify(device.visible && device.y >= title.y + title.height)
            compare(findChild(dialog, "confirmWarning").text, "All files on this partition will be removed.")
            mouseClick(findChild(dialog, "confirmYes"))
            simulate("scan")
            finishJob({drives:[Object.assign({}, disk, {token:"replacement"})]})
            tryCompare(dialog, "visible", false)
            verify(!app.pending)
        }
        function test_unknown_partition_trash() {
            const disk = Object.assign(fixture(1,1)[0], {dev:"/dev/sdb",model:"QEMU HARDDISK",size:48*1024**3})
            const part = Object.assign(disk.volumes[0],{id:"part",dev:"/dev/sdb1",fs:"",filesystem:false,label:"",size:disk.size-2097152})
            app.drives = [disk]
            app.selectDrive(disk)
            const trash = child("deleteVolumeAction")
            tryVerify(() => trash.visible && trash.enabled)
            compare(trash.hint,"Delete Partition")
            const before = fake.operations
            const dialog = child("operation")
            function verifyDeleteOnly() {
                verify(!child("partitionOptionsButton").visible)
                verify(!child("primaryVolumeAction").visible)
                compare(child("volumeMenu").items.length,0)
                app.ask("format","Format Partition")
                verify(!dialog.visible)
            }
            verifyDeleteOnly()
            mouseClick(trash)
            tryCompare(dialog,"opened",true)
            verify(dialog.deleting && !dialog.whole && child("confirmNo").checked)
            compare(child("targetDevice").text,app.ltr(part.dev))
            mouseClick(child("cancelOperation"))
            tryCompare(dialog,"visible",false)
            const raw = Object.assign({},part,{id:disk.id,key:disk.id,number:0,dev:disk.dev,size:disk.size})
            const whole = Object.assign({},disk,{table:"",volumes:[raw]})
            app.drives = [whole]
            app.selectDrive(whole)
            app.selectVolume(raw.key)
            tryVerify(() => trash.visible && trash.enabled)
            compare(trash.hint,"Format Drive")
            verifyDeleteOnly()
            compare(child("partitionTitle0").text,"No partition table")
            compare(child("partitionSize0").text,app.size(whole.size))
            verify(!child("volumeFacts").rows.some(row => row[0] === "Partition type:" && row[1]))
            mouseClick(trash)
            tryCompare(dialog,"opened",true)
            verify(dialog.whole && dialog.initializing && child("confirmNo").checked)
            verify(!child("apply").enabled)
            compare(child("targetDevice").text,app.ltr(disk.dev))
            mouseClick(child("cancelOperation"))
            tryCompare(dialog,"visible",false)
            compare(fake.operations,before)
            for (const change of [{system:true},{ro:true},{held:true},{file:"disk.img"},{optical:true},{backing:"/other"}]) {
                app.drives = [Object.assign({},whole,change)]
                verify(!trash.visible)
            }
        }
        function test_whole_filesystem_trash() {
            const disk = Object.assign(fixture(1,1)[0], {table:"",mediaType:"usb"})
            const v = {id:disk.id,key:disk.id,number:0,filesystem:true,fs:"iso9660",
                       label:"Installer",size:disk.size,dev:disk.dev}
            disk.volumes = [v]
            app.drives = [disk]
            app.selectDrive(disk)
            app.volumeKey = v.key
            const trash = child("deleteVolumeAction")
            verify(trash.visible && trash.enabled)
            compare(trash.hint,"Format Drive")
            const before = fake.operations
            mouseClick(trash)
            const dialog = child("operation")
            tryCompare(dialog,"opened",true)
            verify(dialog.whole && dialog.initializing && child("confirmNo").checked)
            verify(!child("apply").enabled)
            mouseClick(child("cancelOperation"))
            tryCompare(dialog,"visible",false)
            compare(fake.operations,before)
            for (const change of [{system:true},{ro:true},{file:"disk.iso"},{optical:true},
                                   {table:"gpt"},{backing:"/other"}]) {
                app.drives = [Object.assign({},disk,change)]
                verify(!trash.visible)
            }
        }
        function test_empty_hybrid_gpt() {
            const disk = Object.assign(fixture(1,1)[0], {table:"gpt", mediaType:"usb",
                fs:"iso9660", label:"Fluff Linux Server", size:15669919744, emptyGpt:"original"})
            disk.volumes = [{id:disk.id,key:"gap",free:true,offset:1048576,size:14942*1048576}]
            app.drives = [disk]
            app.selectDrive(disk)
            tryCompare(child("partitionTitle0"),"text","Free space")
            verify(!app.vol.key)
            mouseClick(child("tile0"))
            compare(child("partitionSize0").text, app.size(disk.volumes[0].size))
            verify(child("partitionSize0").visible && !child("volumeFacts").visible)
            verify(!child("partitionUsage").visible)
            verify(!child("deleteVolumeAction").visible && !child("partitionOptionsButton").visible)
            const button = child("primaryVolumeAction")
            verify(button.visible && button.enabled)
            compare(button.hint, "Create Partition")
            const before = fake.operations
            mouseClick(button)
            const dialog = child("operation")
            tryCompare(dialog,"opened",true)
            verify(!dialog.whole && dialog.creating)
            verify(child("apply").enabled)
            mouseClick(child("cancelOperation"))
            tryCompare(dialog,"visible",false)
            compare(fake.operations,before)
        }
        function test_format_drive() {
            scene.width = app.implicitWidth
            scene.height = app.implicitHeight
            const dialog = child("operation")
            const scroll = findChild(dialog, "dialogScroll")
            const apply = findChild(dialog, "apply")
            const confirm = findChild(dialog, "confirmation")
            const zero = findChild(dialog, "zeroDrive")
            const help = findChild(dialog, "zeroDriveHelp")
            const cancel = findChild(dialog, "cancelOperation")
            const yes = findChild(dialog, "confirmYes")
            const no = findChild(dialog, "confirmNo")
            app.ask("initialize", "Format Drive", true)
            tryCompare(dialog, "opened", true)
            // Automatic inventory scans may run while the dialog is open.
            const previous = fake.operations
            verify(no.checked && !apply.enabled)
            compare(findChild(dialog, "confirmWarning").text, "All partitions and files on this drive will be removed.")
            verify(help.visible && !help.truncated && !zero.checked)
            compare(zero.Accessible.description, help.text)
            verify(!help.text.includes("\n"), "Let the overwrite hint wrap at the available width")
            const initialHeight = dialog.height
            mouseClick(yes)
            verify(yes.checked && apply.enabled)
            mouseClick(no)
            verify(no.checked && !apply.enabled && dialog.visible)
            mouseClick(yes)
            mouseClick(findChild(dialog,"tableMBR"))
            verify(no.checked && !apply.enabled)
            mouseClick(yes)
            mouseClick(zero)
            verify(no.checked && !apply.enabled)
            verify(help.visible && zero.checked)
            compare(dialog.height, initialHeight)
            mouseClick(yes)
            mouseClick(cancel)
            tryCompare(dialog, "visible", false)
            compare(fake.operations, previous)
            for (const [name, kind] of [["MBR","dos"], ["None","empty"], ["GPT","gpt"]]) {
                app.ask("initialize", "Format Drive", true)
                tryCompare(dialog, "opened", true)
                compare(findChild(dialog, "targetTitle").text, app.title(app.disk))
                const summary = findChild(dialog, "targetSummary")
                const device = findChild(dialog, "targetDevice")
                compare(device.text, app.ltr(app.disk.dev))
                compare(device.x, summary.x)
                verify(device.y >= summary.y + summary.height)
                const gpt = findChild(dialog, "tableGPT")
                verify(gpt.checked)
                compare(gpt.text, "GPT (Default)")
                verify(!zero.checked && no.checked && !apply.enabled && !confirm.visible)
                compare(apply.text, "Format")
                const choice = findChild(dialog, "table" + name)
                if (choice !== gpt) compare(choice.text, name)
                mouseClick(choice)
                verify(choice.checked)
                if (name === "MBR") mouseClick(zero)
                wait(60)
                verify(scroll.contentHeight <= scroll.height)
                compare(app.pending, "")
                verify(choice.visible && device.visible && !confirm.visible)
                const question = findChild(dialog, "confirmQuestion")
                verify(question.visible && question.text.includes(name === "None" ? "partition table" : name))
                verify(!question.text.includes("(Default)"))
                verify(!apply.enabled)
                mouseClick(yes)
                verify(apply.enabled && dialog.visible && choice.checked)
                compare(app.pending, "")
                mouseClick(apply)
                compare(fake.last.op, "initialize")
                compare(fake.last.kind, kind)
                compare(fake.last.erase, name === "MBR")
                compare(fake.last.confirm, app.disk.dev)
                verify(fake.last.whole && fake.last.disk === app.disk.id && fake.last.token === app.disk.token)
                finishJob({staleTarget:true})
                tryCompare(dialog, "visible", false)
            }
        }
        function test_partition_units() {
            const dialog = child("operation")
            const unit = findChild(dialog,"partitionUnit")
            const size = findChild(dialog,"partitionMiB")
            const slider = findChild(dialog,"partitionSlider")
            const apply = findChild(dialog,"apply")
            const loc = Qt.locale()
            loc.numberOptions = Locale.OmitGroupSeparator
            const number = (value, digits=0) => value.toLocaleString(loc,"f",digits)
            for (const [limit, count] of [[1023,1],[1024,2],[1048575,2],[1048576,3],[4194303,3]]) {
                const disk = fixture(1,1)[0]
                disk.size = limit * 1048576
                Object.assign(disk.volumes[0], {free:true, key:"gap", dev:"", size:disk.size, fs:"", label:"", filesystem:false})
                app.drives = [disk]
                app.selectDrive(disk)
                app.volumeKey = app.volumes[0].key
                app.ask("create","Create Partition")
                tryCompare(dialog,"opened",true)
                compare(unit.count,count)
                compare(unit.enabled,count > 1)
                compare(unit.currentText,"MiB")
                compare(slider.value,limit)
                unit.currentIndex = count-1
                compare(slider.value,limit)
                verify(apply.enabled)
                if (limit === 4194303) break
                dialog.close()
                tryCompare(dialog,"visible",false)
            }
            compare(unit.currentText,"TiB")
            size.text = number(1.5,1)
            compare(slider.value,1572864)
            const trackWidth = slider.width
            unit.forceActiveFocus()
            keyClick(Qt.Key_Up)
            tryCompare(unit,"currentIndex",1)
            compare(size.text,number(1536))
            compare(slider.value,1572864)
            compare(slider.width,trackWidth)
            size.text = number(8)
            compare(slider.value,8192)
            size.text = number(4)
            compare(slider.value,4096)
            size.text = number(4096)
            verify(!apply.enabled)
            verify(dialog.formatIssue.includes("GiB"))
            unit.currentIndex = 0
            for (const mib of [1, 511, 1023, 14942, 1048577, 4194303]) {
                size.text = number(mib)
                for (const index of [1,2,0]) {
                    unit.currentIndex = index
                    compare(slider.value,mib)
                    verify(apply.enabled)
                }
                compare(size.text,number(mib))
            }
            unit.currentIndex = 2
            mouseClick(slider,slider.mirrored ? slider.width-1 : 1,slider.height/2)
            compare(slider.value,1)
            compare(size.text,number(0.000001,6))
            size.text = number(1.25,2)
            compare(slider.value,1310720)
            mouseClick(apply)
            compare(fake.last.mib,1310720)
            finishJob({staleTarget:true})
            tryCompare(dialog,"visible",false)
        }
        function test_created_selection_data() {
            return ["same", "delayed", "away", "back", "manual", "replacement", "failed"]
                .map(mode => ({tag:mode, mode:mode}))
        }
        function test_created_selection(data) {
            const mode = data.mode
            const result = "/org/freedesktop/UDisks2/block_devices/test0p2"
            const before = fixture(2,3)
            const drive = before[0]
            drive.sequence = "123"
            const after = JSON.parse(JSON.stringify(before))
            after[0].token = "new-layout"
            if (mode === "replacement") after[0].sequence = "456"
            Object.assign(after[0].volumes[1],{id:result,key:result})
            drive.volumes[1] = {key:"gap",free:true,size:1024**3}
            app.drives = before
            app.selectDrive(drive)
            app.selectVolume("gap")
            verify(app.submit({op:"create",disk:drive.id,token:drive.token,key:"gap"},"Create Partition"))
            if (mode === "away" || mode === "back") app.selectDrive(before[1])
            if (mode === "back") app.selectDrive(drive)
            const delayed = mode === "delayed" || mode === "manual"
            fake.snapshot = delayed ? before : after
            finishJob(mode === "failed" ? {error:"Creation failed"} : {volume:result})
            tryCompare(app,"pending","")
            if (delayed) {
                compare(app.volumeKey,"gap")
                if (mode === "manual") mouseClick(child("tile0"))
                fake.snapshot = after
                app.refresh()
                tryCompare(app,"pending","")
            }
            compare(app.disk.id,mode === "away" ? "d1" : "d0")
            const selected = mode === "same" || mode === "delayed"
            compare(app.volumeKey,selected ? result : mode === "manual" ? "d00" : "")
            if (selected) {
                tryVerify(() => child("tile1").selected && child("volumeFacts").visible)
                app.selectVolume("d00")
                app.refresh()
                tryCompare(app,"pending","")
                compare(app.volumeKey,"d00")
            }
            child("statusBanner").visible = false
        }
        function test_create_partition() {
            scene.width = app.implicitWidth
            scene.height = app.implicitHeight
            const disk = fixture(1,1)[0]
            Object.assign(disk, {mediaType:"usb", size:4*1024**4, fat32Max:4294967295*512,
                fat32Min:33*1024**2, btrfsMin:109*1024**2})
            Object.assign(disk.volumes[0], {free:true, key:"gap", dev:"", size:disk.size-512,
                fs:"", label:"", filesystem:false})
            app.drives = [disk]
            app.selectDrive(disk)
            app.volumeKey = app.volumes[0].key
            const dialog = child("operation")
            const control = name => findChild(dialog,name)
            app.ask("create","Create Partition")
            tryCompare(dialog,"opened",true)
            const slider = control("partitionSlider")
            verify(slider.background.activeControl !== "ticks")
            const size = control("partitionMiB")
            const picker = control("filesystem")
            const apply = control("apply")
            compare(control("targetDevice").text,app.ltr(disk.dev))
            verify(!control("confirmation").visible && !control("confirmWarning").visible)
            verify(!control("confirmYes").visible && !control("confirmNo").visible)
            verify(!control("zeroDrive").visible && !control("zeroDriveHelp").visible)
            compare(slider.to,4194303)
            compare(slider.value,slider.to)
            compare(picker.currentText,"exFAT")
            verify(apply.enabled)
            mouseClick(slider,slider.width/2,slider.height/2)
            verify(slider.value > 1 && slider.value < slider.to)
            compare(Number.fromLocaleString(Qt.locale(),size.text),slider.value)
            verify(apply.enabled)
            size.text = "32768"
            compare(picker.currentText,"FAT32")
            size.text = "32769"
            compare(picker.currentText,"exFAT")
            verify(picker.indexOfValue("vfat") >= 0)
            size.text = "32768"
            compare(picker.currentText,"FAT32")
            size.text = "8192"
            compare(slider.value,8192)
            compare(picker.currentText,"FAT32")
            mouseClick(picker)
            verifyFormatHeadings(picker,["Linux filesystems","Cross-platform filesystems","Windows Filesystem","Other"])
            const options = picker.popup.contentItem
            const option = i => findChild(options.itemAtIndex(i),"filesystemOption")
            for (const i of [3,0,9,7,5,3]) {
                options.positionViewAtIndex(i,ListView.Contain)
                mouseMove(option(i),option(i).width/2,option(i).height/2)
                tryCompare(option(i),"highlighted",true)
                compare(picker.highlightedIndex,i)
                compare(picker.currentValue,"vfat")
                for (let j = 0; j < picker.count; ++j)
                    compare(option(j).highlighted,j === i)
            }
            keyClick(Qt.Key_Down)
            compare(picker.valueAt(picker.highlightedIndex),"ext2")
            keyClick(Qt.Key_Escape)
            tryCompare(picker.popup,"visible",false)
            compare(picker.currentValue,"vfat")
            verify(control("allocationPreview").text.includes(app.size(8192*1024**2)))
            verify(control("allocationPreview").text.includes("remaining"))
            size.forceActiveFocus()
            size.selectAll()
            keyClick(Qt.Key_4)
            keyClick(Qt.Key_0)
            compare(slider.value,40)
            verify(picker.indexOfValue("btrfs") < 0)
            setEncryptionPassword(dialog)
            verify(dialog.formatIssue.includes("FAT32"))
            for (const invalid of ["","0","4194304"]) {
                size.text = invalid
                verify(!apply.enabled && !dialog.validSize)
            }
            size.text = "8192"
            compare(dialog.formatIssue,"")
            picker.currentIndex = picker.indexOfValue("vfat")
            picker.activated(picker.currentIndex)
            size.text = "65536"
            compare(picker.currentText,"FAT32")
            picker.currentIndex = picker.indexOfValue("ext4")
            picker.activated(picker.currentIndex)
            size.text = "3000000"
            compare(picker.currentValue,"ext4")
            size.text = "8192"
            control("volumeLabel").text = "Projects"
            wait(100)
            verify(apply.enabled)
            mouseClick(apply)
            compare(fake.last.op,"create")
            verify(!("erase" in fake.last))
            compare(fake.last.mib,8192)
            compare(fake.last.label,"Projects")
            compare(fake.last.kind,"ext4")
            compare(fake.last.confirm,disk.dev)
            compare(fake.last.key,"gap")
            verify(fake.last.encrypt && !fake.last.whole)
            finishJob({staleTarget:true})
            tryCompare(dialog,"visible",false)
        }
        function test_gpt_label_fallback() {
            const disk = fixture(1,1)[0]
            const v = disk.volumes[0]
            Object.assign(v,{label:"",name:"nvme-pcie-1",dev:"/dev/nvme0n1p1"})
            v.fstab = {source:"/dev/disk/by-partlabel/"+v.name,dir:"/mnt/"+v.name,
                       options:"rw,nofail",type:"ext4"}
            const dialog = openSettingsFor(disk)
            choosePartitionTool("label")
            const label = child("volumeLabel")
            const apply = child("apply")
            compare(label.text,"")
            compare(label.placeholderText,v.name)
            verify(!apply.enabled)
            label.text = "x".repeat(37)
            verify(!!dialog.inputIssue && !apply.enabled)
            label.text = "Projects"
            verify(child("confirmWarning").text.includes(app.ltr("/mnt/Projects")))
            child("confirmYes").click()
            verify(apply.enabled)
            apply.click()
            compare(fake.last.mountPoint,"/mnt/Projects")
            compare(fake.last.label,"Projects")
            finishJob({staleTarget:true})
            tryCompare(dialog,"visible",false)
            delete v.fstab
            v.name = "Work גיבוי (2027)"
            for (const [table, old, expected] of [
                ["gpt","",v.name],["gpt","Data","Filesystem Label"],["dos","","Filesystem Label"]
            ]) {
                disk.table = table
                v.label = old
                openSettingsFor(disk)
                choosePartitionTool("label")
                compare(label.text,old)
                compare(label.placeholderText,expected)
                verify(!apply.enabled)
                label.text = "USB גיבוי"
                verify(apply.enabled)
                label.selectAll()
                compare(label.selectedText,label.text)
                label.text = old
                verify(!apply.enabled)
                dialog.close()
                tryCompare(dialog,"visible",false)
            }
        }
        function test_label_mount_path() {
            const disk = fixture(1,2)[0]
            disk.vendor = "SanDisk"
            const v = disk.volumes[0]
            const yes = child("confirmYes")
            const apply = child("apply")
            const label = child("volumeLabel")
            const warning = child("confirmWarning")
            disk.volumes[1].label = "Archive"
            app.mountNames = ["test","backup","backup2","sandisk"]
            for (const [old, point, next, expected] of [
                ["TEST","/mnt/TEST","BACKUP","/mnt/BACKUP3"],
                ["TEST","/mnt/TEST2","Archive","/mnt/Archive2"],
                ["TEST","/mnt/TEST","","/mnt/sandisk2"],
                ["TEST","/mnt/TEST","Work גיבוי","/mnt/Work גיבוי"],
                ["TEST","/mnt/Keep","New","/mnt/Keep"],
                ["TEST","/srv/TEST","New","/srv/TEST"]
            ]) {
                v.label = old
                v.fstab = {source:"LABEL="+old,type:"ext4",dir:point,options:"rw,nofail"}
                const dialog = openSettingsFor(disk)
                choosePartitionTool("label")
                label.text = next
                verify(yes.visible && warning.visible && child("confirmNo").checked)
                yes.click()
                verify(apply.enabled)
                label.text = "Revised"
                verify(!apply.enabled && child("confirmNo").checked)
                label.text = next
                verify(warning.text.includes(app.ltr(point)))
                verify(warning.text.includes(app.ltr(expected)),warning.text + " expected " + expected)
                compare(warning.text.includes("will change"),point !== expected)
                verify(!apply.enabled)
                yes.click()
                verify(apply.enabled)
                apply.click()
                compare(fake.last.mountPoint,expected)
                compare(fake.last.label,next)
                finishJob({staleTarget:true})
                tryCompare(dialog,"visible",false)
            }
            app.mountNames = []
            v.fstab = Object.assign({},v.fstab,{multiple:true})
            const dialog = openSettingsFor(disk)
            choosePartitionTool("label")
            label.text = "Test 2"
            verify(!!dialog.inputIssue && !apply.enabled)
        }
        function test_label_confirmation_conditions() {
            const apply = child("apply")
            for (const [source, options, prompt] of [
                ["UUID=123","defaults",false], ["UUID="+fixture(1,1)[0].volumes[0].uuid,"defaults",true], ["PARTUUID=123","defaults",false],
                ["/dev/mapper/test","defaults",false], ["LABEL=TEST","rw,noauto",false],
                ["LABEL=TEST","noauto,x-systemd.automount",true],
                ["/dev/disk/by-label/TEST","rw,nofail",true], ["","",false]
            ]) {
                const disk = fixture(1,1)[0]
                const v = disk.volumes[0]
                v.label = "TEST"
                if (source) v.fstab = {source:source, type:"auto",dir:"/mnt/TEST",options:options}
                const dialog = openSettingsFor(disk)
                choosePartitionTool("label")
                child("volumeLabel").text = "BACKUP"
                compare(child("confirmYes").visible,prompt)
                compare(child("confirmNo").visible,prompt)
                compare(child("confirmWarning").visible,prompt)
                compare(apply.enabled,!prompt)
                if (prompt) child("confirmYes").click()
                apply.click()
                compare(fake.last.confirm,v.dev)
                compare(fake.last.mountPoint,source ? (prompt ? "/mnt/BACKUP" : "/mnt/TEST") : undefined)
                finishJob({staleTarget:true})
                tryCompare(dialog,"visible",false)
            }
        }
        function test_mount_flag_edits() {
            const disk = fixture(1,1)[0]
            const v = disk.volumes[0]
            const internal = "x-flufflinux-drives,X-flufflinux-drives.uuid="+v.uuid+",x-parent=test,x-systemd.requires=/dev/mapper/luks-test"
            const first = {source:"UUID="+v.uuid,dir:"/mnt/Work",type:"auto",options:"nodev,noatime,"+internal}
            const second = {source:"UUID="+v.uuid,dir:"/mnt/Other",type:"ext4",options:"rw,nofail"}
            v.fstab = {multiple:true,entries:[first,second]}
            const dialog = openSettingsFor(disk)
            choosePartitionTool("fstab")
            const toggle=child("mountFlagsDisclosure")
            const flags=child("mountFlags")
            const apply=child("apply")
            verify(toggle.visible && !toggle.checked && !flags.visible && !apply.enabled)
            waitForRendering(toggle,500)
            mouseClick(toggle)
            tryCompare(flags,"visible",true)
            compare(flags.text,"nodev,noatime")
            verify(!apply.enabled)
            for (const invalid of ["noauto","rw, nodev","rw,,noexec","rw,","rw,\nnoexec","x-flufflinux-drives"]) {
                flags.text=invalid
                verify(!!dialog.inputIssue && !apply.enabled,invalid)
            }
            flags.text="rw,context=Workארכיון,noexec"
            flags.forceActiveFocus()
            flags.cursorPosition=0
            keyClick(Qt.Key_Right)
            compare(flags.cursorPosition,1)
            flags.select(3,flags.text.indexOf(",noexec"))
            compare(flags.selectedText,"context=Workארכיון")
            keyClick(Qt.Key_Delete)
            compare(flags.text,"rw,,noexec")
            verify(!apply.enabled)
            flags.text="nodev,noatime"
            verify(!apply.enabled && !dialog.inputIssue)
            flags.text="nodev,noexec"
            for (let i=0;i<20;++i) {
                toggle.click()
                compare(flags.visible,toggle.checked)
                verify(apply.enabled)
                compare(flags.text,"nodev,noexec")
            }
            const entry=child("savedMount")
            for (const i of [1,0]) {
                entry.currentIndex=i
                entry.activated(i)
                verify(!toggle.checked && !apply.enabled)
                toggle.click()
                compare(flags.text,i ? "rw,nofail" : "nodev,noatime")
            }
            flags.text="nodev,noexec"
            toggle.click()
            apply.click()
            compare(fake.last.options,"nodev,noexec,"+internal)
            compare(fake.last.mountEntry,first)
            finishJob({staleTarget:true})
            tryCompare(dialog,"visible",false)
        }
        function test_create_mount_flags() {
            const disk = fixture(1,1)[0]
            const common = "nosuid,nodev,nofail,x-gvfs-show"
            const btrfs = "compress=zstd:3,noatime,nossd,"+common
            disk.autoMountFlags={standard:common,btrfs:btrfs}
            disk.btrfsMin=109*1024**2
            const gap=disk.volumes[0]
            Object.assign(gap,{free:true,key:"gap",dev:"",fs:"",label:"",filesystem:false})
            app.drives=[disk]
            app.selectDrive(disk)
            app.volumeKey=gap.key
            app.ask("create","Create Partition")
            const dialog=child("operation")
            tryCompare(dialog,"opened",true)
            const toggle=child("mountFlagsDisclosure")
            const flags=child("mountFlags")
            const apply=child("apply")
            const fs=child("filesystem")
            const autoMount=child("autoMount")
            for (const kind of ["ext4","btrfs"]) {
                fs.currentIndex=fs.indexOfValue(kind)
                fs.activated(fs.currentIndex)
                verify(autoMount.visible && autoMount.checked)
                verify(!toggle.visible && !flags.visible && apply.enabled)
                autoMount.click()
                verify(!toggle.visible && !flags.visible && apply.enabled)
                autoMount.click()
                verify(!toggle.visible && !flags.visible && apply.enabled)
            }
            apply.click()
            compare(fake.last.autoMount,true)
            verify(!("mountFlags" in fake.last))
            finishJob({staleTarget:true})
            tryCompare(dialog,"visible",false)
        }
        function test_mount_options() {
            const disk = fixture(1,2)[0]
            const v = disk.volumes[0]
            disk.vendor = "SanDisk"
            disk.model = "Cruzer Blade"
            v.label = "EFI"
            v.partUuid = "abcd-1234"
            v.modelSource = "/dev/disk/by-id/usb-SanDisk_Cruzer_Blade_12345-0:0-part1"
            v.mountLinks = [v.modelSource,"/dev/disk/by-path/usb-TEST-part1"]
            app.mountNames = ["sandisk"]
            const dialog = openSettingsFor(disk)
            choosePartitionTool("fstab")
            const automatic = child("autoMount")
            const editor = child("mountEditor")
            const point = child("mountPoint")
            const apply = child("apply")
            const yes = child("confirmYes")
            verify(!automatic.checked && !point.visible && !apply.enabled)
            mouseClick(automatic)
            waitForRendering(point,500)
            verify(point.visible && !findChild(dialog,"mountSource"))
            compare(editor.source,"UUID="+v.uuid)
            compare(point.model, ["/mnt/EFI","/mnt/sandisk2","/mnt/cruzerblade","/mnt/"+v.uuid])
            compare(point.currentText,"/mnt/EFI")
            compare(point.model[1],"/mnt/sandisk2")
            verify(apply.enabled && !yes.visible && !child("confirmNo").visible)
            point.currentIndex = 1
            verify(apply.enabled)
            for (let i=0;i<40;i++) {
                automatic.click()
                automatic.click()
                point.currentIndex = i % point.count
                compare(editor.source,"UUID="+v.uuid)
                verify(apply.enabled && !yes.visible)
            }
            point.currentIndex = 0
            apply.click()
            compare(fake.last.confirm,v.dev)
            compare(fake.last.op,"fstab")
            compare(fake.last.mountSource,"UUID="+v.uuid)
            compare(fake.last.mountType,"auto")
            compare(fake.last.options,"nosuid,nodev,nofail,x-gvfs-show")
            compare(fake.last.label,"/mnt/EFI")
            finishJob({staleTarget:true})
            tryCompare(dialog,"visible",false)
            v.fstab = {source:"UUID="+v.uuid,type:"ext4",dir:"/mnt/Keep",options:"rw,nofail,custom=1"}
            openSettingsFor(disk)
            choosePartitionTool("fstab")
            verify(automatic.checked && !apply.enabled)
            compare(point.currentText,"/mnt/Keep")
            compare(editor.source,v.fstab.source)
            mouseClick(automatic)
            verify(!point.visible && !yes.visible && apply.enabled)
            apply.click()
            compare(fake.last.confirm,v.dev)
            compare(fake.last.options,"rw,nofail,custom=1,noauto")
            compare(fake.last.label,"/mnt/Keep")
            finishJob({staleTarget:true})
            tryCompare(dialog,"visible",false)
            app.mountNames = []
        }
        function test_mount_model_names() {
            const link = "/dev/disk/by-id/usb-SanDisk_Cruzer_Blade_12345-0:0-part1"
            for (const [model,expected] of [
                [" Cruzer\tBlade / Pro\\\x00 ", "CruzerBladePro"],
                ["דיסק 2\u00a0SSD-1.0", "דיסק2SSD-1.0"],
                [" ./. ", "SanDisk"]
            ]) {
                const disk = fixture(1,1)[0]
                Object.assign(disk,{model:model,vendor:"SanDisk"})
                Object.assign(disk.volumes[0],{label:"",modelSource:link})
                const dialog = openSettingsFor(disk)
                choosePartitionTool("fstab")
                child("autoMount").click()
                verify(child("mountPoint").model.includes("/mnt/"+expected.toLowerCase()))
                compare(child("mountEditor").source,"UUID="+disk.volumes[0].uuid)
                compare(disk.model,model)
                dialog.close()
                tryCompare(dialog,"visible",false)
            }
        }
        function test_mount_manufacturer_and_model() {
            const marker = "X-flufflinux-drives.manufacturer"
            app.mountNames = []
            for (const serial of ["12345","67890"]) {
                const disk = fixture(1,1)[0]
                Object.assign(disk,{vendor:"SanDisk",model:"Cruzer Blade",serial:serial})
                const link = "/dev/disk/by-id/usb-SanDisk_Cruzer_Blade_"+serial+"-0:0-part1"
                const v = disk.volumes[0]
                Object.assign(v,{label:"",modelSource:link})
                const dialog = openSettingsFor(disk)
                choosePartitionTool("fstab")
                child("autoMount").click()
                const editor = child("mountEditor")
                const point = child("mountPoint")
                const folder = serial === "12345" ? "cruzerblade" : "cruzerblade2"
                compare(point.currentText,"/mnt/sandisk")
                verify(editor.options.split(",").includes(marker))
                point.currentIndex = point.model.indexOf("/mnt/"+folder)
                compare(editor.source,"UUID="+v.uuid)
                compare(point.currentText,"/mnt/"+folder)
                child("apply").click()
                compare(fake.last.mountSource,"UUID="+v.uuid)
                compare(fake.last.label,"/mnt/"+folder)
                verify(!fake.last.options.split(",").includes(marker))
                v.fstab = {source:fake.last.mountSource,dir:fake.last.label,type:"auto",options:fake.last.options}
                app.mountNames = app.mountNames.concat([folder])
                finishJob({staleTarget:true})
                tryCompare(dialog,"visible",false)
                openSettingsFor(disk)
                choosePartitionTool("fstab")
                compare(point.currentText,v.fstab.dir)
                compare(editor.source,"UUID="+v.uuid)
                verify(!child("apply").enabled)
                point.currentIndex = point.model.indexOf("/mnt/sandisk")
                verify(child("apply").enabled)
                child("apply").click()
                compare(fake.last.mountSource,"UUID="+v.uuid)
                compare(fake.last.label,"/mnt/sandisk")
                verify(fake.last.options.split(",").includes(marker))
                finishJob({staleTarget:true})
                tryCompare(dialog,"visible",false)
            }
            app.mountNames = []
        }
        function test_mount_reuses_current_path() {
            const disk = fixture(1,1)[0]
            Object.assign(disk,{vendor:"QEMU",model:"QEMU HARDDISK"})
            const v = disk.volumes[0]
            const link = "/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi1-part1"
            Object.assign(v,{label:"",modelSource:link,fs:"btrfs"})
            const maker = "/mnt/qemu"
            const model = "/mnt/qemuharddisk"
            const uuid = "/mnt/" + v.uuid
            for (const [dir, label, expected] of [
                [maker,"",[maker,model,uuid]],
                [maker+"2","",[maker+"2",model,uuid]],
                [model,"",[model,maker,uuid]],
                [uuid,"",[uuid,maker,model]],
                ["/mnt/Archive","Archive",["/mnt/Archive",maker,model,uuid]],
                ["","",[maker+"2",model,uuid]]
            ]) {
                app.mountNames = dir === maker+"2" ? ["qemu","qemu2"] : [dir ? dir.slice(5).toLowerCase() : "qemu"]
                v.label = label
                v.mount = dir
                v.fstab = dir ? {dir:dir,source:label ? "LABEL="+label : dir === uuid ? "UUID="+v.uuid : link,
                    type:"auto",options:dir.startsWith(maker) && dir !== model ? "nofail,X-flufflinux-drives.manufacturer" : "nofail"} : null
                const dialog = openSettingsFor(disk)
                choosePartitionTool("fstab")
                if (!dir) child("autoMount").click()
                compare(child("mountPoint").model,expected)
                compare(child("mountPoint").currentText,expected[0])
                compare(child("apply").enabled,!dir || v.fstab.source !== "UUID="+v.uuid)
                dialog.close()
                tryCompare(dialog,"visible",false)
            }
            app.mountNames = []
        }
        function test_mount_priority() {
            const link = "/dev/disk/by-id/usb-SanDisk_Cruzer_Blade_12345-0:0-part1"
            const uuid = "UUID="+fixture(1,1)[0].volumes[0].uuid
            app.mountNames = ["sandisk","sandisk2"]
            for (const [label, model, expected, dir] of [
                ["Archive",link,uuid,"/mnt/Archive"],
                ["",link,uuid,"/mnt/sandisk3"],
                ["Data 1",link,uuid,"/mnt/Data 12"],
                ["","",uuid,"/mnt/sandisk3"]
            ]) {
                const disk = fixture(1,2)[0]
                disk.vendor = "SanDisk"
                disk.model = "Cruzer Blade"
                Object.assign(disk.volumes[0],{label:label,modelSource:model,name:"GPT-only"})
                const dialog = openSettingsFor(disk)
                choosePartitionTool("fstab")
                child("autoMount").click()
                const paths = child("mountPoint").model
                compare(paths[paths.length-1],"/mnt/"+disk.volumes[0].uuid)
                compare(child("mountEditor").source,expected)
                compare(child("mountPoint").currentText,dir)
                child("apply").click()
                compare(fake.last.mountSource,expected)
                finishJob({staleTarget:true})
                tryCompare(dialog,"visible",false)
            }
            app.mountNames = []
        }
        function test_duplicate_mount_options() {
            const label = "Work ארכיון"
            const disk = fixture(1,2)[0]
            const v = disk.volumes[0]
            v.label = label
            v.modelSource = "/dev/disk/by-id/usb-SanDisk_Drive_54321-part1"
            disk.volumes[1].label = label
            disk.volumes[1].uuid = "different"
            app.mountNames = Array.from({length:50}, (_,i)=>label.toLowerCase()+(i+1))
            for (const saved of [null,"LABEL="+label,v.modelSource,"UUID="+v.uuid,"/dev/mapper/luks-test"]) {
                v.fstab = saved ? {source:saved,dir:"/mnt/"+label+"2",type:"ext4",options:"rw,nofail"} : null
                const dialog = openSettingsFor(disk)
                choosePartitionTool("fstab")
                if (!saved) child("autoMount").click()
                const point = child("mountPoint")
                const editor = child("mountEditor")
                const source = "UUID="+v.uuid
                compare(point.currentText,"/mnt/"+label+(saved ? "2" : "51"))
                for (let n=0;n<100;n++) {
                    point.currentIndex=n%point.count
                    compare(editor.source,source)
                }
                point.currentIndex=0
                const apply = child("apply")
                compare(apply.enabled,saved !== source)
                if (apply.enabled) {
                    apply.click()
                    compare(fake.last.mountSource,source)
                    compare(fake.last.label,"/mnt/"+label+(saved ? "2" : "51"))
                    finishJob({staleTarget:true})
                } else dialog.close()
                tryCompare(dialog,"visible",false)
            }
            app.mountNames = []
        }
        function test_multiple_mount_options() {
            const disk = fixture(1,2)[0]
            const v = disk.volumes[0]
            const first = {source:"/dev/disk/by-partlabel/nvme-pcie-1",dir:"/mnt/nvme-pcie-1",type:"auto",options:"nosuid,nodev,nofail,x-gvfs-show"}
            const second = {source:"/dev/nvme1n1p1",dir:"/mnt/nvme1n1p1",type:"ext4",options:"rw,nofail,noauto"}
            Object.assign(v,{dev:second.source, label:"", partUuid:"abcd-1234", mount:second.dir, mounts:[second.dir,first.dir],
                            mountLinks:[first.source,"/dev/disk/by-path/pci-0000:01:00.0-nvme-1-part1"],
                            fstab:{multiple:true,entries:[first,second]}})
            const dialog = openSettingsFor(disk)
            choosePartitionTool("fstab")
            const entry = child("savedMount")
            const automatic = child("autoMount")
            const point = child("mountPoint")
            const editor = child("mountEditor")
            const apply = child("apply")
            function select(i) {
                entry.currentIndex = i
                entry.activated(i)
            }
            verify(entry.visible && !dialog.inputIssue && !apply.enabled)
            compare(entry.currentText,second.dir)
            for (let i=0;i<30;++i) {
                verify(!automatic.checked && !point.visible && !apply.enabled)
                automatic.click()
                compare(point.currentText,second.dir)
                compare(editor.source,"UUID="+v.uuid)
                verify(apply.enabled)
                select(0)
                verify(automatic.checked && apply.enabled)
                compare(point.currentText, first.dir)
                compare(editor.source,"UUID="+v.uuid)
                if (i<29) select(1)
            }
            automatic.click()
            apply.click()
            compare(fake.last.mountEntry,first)
            compare(fake.last.mountSource,"UUID="+v.uuid)
            compare(fake.last.label,first.dir)
            compare(fake.last.options,first.options+",noauto")
            finishJob({staleTarget:true})
            tryCompare(dialog,"visible",false)
            openSettingsFor(disk)
            choosePartitionTool("fstab")
            compare(entry.currentText,second.dir)
            automatic.click()
            point.currentIndex = point.model.indexOf("/mnt/"+v.uuid)
            const next = point.currentText
            verify(next !== first.dir && next !== second.dir && apply.enabled)
            apply.click()
            compare(fake.last.mountEntry,second)
            compare(fake.last.mountSource,"UUID="+v.uuid)
            compare(fake.last.mountType,"ext4")
            compare(fake.last.options,"rw,nofail")
            compare(fake.last.label,next)
            finishJob({staleTarget:true})
            tryCompare(dialog,"visible",false)
        }
        function test_auto_mount_create_naming() {
            app.mountNames = ["samsung","ssd990pro","ssd990pro2","projects"]
            for (const [vendor,model,folder,byMaker] of [
                ["Samsung","SSD 990 PRO","/mnt/samsung2",true],
                ["","QEMU HARDDISK","/mnt/qemu",true],
                ["","SSD990PRO","/mnt/ssd990pro3",false],
                ["","","",false] // UUID assigned after formatting
            ]) {
                const disk = fixture(1,1)[0]
                Object.assign(disk,{vendor,model,btrfsMin:109*1024**2})
                const gap = disk.volumes[0]
                Object.assign(gap,{free:true,key:"gap",dev:"",fs:"",label:"",filesystem:false})
                app.drives = [disk]
                app.selectDrive(disk)
                app.volumeKey = gap.key
                app.ask("create","Create Partition")
                const dialog = child("operation")
                tryCompare(dialog,"opened",true)
                const check = child("autoMount")
                const mount = child("mountEditor")
                const name = child("volumeLabel")
                verify(check.visible && check.checked)
                verify(!findChild(dialog,"autoMountNaming") && !child("mountPoint").visible)
                compare(mount.directory,folder)
                compare(mount.useManufacturer,byMaker)
                const initialHeight = dialog.height
                name.text = "Projects"
                compare(mount.directory,"/mnt/Projects2")
                verify(!mount.useManufacturer)
                name.text = "Work ארכיון"
                wait(60)
                compare(dialog.height,initialHeight)
                compare(mount.directory,"/mnt/Work ארכיון")
                name.text = ""
                check.click()
                verify(!mount.active)
                check.click()
                verify(mount.active && !child("mountPoint").visible)
                child("apply").click()
                verify(fake.last.autoMount)
                compare(fake.last.mountPoint,folder)
                compare(fake.last.mountByManufacturer,byMaker)
                compare(fake.last.mountSource,"uuid")
                finishJob({staleTarget:true})
                tryCompare(dialog,"visible",false)
            }
            app.mountNames = []
        }
        function test_auto_mount_create() {
            scene.width = app.implicitWidth
            scene.height = app.implicitHeight
            const disk = fixture(1,2)[0]
            const gap = disk.volumes[0]
            Object.assign(gap,{free:true,key:"gap",dev:"",fs:"",label:"",filesystem:false})
            disk.volumes[1].label = "EFI"
            disk.model = "SAMSUNG SSD"
            disk.btrfsMin = 109*1024**2
            app.drives = [disk]
            app.mountNames = ["samsung","samsung2"]
            app.selectDrive(disk)
            app.volumeKey = gap.key
            const dialog = child("operation")
            app.ask("create","Create Partition")
            tryCompare(dialog,"opened",true)
            const check = child("autoMount")
            const point = child("mountPoint")
            const name = child("volumeLabel")
            const fs = child("filesystem")
            compare(fs.currentValue,"btrfs")
            verify(check.visible && check.checked)
            const mount = child("mountEditor")
            verify(!point.visible)
            compare(mount.directory,"/mnt/samsung3")
            name.text = "efi"
            compare(mount.directory,"/mnt/efi2")
            name.text = "Projects (ארכיון)"
            compare(mount.directory,"/mnt/Projects (ארכיון)")
            for (const kind of ["ext4","vfat","ext4","btrfs"]) {
                fs.currentIndex = fs.indexOfValue(kind)
                fs.activated(fs.currentIndex)
                compare(check.visible,kind!=="vfat")
                verify(!point.visible)
            }
            mouseClick(check)
            verify(!point.visible)
            mouseClick(check)
            name.text = "Projects"
            wait(100)
            verify(!point.visible)
            mouseClick(child("apply"))
            verify(fake.last.autoMount)
            compare(fake.last.mountPoint,"/mnt/Projects")
            compare(fake.last.mountSource,"uuid")
            compare(fake.last.label,"Projects")
            finishJob({staleTarget:true})
            tryCompare(dialog,"visible",false)
            app.mountNames = []
        }
        function test_mount_point_pairs() {
            const disk = fixture(1,1)[0]
            Object.assign(disk,{vendor:"SanDisk",model:"Cruzer Blade"})
            const v = disk.volumes[0]
            Object.assign(v,{label:"Work ארכיון",modelSource:"/dev/disk/by-id/usb-SanDisk_12345-part1"})
            app.mountNames = ["work ארכיון","sandisk",v.uuid.toLowerCase()]
            const mapper = "/dev/mapper/luks-test"
            for (const [dir,expected] of [
                ["/mnt/Work ארכיון2","LABEL="+v.label],
                ["/mnt/sandisk2",v.modelSource],
                ["/mnt/cruzerblade",v.modelSource],
                ["/mnt/"+v.uuid+"2","UUID="+v.uuid],
                ["/mnt/Work ארכיון2",mapper]
            ]) {
                if (expected === mapper)
                    v.fstab = {dir:"/mnt/Private",source:mapper,type:"ext4",options:"nofail"}
                const dialog = openSettingsFor(disk)
                choosePartitionTool("fstab")
                if (!v.fstab) child("autoMount").click()
                const point = child("mountPoint")
                const index = point.model.indexOf(dir)
                verify(index >= 0)
                waitForRendering(point,500)
                mouseClick(point)
                tryCompare(point.popup,"opened",true)
                mouseClick(point.popup.contentItem.itemAtIndex(index))
                tryCompare(point.popup,"visible",false)
                compare(point.currentText,dir)
                compare(point.displayText,app.ltr(dir))
                child("apply").click()
                compare(fake.last.label,dir)
                compare(fake.last.mountSource,"UUID="+v.uuid)
                finishJob({staleTarget:true})
                tryCompare(dialog,"visible",false)
            }
            app.mountNames = []
        }
        function test_btrfs_mount_defaults() {
            const dialog = child("operation")
            const options = findChild(dialog,"mountEditor")
            const base = "compress=zstd:3,noatime"
            for (const [flags, encrypted, saved] of [
                [base,false,""], [base + ",nossd",false,""], [base + ",nossd",true,""],
                [base,true,"subvol=projects,ro,noauto"], ["",false,""]
            ]) {
                const disk = fixture(1,1)[0]
                const part = disk.volumes[0]
                const fs = {fs:flags ? "btrfs" : "ext4",mountDefaults:flags,filesystem:true,
                    uuid:"test-volume",dev:"/dev/test1",key:"fs",id:"fs",token:"fs-token"}
                if (saved) fs.fstab = {dir:"/mnt/Projects",options:saved}
                if (encrypted) Object.assign(part,{encrypted:true,unlocked:true,cleartext:fs})
                else Object.assign(part,fs)
                app.drives = [disk]
                app.selectDrive(disk)
                app.volumeKey = app.volumes[0].key
                app.ask("fstab","Edit Mount Options")
                tryCompare(dialog,"opened",true)
                compare(options.options,saved || (flags ? flags + "," : "") + "nosuid,nodev,nofail,x-gvfs-show")
                dialog.close()
                tryCompare(dialog,"visible",false)
            }
        }
        function verifyFormatHeadings(picker, expected) {
            tryCompare(picker.popup,"opened",true)
            const list = picker.popup.contentItem
            // The original model can have every category even when the style
            // discards all of them. Inspect the rendered headings in row order.
            waitForRendering(list,500)
            captureBounds.parent = list.Window.window.contentItem
            const headings = []
            for (let i = 0; i < picker.count; ++i) {
                list.positionViewAtIndex(i,ListView.Contain)
                const row = list.itemAtIndex(i)
                const label = findChild(row,"filesystemHeading")
                if (!label.visible) continue
                verify(label.width > 0 && label.height > 0)
                const pos = label.mapToItem(list,0,0)
                verify(pos.y >= 0 && pos.y + label.height <= list.height, label.text)
                // A blank space reserved for the heading must fail too.
                waitForRendering(list,500)
                const image = grabImage(captureBounds)
                const center = label.mapToItem(captureBounds,0,label.height / 2)
                const scale = scene.Screen.devicePixelRatio
                const x = Math.round(center.x * scale)
                const y = Math.round(center.y * scale)
                const background = image.pixel(x,y).toString()
                let painted = false
                for (let dx = 1; dx < label.width * scale && !painted; ++dx)
                    painted = image.pixel(x + dx,y).toString() !== background
                verify(painted, "Blank heading: " + label.text)
                headings.push(label.text)
            }
            list.positionViewAtIndex(picker.highlightedIndex,ListView.Contain)
            compare(headings,expected)
        }
        function test_filesystem_groups() {
            const dialog = child("operation")
            const picker = findChild(dialog,"filesystem")
            const original = app.formats
            try {
                app.ask("format","Format Partition")
                tryCompare(dialog,"opened",true)
                const codes = ["btrfs","ext4","xfs","ext3","ext2","vfat","exfat","ntfs","swap","empty"]
                compare(picker.count,codes.length)
                const categories = []
                for (let i = 0; i < codes.length; ++i) {
                    compare(picker.valueAt(i),codes[i])
                    const group = picker.model.get(i).category
                    if (group !== categories[categories.length-1]) categories.push(group)
                }
                compare(categories,["Linux filesystems","Cross-platform filesystems","Windows Filesystem","Other"])
                picker.forceActiveFocus()
                keyClick(Qt.Key_Space)
                verifyFormatHeadings(picker,categories)
                for (let i = 1; i < codes.length; ++i) {
                    keyClick(Qt.Key_Down)
                    compare(picker.valueAt(picker.highlightedIndex),codes[i])
                }
                keyClick(Qt.Key_Escape)
                tryCompare(picker.popup,"visible",false)
                compare(picker.currentValue,"btrfs")
                mouseClick(picker)
                tryCompare(picker.popup,"opened",true)
                const ntfs = findChild(picker.popup.contentItem.itemAtIndex(7),"filesystemOption")
                mouseMove(ntfs,ntfs.width/2,ntfs.height/2)
                tryCompare(ntfs,"highlighted",true)
                compare(picker.currentValue,"btrfs")
                keyClick(Qt.Key_Return)
                tryCompare(picker.popup,"visible",false)
                compare(picker.currentValue,"ntfs")
                dialog.close()
                tryCompare(dialog,"visible",false)

                app.formats = ["empty","exfat","ext4"]
                app.ask("format","Format Partition")
                tryCompare(dialog,"opened",true)
                compare(picker.count,3)
                compare(picker.currentValue,"ext4")
                compare(picker.valueAt(1),"exfat")
                compare(picker.valueAt(2),"empty")
                mouseClick(picker)
                verifyFormatHeadings(picker,["Linux filesystems","Cross-platform filesystems","Other"])
                const list = picker.popup.contentItem
                mouseClick(findChild(list.itemAtIndex(1),"filesystemHeading"))
                verify(picker.popup.opened)
                compare(picker.currentValue,"ext4")
                mouseClick(findChild(list.itemAtIndex(1),"filesystemOption"))
                tryCompare(picker.popup,"visible",false)
                compare(picker.currentValue,"exfat")
                dialog.close()
                tryCompare(dialog,"visible",false)
            } finally {
                picker.popup.close()
                app.formats = original
            }
        }
        function test_partition_format_defaults() {
            const dialog = child("operation")
            const picker = findChild(dialog,"filesystem")
            const max = 4294967295 * 512
            const cutoff = 32 * 1024**3
            for (const [media, size, expected, drive] of [
                ["ssd", 1024**3, "BTRFS"], ["hdd", 4*1024**4, "BTRFS"],
                ["usb", 8*1024**3, "FAT32"], ["sd", max, "exFAT"],
                ["usb", cutoff - 512, "FAT32"], ["sd", cutoff, "FAT32"],
                ["usb", cutoff + 512, "exFAT"], ["ssd", cutoff + 512, "BTRFS"],
                ["usb_hdd", max + 512, "exFAT"], ["removable", 4*1024**4, "exFAT"],
                ["ssd", max, "exFAT", {bus:"usb"}], ["ssd", max, "exFAT", {removable:true}],
                ["usb_hdd", 4*1024**4, "exFAT", {fat32Max:max*8, fat32Min:67584*4096}],
                ["sd", 16*1024**2, "FAT"], ["hdd", 64*1024**2, "ext4"]
            ]) {
                const disk = fixture(1,1)[0]
                Object.assign(disk, {mediaType:media, btrfsMin:109*1024**2, fat32Min:67584*512, fat32Max:max, size:8*1024**4}, drive || {})
                Object.assign(disk.volumes[0], {size:size, label:"", busy:true})
                app.drives = [disk]
                app.selectDrive(disk)
                app.volumeKey = app.volumes[0].key
                app.ask("format","Format Partition")
                tryCompare(dialog, "opened", true)
                compare(picker.currentText, expected, media)
                compare(picker.indexOfValue("vfat") < 0, size > disk.fat32Max)
                verify(findChild(dialog,"confirmQuestion").text.includes(expected))
                verify(!findChild(dialog,"targetSummary").visible)
                compare(findChild(dialog,"targetTitle").text, app.partitionTitle(app.vol))
                verify(findChild(dialog,"confirmNo").checked)
                dialog.close()
                tryCompare(dialog, "visible", false)
            }
        }
        function setEncryptionPassword(dialog) {
            const editor = dialog.encryptionDialog
            mouseClick(findChild(dialog, "encrypt"))
            tryCompare(editor, "opened", true)
            const control = name => findChild(editor.contentItem, name)
            control("enable").click()
            compare(control("password").checked, dialog.portable)
            control("password").click()
            wait(50)
            const first = control("first")
            const eye = control("firstEye")
            verify(eye.x >= first.width - first.rightPadding && eye.x + eye.width <= first.width)
            control("first").text = "test"
            control("second").text = "mismatch"
            verify(!control("apply").enabled)
            control("second").text = "test"
            verify(control("apply").enabled)
            control("apply").click()
            tryCompare(editor, "visible", false)
            compare(editor.mode,"password")
            compare(control("first").text, "")
            compare(control("second").text, "")
        }
        function test_encryption_recovery_layout() {
            const dialog = child("operation").encryptionDialog
            const field = name => findChild(dialog.contentItem, name)
            const instructions = field("recoveryInstructions")
            const spacing = instructions.font.letterSpacing
            function checkFit() {
                const view = field("encryptionFields")
                const saved = field("saved")
                tryVerify(() => saved.visible && saved.height > 0
                          && saved.mapToItem(view, 0, saved.height).y <= view.height
                          && view.contentHeight <= view.height)
                tryCompare(view, "gutter", 0)
                compare(view.contentY, 0)
                tryCompare(instructions, "lineCount", 2)
                verify(!instructions.truncated && instructions.contentWidth <= instructions.width)
                verify(dialog.width <= app.width - 24)
                tryCompare(dialog.dialogWindow, "height", Math.ceil(dialog.height))
            }
            try {
                for (const [w,h] of [[1280,800], [1280,730], [app.implicitWidth,app.implicitHeight]]) {
                    scene.width = w
                    scene.height = h
                    wait(60)
                    dialog.configure(false)
                    tryCompare(dialog, "opened", true)
                    field("enable").click()
                    tryCompare(dialog.dialogWindow, "width", dialog.expandedWidth)
                    checkFit()
                    if (h === 800) {
                        // Exercise wider font metrics even on a machine with a narrow default font.
                        const initialWidth = dialog.width
                        instructions.font.letterSpacing = spacing + 1.5
                        tryVerify(() => dialog.width > initialWidth)
                        checkFit()
                        instructions.font.letterSpacing = spacing
                        tryCompare(dialog, "width", initialWidth)
                    }
                    field("saved").click()
                    field("apply").click()
                    tryCompare(dialog, "visible", false)
                    dialog.configure(false)
                    tryCompare(dialog, "opened", true)
                    field("saveDialog").accepted()
                    tryVerify(() => field("saveStatus").visible)
                    wait(60)
                    checkFit()
                    dialog.clearSettings()
                    tryCompare(dialog, "visible", false)
                }
            } finally {
                instructions.font.letterSpacing = spacing
                dialog.clearSettings()
            }
        }
        function test_disk_image_encryption_default() {
            const disk = fixture(1,2)[0]
            disk.file = "/tmp/Projects.img"
            const dialog = child("operation")
            const editor = dialog.encryptionDialog
            const control = name => findChild(editor.contentItem, name)
            for (const op of ["format", "encrypt", "create"]) {
                if (op === "create")
                    Object.assign(disk.volumes[0], {free:true, filesystem:false, dev:"", fs:"", label:""})
                app.drives = [disk]
                app.selectDrive(disk)
                app.selectVolume(disk.volumes[0].key)
                if (op === "encrypt") {
                    openSettingsFor(disk)
                    choosePartitionTool("encrypt")
                } else {
                    app.ask(op, op === "create" ? "Create Partition" : "Format Partition")
                }
                tryCompare(dialog,"opened",true)
                mouseClick(findChild(dialog,"encrypt"))
                tryCompare(editor,"opened",true)
                if (op !== "encrypt") control("enable").click()
                verify(control("password").checked && control("first").visible)
                verify(control("tpm").enabled && !control("tpm").checked)
                compare(control("recovery").text, "")
                control("tpm").click()
                verify(control("recovery").length > 0)
                editor.reject()
                tryCompare(editor,"visible",false)
                dialog.close()
                tryCompare(dialog,"visible",false)
            }
        }
        function test_partition_encryption_tpm() {
            scene.width = app.implicitWidth
            scene.height = app.implicitHeight
            const dialog = child("operation")
            const editor = dialog.encryptionDialog
            const control = name => findChild(editor.contentItem, name)
            app.ask("format","Format Partition")
            tryCompare(dialog,"opened",true)
            const option = findChild(dialog,"encrypt")
            const state = findChild(option,"encryptionState")
            const padlock = findChild(option,"padlockIcon")
            const erase = findChild(dialog,"zeroDrive")
            tryVerify(() => option.mapToItem(erase,0,option.height).y <= 0)
            compare(state.text,"Off")
            compare(option.text,"")
            compare(option.Accessible.name,"Encryption: Off")
            compare(padlock.unlocked,true)
            compare(state.color,option.palette.buttonText)
            verify(!state.font.bold)
            mouseClick(findChild(dialog,"confirmYes"))
            mouseClick(option)
            tryCompare(editor,"opened",true)
            control("enable").click()
            verify(control("tpm").checked && !control("apply").enabled)
            verify(editor.height <= scene.height && editor.width <= scene.width)
            control("saved").click()
            control("apply").click()
            tryCompare(editor,"visible",false)
            compare(state.text,"On")
            compare(padlock.unlocked,false)
            compare(state.color,app.ink.readable(Qt.color("#27ae60"), option.palette.button))
            if (option.palette.button.hslLightness >= 0.5)
                verify(contrast(state.color, option.palette.button) >= 4.5)
            verify(state.font.bold)
            compare(option.text,"")
            compare(option.Accessible.name,"Encryption: On (TPM)")
            verify(findChild(dialog,"confirmNo").checked)
            mouseClick(option)
            tryCompare(editor,"opened",true)
            control("enable").click()
            editor.reject()
            tryCompare(editor,"visible",false)
            compare(editor.mode,"tpm")
            mouseClick(findChild(dialog,"confirmYes"))
            mouseClick(findChild(dialog,"apply"))
            compare(fake.last.encryptionMode,"tpm")
            compare(fake.last.newPassword, fake.newRecoveryKey())
            finishJob({staleTarget:true})
            tryCompare(dialog,"visible",false)
            compare(editor.key,"")
        }
        function test_encryption_target_removed() {
            const dialog = child("operation")
            app.ask("create","Create Partition")
            tryCompare(dialog,"opened",true)
            const editor = dialog.encryptionDialog
            mouseClick(findChild(dialog,"encrypt"))
            tryCompare(editor,"opened",true)
            findChild(editor.contentItem,"enable").click()
            const recovery = findChild(editor.contentItem,"recovery")
            verify(recovery.length > 0)
            simulate("scan")
            finishJob({drives:[]})
            tryCompare(dialog,"visible",false)
            tryCompare(editor,"visible",false)
            compare(recovery.text,"")
            compare(editor.key,"")
        }
        function test_partition_format_limits() {
            const disk = fixture(1,1)[0]
            Object.assign(disk, {mediaType:"usb", fat32Min:33*1024**2, fat32Max:4294967295*512})
            Object.assign(disk.volumes[0], {size:40*1024**2, label:"Long previous label"})
            app.drives = [disk]
            app.selectDrive(disk)
            app.volumeKey = app.volumes[0].key
            const dialog = child("operation")
            app.ask("format","Format Partition")
            tryCompare(dialog,"opened",true)
            const picker = findChild(dialog,"filesystem")
            compare(picker.currentText,"FAT32")
            verify(dialog.formatIssue.includes("11"))
            findChild(dialog,"volumeLabel").text = "FILES"
            compare(dialog.formatIssue,"")
            setEncryptionPassword(dialog)
            verify(dialog.formatIssue.includes("FAT32"))
            picker.currentIndex = picker.indexOfValue("exfat")
            compare(dialog.formatIssue,"")
            simulate("scan")
            finishJob({drives:[disk], formats:app.formats.slice()})
            compare(picker.currentText,"exFAT")
        }
        function test_partition_format_options() {
            scene.width = app.implicitWidth
            scene.height = app.implicitHeight
            const dialog = child("operation")
            app.ask("format","Format Partition")
            tryCompare(dialog,"opened",true)
            const picker = findChild(dialog,"filesystem")
            const yes = findChild(dialog,"confirmYes")
            const no = findChild(dialog,"confirmNo")
            const apply = findChild(dialog,"apply")
            const erase = findChild(dialog,"zeroDrive")
            const encrypt = findChild(dialog,"encrypt")
            const field = findChild(dialog,"volumeLabel")
            verify(erase.visible && findChild(dialog,"zeroDriveHelp").visible)
            compare(findChild(dialog,"targetTitle").text, app.vol.label)
            compare(findChild(dialog,"targetDevice").text, app.ltr(app.vol.dev))
            compare(findChild(dialog,"confirmWarning").text, "All files on this partition will be removed.")
            compare(field.text, app.vol.label)
            verify(no.checked && !apply.enabled)
            mouseClick(yes)
            verify(apply.enabled && !app.pending)
            field.text = "PROJECTS"
            verify(no.checked && !apply.enabled)
            mouseClick(yes)
            mouseClick(erase)
            verify(no.checked && !apply.enabled)
            mouseClick(yes)
            picker.currentIndex = picker.indexOfValue("exfat")
            verify(no.checked && !apply.enabled)
            compare(picker.currentText, "exFAT")
            setEncryptionPassword(dialog)
            mouseClick(yes)
            verify(apply.enabled)
            picker.currentIndex = picker.indexOfValue("empty")
            tryVerify(()=>!field.visible && !encrypt.visible && !dialog.encrypting)
            compare(dialog.encryptionDialog.key, "")
            compare(findChild(dialog,"passphrase").text,"")
            compare(findChild(dialog,"repeat").text,"")
            verify(no.checked && !apply.enabled)
            picker.currentIndex = picker.indexOfValue("exfat")
            wait(80)
            mouseClick(yes)
            mouseClick(apply)
            compare(fake.last.op, "format")
            compare(fake.last.key, app.vol.key)
            compare(fake.last.confirm, app.vol.dev)
            compare(fake.last.kind, "exfat")
            compare(fake.last.label, "PROJECTS")
            verify(fake.last.erase && !fake.last.encrypt && !fake.last.whole)
            finishJob({staleTarget:true})
            tryCompare(dialog,"visible",false)
        }
        function test_confirmation_and_bidi(){
            scene.width = app.implicitWidth
            scene.height = app.implicitHeight
            app.ask("format","Format Partition")
            let dialog=child("operation")
            tryCompare(dialog,"opened",true)
            let button=findChild(dialog,"apply")
            let yes=findChild(dialog,"confirmYes")
            verify(!findChild(dialog,"confirmation").visible)
            let name=findChild(dialog,"volumeLabel")
            verify(!button.enabled)
            name.forceActiveFocus()
            name.text="מסמכים (Fluff Linux) 23"
            name.select(8,19)
            compare(name.selectedText,"Fluff Linux")
            name.deselect()
            name.cursorPosition=12
            keyClick(Qt.Key_Left)
            compare(name.cursorPosition,13)
            keyClick(Qt.Key_Right,Qt.ShiftModifier)
            compare(name.selectedText,"f")
            mouseClick(yes)
            verify(button.enabled)
            setEncryptionPassword(dialog)
            verify(!button.enabled)
            wait(60)
            const scroll = findChild(dialog,"dialogScroll")
            verify(scroll.contentHeight <= scroll.height)
            mouseClick(yes)
            verify(button.enabled)
            verify(findChild(dialog,"confirmQuestion").text.includes("LUKS2"))
            mouseClick(button)
            verify(fake.last.encrypt && fake.last.encryptionMode === "password")
            compare(fake.last.newPassword, "test")
            compare(fake.last.repeat, "test")
            finishJob({staleTarget:true})
            tryCompare(dialog,"visible",false)
            compare(dialog.encryptionDialog.key, "")
            tryVerify(()=>!app.pending)
            app.ask("resize","Resize Partition")
            tryCompare(dialog,"opened",true)
            const field = findChild(dialog,"confirmation")
            verify(!field.visible && !button.enabled)
            mouseClick(child("confirmYes"))
            verify(!button.enabled)
        }
        function test_sizes_and_actions(){
            scene.width = app.implicitWidth; scene.height = app.implicitHeight
            wait(60)
            for (let op of ["format","create","attach","resize","fstab","passphrase","restore","newImage","type","flags","label","ownership","delete","initialize","crypttab"]){
                app.ask(op,op)
                let dialog=child("operation")
                wait(20)
                verify(dialog.width<=scene.width && dialog.height<=scene.height,op)
                let apply=findChild(dialog,"apply")
                verify(apply.visible,op)
                dialog.close()
            }
        }
        function test_wheel_and_touch(){
            app.drives=fixture(40,20)
            scene.height=450
            wait(100)
            let list=child("driveList")
            tryCompare(list,"count",40)
            let map=child("volumeMap")
            let details=child("details")
            mouseWheel(list,50,50,0,-120)
            tryVerify(()=>list.contentY>0,1200,"vertical list wheel")
            const startX = map.contentX
            // The partition map always starts at physical offset zero.
            const direction = -1
            mouseWheel(map,75,45,direction*120,0)
            tryVerify(()=>Math.abs(map.contentX-startX)>0,1200,"horizontal wheel")
            wait(60)
            for(let i=0;i<8;i++) mouseWheel(map,75,45,0,-15)
            tryVerify(()=>details.contentY>0,1200,"handoff to vertical details")
            let touch=touchEvent(scene)
            wait(350)
            let before=list.contentY
            touch.press(0,list,45,260).commit()
            for (let y=240;y>50;y-=20){touch.move(0,list,45,y).commit();wait(15)}
            touch.release(0,list,45,50).commit()
            verify(list.contentY>before,"native touch drag")
            for(let i=0;i<16;i++) mouseWheel(map,75,45,direction*1200,0)
            wait(550)
            verify(map.contentX>=-1 && map.contentX<=map.contentWidth-map.width+1)
            verify(list.contentY<=list.contentHeight-list.height+1)
            for(let i=0;i<18;i++) mouseWheel(list,40,50,0,1200)
            wait(350)
            verify(list.contentY>=-1)
        }
    }
}
