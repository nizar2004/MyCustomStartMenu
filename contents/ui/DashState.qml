pragma Singleton
import QtQuick
import QtQml.Models
import org.kde.plasma.plasma5support as P5Support
import org.kde.plasma.private.mpris as Mpris
import org.kde.plasma.private.kicker as Kicker
import "js/Utils.js" as Utils

QtObject {
    id: state

    // ------------------------------------------------------------------
    // System data
    // ------------------------------------------------------------------
    property var sys: ({
        cpu: 0, mem: 0, memUsed: 0, memTotal: 0, swap: 0, swapTotal: 0,
        disk: 0, diskUsed: 0, diskTotal: 0,
        down: 0, up: 0, uptime: 0, temp: 0, battery: -1
    })
    property var _prevCpu: null
    property var _prevNet: null
    property real _prevTime: 0

    // ------------------------------------------------------------------
    // Apps data — the native Kickoff model stack
    // (org.kde.plasma.private.kicker — the same C++ models the KDE
    // application launcher uses, backed by KSycoca)
    // ------------------------------------------------------------------
    // Benefits over the old scanapps.sh pipeline: correct XDG precedence and
    // dedupe by menuId, locale-collated sorting, localized names/icons, and
    // live updates when applications are installed or removed.
    property var appList: []
    property var pinnedIds: []
    property var otherFavUrls: []
    property bool favsLoaded: false

    readonly property ListModel appsModel: ListModel {}

    // favorites store for the launcher internals — kept in sync with our
    // klauncherrc pins so no kactivitymanagerd dependency is introduced
    readonly property Kicker.SimpleFavoritesModel kickerFavorites: Kicker.SimpleFavoritesModel {}

    // Kickoff's composite model. With showAllApps it collects every
    // application from the category tree into ONE flat, sorted, menuId-deduped
    // list and prepends it as a child group marked with the description
    // "KICKER_ALL_MODEL" — that child is what this widget lists.
    readonly property Kicker.RootModel kickerRoot: Kicker.RootModel {
        autoPopulate: true
        favoritesModel: state.kickerFavorites
        showAllApps: true
        showAllAppsCategorized: false
        showRecentApps: false
        showRecentDocs: false
        showRecentFolders: false
        showPowerSession: false
        appNameFormat: 0          // NameOnly
        // inline handlers are connected before componentComplete, so they
        // catch the initial autoPopulate refresh (a Connections object
        // declared alongside would be created too late and miss it).
        // modelReset fires on EVERY refresh (ksycoca change) even when the
        // row count stays the same.
        onModelReset: Qt.callLater(state.findAllAppsModel)
        onCountChanged: Qt.callLater(state.findAllAppsModel)
    }

    // the flat all-apps child model inside kickerRoot (recreated by Plasma on
    // every ksycoca change, so it is re-discovered on count changes)
    property var kickerAll: null
    // harvested rows: [{id, name, icon, description, path, row}] — `row` is
    // the index in kickerAll, kept for the native trigger() launch path
    property var kickerRows: []

    function findAllAppsModel() {
        for (var i = 0; i < kickerRoot.count; i++) {
            var child = kickerRoot.modelForRow(i);
            if (child && child.description === "KICKER_ALL_MODEL") {
                if (kickerAll !== child) {
                    kickerAll = child;
                    // NOTE: DelegateModel.items fills SYNCHRONOUSLY when the
                    // model is set at creation, and its countChanged signal
                    // never fires in practice on Qt 6.8 — so the harvester is
                    // (re)created per child-model instance and harvested right
                    // away. A fresh child model instance arrives on every
                    // ksycoca refresh, which makes this cover all updates.
                    if (kickerHarvester) { kickerHarvester.destroy(); }
                    kickerHarvester = kickerHarvesterComp.createObject(state, { model: child });
                    harvestKickerApps(kickerHarvester);
                }
                return;
            }
        }
        if (kickerAll !== null) {
            kickerAll = null;
            if (kickerHarvester) { kickerHarvester.destroy(); kickerHarvester = null; }
        }
    }

    // DelegateModelGroup.items.get(i).model is the canonical QML way to read
    // rows of any QAbstractItemModel (role access without a ListView)
    property var kickerHarvester: null
    readonly property Component kickerHarvesterComp: Component {
        DelegateModel {}
    }

    function harvestKickerApps(harv) {
        if (!kickerAll || !harv || harv !== kickerHarvester) { return; }
        var n = harv.items.count;
        if (n === 0) { return; }   // transient empty pass during a model reset
        var rows = [];
        for (var i = 0; i < n; i++) {
            var md = harv.items.get(i).model;
            var favId = String(md.favoriteId || "");
            if (favId === "") { continue; }
            var id = favId.indexOf("applications:") === 0 ? favId.slice(13) : favId;
            var url = String(md.url || "");
            var path = url.replace(/^file:\/\//, "");
            try { path = decodeURIComponent(path); } catch (e) {}
            var icon = String(md.decoration || "");
            if (icon === "") { icon = "application-x-executable"; }
            if (icon.charAt(0) === "/") { icon = "file://" + icon; }
            rows.push({
                id: id,
                name: String(md.display || ""),
                icon: icon,
                description: String(md.description || ""),
                path: path,
                row: i
            });
        }
        kickerRows = rows;
        mergeAppMeta();
    }

    onPinnedIdsChanged: {
        // mirror the pins into the native favorites model
        var favs = [];
        for (var i = 0; i < pinnedIds.length; i++) {
            var id = pinnedIds[i];
            if (!/\.desktop$/.test(id)) { id = id + ".desktop"; }
            favs.push("applications:" + id);
        }
        kickerFavorites.favorites = favs;
    }

    // ------------------------------------------------------------------
    // KRunner search — the same engine the native application launcher uses
    // ------------------------------------------------------------------
    // With the "services" + "systemsettings" runners a search finds regular
    // apps AND settings modules ("fonts" → Fonts, "mouse" → Mouse, …) exactly
    // like Kickoff. Matches stream in asynchronously; AppsTab polls
    // harvestRunnerMatches() (cheap — a couple dozen rows) while searching.
    property string runnerQuery: ""
    property var runnerMatches: []     // [{id, krunnerIdx, name, icon, subtext, category}]

    readonly property Kicker.RunnerModel runnerModel: Kicker.RunnerModel {
        query: state.runnerQuery
        runners: ["services", "systemsettings"]
        mergeResults: true
    }

    property var runnerMatchesModel: null     // the merged matches model
    property var _runnerDm: null
    readonly property Component _runnerDmComp: Component { DelegateModel {} }

    function syncRunnerMatches() {
        if (runnerMatchesModel === null && runnerModel.count > 0) {
            runnerMatchesModel = runnerModel.modelForRow(0);
            _runnerDm = _runnerDmComp.createObject(state, { model: runnerMatchesModel });
        }
        harvestRunnerMatches();
    }

    function harvestRunnerMatches() {
        if (runnerQuery === "") { runnerMatches = []; return; }
        if (runnerMatchesModel === null) { syncRunnerMatches(); if (runnerMatchesModel === null) { return; } }
        var n = _runnerDm.items.count;
        var out = [];
        for (var i = 0; i < n; i++) {
            var md = _runnerDm.items.get(i).model;
            out.push({
                id: "krunner:" + i,
                krunnerIdx: i,
                name: String(md.display || ""),
                icon: String(md.decoration || ""),
                subtext: String(md.subtext || ""),
                category: String(md.category || "")
            });
        }
        runnerMatches = out;
    }

    // run a KRunner match (settings module, app, …) through KRunner itself
    function triggerRunner(idx) {
        if (runnerMatchesModel && idx >= 0) {
            runnerMatchesModel.trigger(idx, "", {});
        }
        requestClose();
    }

    onRunnerQueryChanged: syncRunnerMatches()

    signal requestClose()
    signal resetView()

    // shared media player model (used by Media tab + mini control)
    readonly property Mpris.Mpris2Model mpris: Mpris.Mpris2Model {}

    // static system info (os, kernel, cpu, user…)
    property var sysInfo: ({})

    // ------------------------------------------------------------------
    // Phone (KDE Connect)
    // ------------------------------------------------------------------
    property var phoneDevices: []            // [{id, name, reachable}]
    property string phoneId: ""              // selected device id
    property int phoneBattery: -1
    property bool phoneCharging: false
    property int phoneSignal: -1             // cellular strength 0-4, -1 unknown
    property string phoneNetType: ""         // "LTE", "5G", …
    property var phoneNotifs: []             // [{id, app, title, dismissable}]
    property string _phoneSrc: ""            // connected poll source name
    property string _phoneNotifSrc: ""       // one-shot notifications source
    property int _phoneEpoch: 0              // invalidates deferred poll changes

    readonly property url phoneUrl: Qt.resolvedUrl("../code/phone.sh")

    // start/refresh the periodic phone poll (devices + battery + media)
    // NOTE: the connect/disconnect is deferred via Qt.callLater — this is
    // sometimes invoked from inside the engine's onNewData callback, and
    // touching source lifetimes there crashes plasmashell (SIGSEGV in
    // DataContainer::checkForUpdate).
    function refreshPhone() {
        var e = ++_phoneEpoch;
        Qt.callLater(function() {
            if (e !== _phoneEpoch) { return; }   // superseded or closed meanwhile
            closePhonePoll();
            var src = "sh " + shUrl(phoneUrl) + " poll " + sh(phoneId);
            _phoneSrc = src;
            phoneRun.connectSource(src);
        });
    }

    // stop the poll (popup closed / left the phone panel)
    function closePhonePoll() {
        _phoneEpoch++;                           // cancel any deferred refresh
        if (_phoneSrc !== "") {
            phoneRun.disconnectSource(_phoneSrc);
            _phoneSrc = "";
        }
    }

    // fire-and-forget phone actions ("ring", "cursor <dx> <dy>", "share <arg>"…)
    function phoneAction(action, arg, arg2) {
        if (action === "refresh") {
            runOnce("sh " + shUrl(phoneUrl) + " refresh");
            return;
        }
        if (phoneId === "") { return; }
        var cmd = "sh " + shUrl(phoneUrl) + " " + action + " " + sh(phoneId);
        if (arg !== undefined && arg !== null && String(arg) !== "") {
            cmd += " " + sh(String(arg));
        }
        if (arg2 !== undefined && arg2 !== null && String(arg2) !== "") {
            cmd += " " + sh(String(arg2));
        }
        runOnce(cmd);
    }

    function parsePhone(text) {
        var parts = String(text).split("---");

        // --- devices ---
        var devs = [];
        var dl = (parts[0] || "").split("\n");
        for (var i = 0; i < dl.length; i++) {
            var f = dl[i].split("\u001f");
            if (f.length >= 3 && f[0] !== "") {
                devs.push({ id: f[0], name: f[1], reachable: f[2] === "1" });
            }
        }
        phoneDevices = devs;

        // validate the selection; fall back to first reachable, then first
        var sel = null;
        for (var d = 0; d < devs.length; d++) {
            if (devs[d].id === phoneId) { sel = devs[d]; break; }
        }
        if (!sel && devs.length > 0) {
            for (var r = 0; r < devs.length; r++) {
                if (devs[r].reachable) { sel = devs[r]; break; }
            }
            if (!sel) { sel = devs[0]; }
        }
        if (sel && sel.id !== phoneId) {
            phoneId = sel.id;
            refreshPhone();   // re-point battery/connectivity polling at this device
            return;
        }

        // --- battery ---
        var bl = (parts[1] || "").trim().split("\u001f");
        var b = parseInt(bl[0]);
        phoneBattery = isNaN(b) ? -1 : b;
        phoneCharging = (bl[1] === "true");

        // --- connectivity ---
        var cl = (parts[2] || "").trim().split("\u001f");
        var s = parseInt(cl[0]);
        phoneSignal = isNaN(s) ? -1 : s;
        phoneNetType = cl[1] || "";
    }

    // fetch the phone's notifications (one-shot, refreshed on demand)
    function fetchPhoneNotifs() {
        closePhoneNotifs();
        if (phoneId === "") { return; }
        _phoneNotifSrc = "sh " + shUrl(phoneUrl) + " notif " + sh(phoneId);
        run.connectSource(_phoneNotifSrc);
    }

    function closePhoneNotifs() {
        if (_phoneNotifSrc !== "") {
            run.disconnectSource(_phoneNotifSrc);
            _phoneNotifSrc = "";
        }
    }

    // pick a different paired device from the panel header
    function selectPhone(id) {
        if (id === undefined || id === null || String(id) === "" || id === phoneId) {
            return;
        }
        phoneId = String(id);
        refreshPhone();
    }

    // launch the KDE Connect settings app (pairing / enabling plugins)
    function openKdeConnect() {
        runOnce("kdeconnect-app");
    }

    // ------------------------------------------------------------------
    // Phone mirroring (scrcpy over Wi-Fi)
    // ------------------------------------------------------------------
    readonly property url scrcpyUrl: Qt.resolvedUrl("../code/scrcpy.sh")
    readonly property string scrcpyCmd: "sh " + shUrl(scrcpyUrl)
    readonly property string scrcpyStatusCmd: scrcpyCmd + " status"
    property bool mirroring: false

    function mirrorStart() {
        mirroring = true;                 // optimistic; the timer resyncs
        runOnce(scrcpyCmd + " start");
        mirrorCheckTimer.restart();
    }

    function mirrorStop() {
        mirroring = false;
        runOnce(scrcpyCmd + " stop");
        mirrorCheckTimer.restart();
    }

    // ask the helper whether a mirror is actually up (one-shot)
    function refreshMirrorState() {
        runOnce(scrcpyStatusCmd);
    }

    // QtObject has no default property, so the timer must be a property
    readonly property Timer mirrorCheckTimer: Timer {
        interval: 2500
        onTriggered: state.refreshMirrorState()
    }

    function parsePhoneNotifs(text) {
        var lines = String(text).split("\n");
        var out = [];
        for (var i = 0; i < lines.length; i++) {
            var f = lines[i].split("\u001f");
            if (f.length >= 4 && f[0] !== "") {
                out.push({
                    id: f[0], app: f[1],
                    title: f[2],
                    dismissable: f[3] === "1"
                });
            }
        }
        phoneNotifs = out;
        if (_phoneNotifSrc !== "") {
            run.disconnectSource(_phoneNotifSrc);   // one-shot: same safe
            _phoneNotifSrc = "";                    // pattern as the app scan
        }
    }

    // ------------------------------------------------------------------
    // Data plumbing (executable data engine)
    // ------------------------------------------------------------------
    readonly property url sysUrl: Qt.resolvedUrl("../code/sysmon.sh")
    readonly property url metaUrl: Qt.resolvedUrl("../code/appmeta.sh")
    readonly property url infoUrl: Qt.resolvedUrl("../code/sysinfo.sh")
    readonly property url favsUrl: Qt.resolvedUrl("../code/readfavs.sh")
    readonly property url osUrl: Qt.resolvedUrl("../code/osid.sh")
    readonly property url recentUrl: Qt.resolvedUrl("../code/recent.sh")
    readonly property string sysCmd: "sh " + shUrl(sysUrl)
    readonly property string infoCmd: "sh " + shUrl(infoUrl)
    readonly property string favsCmd: "sh " + shUrl(favsUrl)
    readonly property string osCmd: "sh " + shUrl(osUrl)
    readonly property string recentCmd: "sh " + shUrl(recentUrl) + " list"

    // -------- running distro (panel icon + tooltips) --------
    // osid.sh reports "ID<TAB>Pretty Name" from /etc/os-release; the widget
    // bundles the matching logo and shows it as the default shortcut icon
    property string osId: ""       // arch | cachyos | ubuntu | linuxmint | manjaro | …
    property string osPretty: ""   // e.g. "Arch Linux"

    readonly property var osLogos: ({
        "arch": "os-arch.png",
        "cachyos": "os-cachyos.png",
        "ubuntu": "os-ubuntu.png",
        "linuxmint": "os-mint.png",
        "manjaro": "os-manjaro.png"
    })

    // bundled distro logo for the running OS, or "" when we have none
    function osLogo() {
        if (osId !== "" && osLogos[osId] !== undefined) {
            return Qt.resolvedUrl("../icons/" + osLogos[osId]).toString();
        }
        return "";
    }

    function parseOs(text) {
        var f = String(text).trim().split("\t");
        if (f[0] !== "" && f[0] !== undefined) { osId = f[0]; }
        if (f[1] !== undefined) { osPretty = f[1]; }
    }

    property int _seq: 0

    // configurable refresh rate (ms); wired from the widget settings
    property int refreshInterval: 1500

    // ------------------------------------------------------------------
    // System poll lifecycle
    // ------------------------------------------------------------------
    // The executable engine only runs while a source is connected, so the
    // system poll is tied to the popup: expanded → the user's refresh rate
    // (1.5 s by default), collapsed → a slow 10 s tick that still keeps the
    // compact tooltip roughly live. This keeps an idle desktop free of the
    // constant `sysmon.sh` spawn every 1.5 s.
    property bool sysPollForeground: false
    property bool _sysPollActive: false
    property int _sysPollInterval: 0

    function startSysPoll(ms) {
        if (ms === undefined) { ms = refreshInterval; }
        if (ms < 250) { ms = 250; }
        if (_sysPollActive && _sysPollInterval === ms) { return; }
        if (_sysPollActive) {
            run.disconnectSource(sysCmd);
            _sysPollActive = false;
        }
        _sysPollInterval = ms;
        _sysPollActive = true;
        // the plasma5support engine takes the polling rate from the data
        // source's interval property — connectSource() only accepts a name
        run.interval = ms;
        run.connectSource(sysCmd);
    }

    // called from the popup's expandedChanged: fast while open, slow idle
    function setSysPollForeground(fg) {
        sysPollForeground = fg;
        startSysPoll(fg ? refreshInterval : 10000);
    }

    onRefreshIntervalChanged: {
        if (sysPollForeground) { startSysPoll(refreshInterval); }
    }

    function shUrl(u) {
        return sh(u.toString().replace(/^file:\/\//, ""));
    }

    function sh(s) {
        return "'" + String(s).replace(/'/g, "'\\''") + "'";
    }

    // one-shot execution (unique "#n" suffix so sources never collide)
    function runOnce(cmd) {
        run.connectSource(cmd + " #" + (_seq++));
    }

    readonly property P5Support.DataSource run: P5Support.DataSource {
        engine: "executable"
        interval: 1500
        onNewData: (sourceName, data) => {
            var out = data && data["stdout"] !== undefined ? String(data["stdout"]) : "";
            var base = String(sourceName).split(" #")[0];
            if (state._phoneNotifSrc !== "" && base === state._phoneNotifSrc) {
                state.parsePhoneNotifs(out);     // one-shot: parsed, then closed
                return;
            }
            if (base === state.sysCmd) {
                state.parseSys(out);             // keep connected: periodic poll
                return;
            }
            if (state._metaCmdBase !== "" && base === state._metaCmdBase) {
                state.parseAppMeta(out);
                disconnectSource(sourceName);
                return;
            }
            if (base === state.favsCmd) {
                state.parseFavs(out);
                disconnectSource(sourceName);
                return;
            }
            if (base === state.recentCmd) {
                state.parseRecent(out);
                disconnectSource(sourceName);
                return;
            }
            if (base === state.scrcpyStatusCmd) {
                state.mirroring = String(out).replace(/\s+$/, "") === "running";
                disconnectSource(sourceName);
                return;
            }
            if (base === state.infoCmd) {
                state.parseSysInfo(out);
                disconnectSource(sourceName);
                return;
            }
            if (base === state.osCmd) {
                state.parseOs(out);
                disconnectSource(sourceName);
                return;
            }
            disconnectSource(sourceName);        // fire & forget (launch, pin…)
        }
    }

    // The phone poll gets its OWN data source. phone.sh's poll takes ~2 s
    // (kdeconnect-cli plus several busctl/qdbus round-trips) — longer than
    // the system poll's 1.5 s tick. Sharing `run` made the executable engine
    // refuse the overlap ("Process … already running") on nearly every tick,
    // so the phone panel effectively starved. A separate source with a 5 s
    // interval keeps the poll self-consistent while `run` keeps its
    // user-configured (fast) rate for sysmon.
    readonly property P5Support.DataSource phoneRun: P5Support.DataSource {
        engine: "executable"
        interval: 5000
        onNewData: (sourceName, data) => {
            var out = data && data["stdout"] !== undefined ? String(data["stdout"]) : "";
            var base = String(sourceName).split(" #")[0];
            if (state._phoneSrc !== "" && base === state._phoneSrc) {
                state.parsePhone(out);           // keep connected: phone poll
            }
        }
    }

    function init() {
        startSysPoll(10000);     // slow idle tick until the popup opens
        readFavorites();
        readSysInfo();
        runOnce(osCmd);          // detect the distro once for the panel icon
        readRecent();
    }

    function readFavorites() {
        runOnce(favsCmd);
    }

    function readSysInfo() {
        runOnce(infoCmd);
    }

    // ------------------------------------------------------------------
    // Recently used apps (history for the Overview tab's list)
    // ------------------------------------------------------------------
    property var recentIds: []          // desktop ids, most recent first

    function readRecent() {
        runOnce(recentCmd);
    }

    function parseRecent(text) {
        var out = [];
        var lines = String(text).split("\n");
        for (var i = 0; i < lines.length; i++) {
            var id = lines[i].trim();
            if (id !== "" && out.indexOf(id) < 0) { out.push(id); }
        }
        recentIds = out;
    }

    // called from launch(): move the id to the top of the history, both in
    // memory (the UI updates instantly) and on disk (persists across sessions)
    function noteLaunch(id) {
        if (id === undefined || id === null || String(id) === "") { return; }
        id = String(id);
        var next = [id];
        for (var i = 0; i < recentIds.length && next.length < 12; i++) {
            if (recentIds[i] !== id) { next.push(recentIds[i]); }
        }
        recentIds = next;
        runOnce("sh " + shUrl(recentUrl) + " add " + sh(id));
    }

    function parseSysInfo(text) {
        var o = {};
        var lines = String(text).split("\n");
        for (var i = 0; i < lines.length; i++) {
            var idx = lines[i].indexOf(":");
            if (idx < 1) { continue; }
            var k = lines[i].slice(0, idx);
            var v = lines[i].slice(idx + 1).trim();
            if (k === "FACE" && v.charAt(0) === "/") { v = "file://" + v; }
            if (k === "GPU") {
                if (!o.GPUS) { o.GPUS = []; }
                o.GPUS.push(v);
                continue;
            }
            o[k] = v;
        }
        sysInfo = o;
    }

    // ------------------------------------------------------------------
    // System parsing
    // ------------------------------------------------------------------
    function parseSys(text) {
        var cpuT = 0, cpuI = 0, memT = 0, memA = 0, swT = 0, swF = 0,
            netR = 0, netX = 0, dT = 0, dU = 0, up = 0, temp = 0, bat = -1,
            cpuTemp = 0;
        var gpuMap = {};
        var lines = String(text).split("\n");
        for (var i = 0; i < lines.length; i++) {
            var l = lines[i];
            if (l.indexOf("C:") === 0) {
                var p = l.slice(2).split(":");
                cpuT = parseInt(p[0]) || 0;
                cpuI = parseInt(p[1]) || 0;
            } else if (l.indexOf("M:") === 0) {
                var m = l.slice(2).split(":");
                memT = parseInt(m[0]) || 0;
                memA = parseInt(m[1]) || 0;
                swT = parseInt(m[2]) || 0;
                swF = parseInt(m[3]) || 0;
            } else if (l.indexOf("N:") === 0) {
                var n = l.slice(2).split(":");
                netR = parseInt(n[0]) || 0;
                netX = parseInt(n[1]) || 0;
            } else if (l.indexOf("D:") === 0) {
                var d = l.slice(2).split(":");
                dT = parseInt(d[0]) || 0;
                dU = parseInt(d[1]) || 0;
            } else if (l.indexOf("U:") === 0) {
                up = parseInt(l.slice(2)) || 0;
            } else if (l.indexOf("T:") === 0) {
                temp = (parseInt(l.slice(2)) || 0) / 1000;
            } else if (l.indexOf("CT:") === 0) {
                cpuTemp = (parseInt(l.slice(3)) || 0) / 1000;
            } else if (l.indexOf("GU:") === 0) {
                var gu = l.slice(3).split(":");
                var gbusy = parseFloat(gu[1]);
                if (!gpuMap[gu[0]]) { gpuMap[gu[0]] = { busy: -1, temp: 0 }; }
                if (!isNaN(gbusy)) {
                    gpuMap[gu[0]].busy = Math.max(0, Math.min(1, gbusy / 100));
                }
            } else if (l.indexOf("GT:") === 0) {
                var gt = l.slice(3).split(":");
                var gtt = parseInt(gt[1]);
                if (!gpuMap[gt[0]]) { gpuMap[gt[0]] = { busy: -1, temp: 0 }; }
                if (!isNaN(gtt) && gtt > 0) {
                    gpuMap[gt[0]].temp = gtt / 1000;
                }
            } else if (l.indexOf("B:") === 0) {
                bat = parseInt(l.slice(2));
                if (isNaN(bat)) { bat = -1; }
            }
        }

        var gpus = [];
        for (var g in gpuMap) {
            gpus.push({ name: g, busy: gpuMap[g].busy, temp: gpuMap[g].temp });
        }
        gpus.sort(function(a, b) { return a.name.localeCompare(b.name); });

        var now = Date.now();
        var dt = _prevTime > 0 ? Math.max(0.3, (now - _prevTime) / 1000) : 1.5;

        var cpu = 0;
        if (_prevCpu !== null && cpuT > _prevCpu.t) {
            var dTot = cpuT - _prevCpu.t;
            var dIdle = cpuI - _prevCpu.i;
            if (dTot > 0) { cpu = Math.max(0, Math.min(1, 1 - dIdle / dTot)); }
        }
        _prevCpu = { t: cpuT, i: cpuI };

        var down = 0, upS = 0;
        if (_prevNet !== null && netR >= _prevNet.r) {
            down = Math.max(0, (netR - _prevNet.r) / dt / 1024);
            upS = Math.max(0, (netX - _prevNet.x) / dt / 1024);
        }
        _prevNet = { r: netR, x: netX };
        _prevTime = now;

        var memPct = memT > 0 ? Math.min(1, (memT - memA) / memT) : 0;
        var swapPct = swT > 0 ? Math.min(1, (swT - swF) / swT) : 0;
        var diskPct = dT > 0 ? Math.min(1, dU / dT) : 0;

        sys = {
            cpu: cpu, mem: memPct,
            memUsed: (memT - memA) / 1024, memTotal: memT / 1024,
            swap: swapPct, swapTotal: swT / 1024,
            disk: diskPct, diskUsed: dU / 1024, diskTotal: dT / 1024,
            down: down, up: upS, uptime: up, temp: temp, battery: bat,
            cpuTemp: cpuTemp, gpus: gpus
        };
    }

    // ------------------------------------------------------------------
    // App list building
    // ------------------------------------------------------------------
    // The native model provides id/name/icon/description/path. XDG categories,
    // exec and keywords are not model roles, so they are read straight from
    // the .desktop files in one batch pass — once per model change, cached
    // across rebuilds (appMeta), never per menu open.
    property var appMeta: ({})     // id → {cats, exec, keywords, generic}
    property string _metaCmdBase: ""

    function mergeAppMeta() {
        if (kickerRows.length === 0) { rebuildApps(); return; }
        var missing = [];
        for (var i = 0; i < kickerRows.length; i++) {
            if (appMeta[kickerRows[i].id] === undefined) {
                if (kickerRows[i].path !== "") {
                    missing.push(kickerRows[i].path);
                } else {
                    appMeta[kickerRows[i].id] = { cats: "", exec: "", keywords: "", generic: "" };
                }
            }
        }
        if (missing.length > 0) {
            var cmd = "sh " + shUrl(metaUrl);
            for (var m = 0; m < missing.length; m++) { cmd += " " + sh(missing[m]); }
            _metaCmdBase = cmd;
            runOnce(cmd);
        }
        rebuildApps();
    }

    function parseAppMeta(text) {
        var lines = String(text).split("\n");
        for (var i = 0; i < lines.length; i++) {
            var f = lines[i].split("\u001f");
            if (f.length >= 5 && f[0] !== "") {
                appMeta[f[0]] = { cats: f[1], exec: f[2], keywords: f[3], generic: f[4] };
            }
        }
        rebuildApps();
    }

    function rebuildApps() {
        // self-heal: drop pins that no longer match any installed app
        var pruned = [];
        var changed = false;
        for (var p = 0; p < pinnedIds.length; p++) {
            var known = false;
            for (var q = 0; q < kickerRows.length; q++) {
                if (kickerRows[q].id === pinnedIds[p]) { known = true; break; }
            }
            if (known) { pruned.push(pinnedIds[p]); } else { changed = true; }
        }
        if (changed) {
            pinnedIds = pruned;
            writeFavorites();
        }

        var rows = [];
        for (var i = 0; i < kickerRows.length; i++) {
            var a = kickerRows[i];
            var meta = appMeta[a.id] || { cats: "", exec: "", keywords: "", generic: "" };
            var cat = Utils.resolveCat(meta.cats);
            rows.push({
                id: a.id, name: a.name, icon: a.icon,
                cat: cat.name, catIcon: cat.icon,
                pinned: pinnedIds.indexOf(a.id) >= 0,
                path: a.path, exec: meta.exec,
                generic: meta.generic,
                description: a.description,
                keywords: meta.keywords
            });
        }
        appList = rows;
        appsModel.clear();
        if (rows.length > 0) { appsModel.append(rows); }
    }

    function parseFavs(text) {
        var parts = String(text).split("---");
        var kickoffLine = (parts[0] || "").trim();
        var taskbarLine = "";
        var tl = (parts[1] || "").split("\n");
        for (var i = 0; i < tl.length; i++) {
            var s = tl[i].trim();
            if (s.indexOf("launchers=") === 0 && s.length > 10) {
                taskbarLine = s.slice(10);
                break;
            }
        }

        // taskbar launchers are stored as "applications:<id>.desktop,…";
        // keep only the app entries (drop preferred:// etc.). `taskbarIds`
        // was referenced below but never defined, so this migration threw a
        // ReferenceError instead of seeding pins on first run.
        var taskbarIds = [];
        if (taskbarLine !== "") {
            var titems = taskbarLine.split(",");
            for (var k = 0; k < titems.length; k++) {
                var tu = titems[k].trim();
                if (tu.indexOf("applications:") === 0) {
                    var tid = tu.slice(13);
                    if (tid !== "" && taskbarIds.indexOf(tid) < 0) { taskbarIds.push(tid); }
                }
            }
        }

        // split favorites into app pins and other URLs (preferred:// etc.)
        var kickoffIds = [];
        var others = [];
        if (kickoffLine !== "") {
            var items = kickoffLine.split(",");
            for (var j = 0; j < items.length; j++) {
                var u = items[j].trim();
                if (u === "") { continue; }
                if (u.indexOf("applications:") === 0) {
                    var id = u.slice(13);
                    if (id !== "" && kickoffIds.indexOf(id) < 0) { kickoffIds.push(id); }
                } else {
                    others.push(u);
                }
            }
        }
        otherFavUrls = others;

        if (kickoffIds.length > 0) {
            pinnedIds = kickoffIds;
        } else if (!favsLoaded && pinnedIds.length === 0 && taskbarIds.length > 0) {
            // first-run migration from taskbar launchers only
            pinnedIds = taskbarIds;
            writeFavorites();
        }
        // never clobber existing pins with the taskbar fallback
        favsLoaded = true;
        rebuildApps();
    }

    // ------------------------------------------------------------------
    // Actions
    // ------------------------------------------------------------------
    function launch(path, id) {
        // Launch exactly like the native application launcher: the model's
        // trigger() runs the entry through KIO's ApplicationLauncherJob →
        // KProcessRunner — the process registers with the user systemd
        // manager (app-<name>@<uuid>.service, Slice=app.slice) or forks fully
        // detached; stdio lands on the journal or /dev/null, never on a
        // plasmashell pipe (that was what crashed Electron apps with
        // "write EPIPE"). launchapp.sh stays as the fallback for entries the
        // model does not know about (row shifted after a ksycoca change, or a
        // path passed in from somewhere else).
        if (kickerAll && id !== undefined && id !== null && String(id) !== "") {
            var want = String(id);
            for (var i = 0; i < kickerRows.length; i++) {
                if (kickerRows[i].id === want) {
                    if (kickerAll.trigger(kickerRows[i].row, "", {})) {
                        noteLaunch(id);
                        requestClose();
                        return;
                    }
                    break;
                }
            }
        }
        runOnce("sh " + shUrl(Qt.resolvedUrl("../code/launchapp.sh"))
              + " " + sh(String(path)) + " " + sh(String(id)));
        noteLaunch(id);
        requestClose();
    }

    // open the folder that contains a .desktop file
    function openContainingFolder(path) {
        var p = String(path || "");
        var idx = p.lastIndexOf("/");
        if (idx <= 0) { return; }
        runOnce("xdg-open " + sh(p.slice(0, idx)));
    }

    function togglePin(id) {
        var ids = pinnedIds.slice();
        var idx = ids.indexOf(id);
        if (idx >= 0) {
            ids.splice(idx, 1);
        } else {
            ids.unshift(id);
        }
        pinnedIds = ids;
        writeFavorites();
        rebuildApps();
    }

    // new order for the Pinned tab (drag & drop); persisted to klauncherrc
    function reorderPinned(ids) {
        var next = [];
        for (var i = 0; i < ids.length; i++) {
            if (pinnedIds.indexOf(ids[i]) >= 0 && next.indexOf(ids[i]) < 0) {
                next.push(ids[i]);
            }
        }
        for (var j = 0; j < pinnedIds.length; j++) {
            if (next.indexOf(pinnedIds[j]) < 0) { next.push(pinnedIds[j]); }
        }
        if (next.length === pinnedIds.length) {
            var same = true;
            for (var k = 0; k < next.length; k++) {
                if (next[k] !== pinnedIds[k]) { same = false; break; }
            }
            if (same) { return; }
        }
        pinnedIds = next;
        writeFavorites();
    }

    function writeFavorites() {
        var urls = [];
        for (var i = 0; i < otherFavUrls.length; i++) {
            urls.push(otherFavUrls[i]);
        }
        for (var j = 0; j < pinnedIds.length; j++) {
            var id = pinnedIds[j];
            if (!/\.desktop$/.test(id)) { id = id + ".desktop"; }
            urls.push("applications:" + id);
        }
        runOnce("kwriteconfig6 --file klauncherrc --group Favorites --key FavoritesURLs " + sh(urls.join(",")));
    }

    // ------------------------------------------------------------------
    // Session actions
    // ------------------------------------------------------------------
    function reboot() {
        requestClose();
        runOnce("systemctl reboot");
    }

    function powerOff() {
        requestClose();
        runOnce("systemctl poweroff");
    }

    function logOut() {
        requestClose();
        runOnce("gdbus call --session --dest org.kde.Shutdown --object-path /Shutdown --method org.kde.Shutdown.logout");
    }
}
