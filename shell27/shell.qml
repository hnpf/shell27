// macbar + macdock in ONE Quickshell process.
//
// Install (everything together in one config):
//   ~/.config/quickshell/macbar/shell.qml       (this file)
//   ~/.config/quickshell/macbar/MacBar.qml      (the menu bar)
//   ~/.config/quickshell/macbar/MacDock.qml     (the Dock)
//   ~/.config/quickshell/macbar/shaders/liquidglass.frag
// Run:  qs -c macbar        (remove your separate `qs -c macdock` autostart)
//
// Settings stay where they were: ~/.config/macbar/settings.json and ~/.config/macdock/settings.json (+ pinned.json).
// Layer namespaces are unchanged ("macbar" / "macdock"), so your existing layerrule / windowrule lines keep working.
// The Spotlight IPC bind is unchanged:  qs -c shell27 ipc call spotlight toggle
//
// What is shared now (this is where the memory saving comes from):
//   * one Quickshell / Qt process instead of two,
//   * one `hyprctl` window-geometry poller for both Liquid Glass backdrops (it only runs while one of them needs it),
//   * one wallpaper lookup, and the wallpaper image is decoded once (Qt shares identical images inside a process).

import QtQuick
import QtQuick.Effects
import "apps"
import "components"
import "desktop"
import "effects"
import "panels"
import "widgets"
import Quickshell
import Quickshell.Io
import Quickshell.Hyprland
import Quickshell.Wayland
import "scripts/js/CaptureGate.js" as CaptureGate
import "modules"

ShellRoot {
    id: shellRoot
    property bool startupSplashVisible: true
    property int startupSplashElapsed: 0
    property real startupSplashProgress: 0
    property real startupSplashOpacity: 1
    property var startupImageStates: ({})
    readonly property bool startupBackdropReady: {
        var screens = Quickshell.screens;
        if (!screens || screens.length === 0) return false;
        for (var i = 0; i < screens.length; i++)
            if (startupImageStates[screens[i].name] !== true) return false;
        return true;
    }

    function setSplashImageReady(screenName, ready) {
        var next = {}, states = startupImageStates;
        for (var key in states) next[key] = states[key];
        next[screenName] = ready;
        startupImageStates = next;
    }

    function splashWallpaper(screenName) {
        var map = sharedHub.wallpaperMap || {};
        var path = map["wallpaper.monitors." + screenName] || map["wallpaper.last"] || map["wallpaper.default"] || "";
        if (path.indexOf("~/") === 0) path = Quickshell.env("HOME") + path.substring(1);
        if (path !== "" && path.indexOf("file://") !== 0)
            path = "file://" + encodeURI(path).replace(/#/g, "%23").replace(/\?/g, "%3F");
        return path;
    }

    Timer {
        id: splashClock
        interval: 100
        repeat: true
        onTriggered: {
            shellRoot.startupSplashElapsed += interval;
            if ((shellRoot.startupBackdropReady && shellRoot.startupSplashElapsed >= 1200)
                    || shellRoot.startupSplashElapsed >= 5000) {
                stop();
                splashProgressAnimation.stop();
                splashProgressFinish.start();
            }
        }
    }
    NumberAnimation {
        id: splashProgressAnimation
        target: shellRoot
        property: "startupSplashProgress"
        from: 0
        to: 0.9
        duration: 2200
        easing.type: Easing.OutCubic
    }
    NumberAnimation {
        id: splashProgressFinish
        target: shellRoot
        property: "startupSplashProgress"
        to: 1
        duration: 240
        easing.type: Easing.OutCubic
        onFinished: splashFade.start()
    }
    NumberAnimation {
        id: splashFade
        target: shellRoot
        property: "startupSplashOpacity"
        to: 0
        duration: 380
        onFinished: shellRoot.startupSplashVisible = false
    }

    // The UI font ("Open Runde") ships with shell27: registered here, first, so every Text below can use it
    // without installing anything. (The installer also copies it to ~/.local/share/fonts.)
    FontLoader { id: uiFontLoader; source: Qt.resolvedUrl("assets/fonts/OpenRunde-Regular.otf") }
    FontLoader { id: uiBoldFontLoader; source: Qt.resolvedUrl("assets/fonts/OpenRunde-Semibold.otf") }
    AppleIntelligenceSettings { id: aiSettings }

    Scope {
        id: sharedHub

        property var monData: []
        property var glassClients: []
        property var wallpaperMap: ({})
        property var aiSettings: null
        readonly property bool startupSplashVisible: shellRoot.startupSplashVisible
        readonly property string boldFontFamily: uiBoldFontLoader.status === FontLoader.Ready ? uiBoldFontLoader.name : "Open Runde Semibold"

        // the single settings window lives in MacDock.qml; everything else reaches it through here
        property var bar: macBar
        property var dock: macDock
        property var widgets: macWidgets
        property var desktop: desktopIcons
        property var clock: clockApp
        property var airdrop: airDrop
        property var reminders: remindersApp
        property var setupAssistant: welcomeAssistant
        property var about: aboutApp
        property var stagemanager: stageManager
        property var siri: null
        property var siriApp: null
        property var typeToSiri: null
        property var decor: windowDecor
        function openSettings(pane) { macDock.openPrefs(pane); }
        function toggleSiri() {
            if (typeToSiri) typeToSiri.toggle();
            else if (siri) siri.active = !siri.active;
        }

        // set by MacBar / MacDock (Binding elements) when their glass needs live data
        property bool barWantsGeo: false
        property bool dockWantsGeo: false
        property bool cornerWantsGeo: false
        property bool decorWantsGeo: false
        readonly property bool anyWantsGeo: barWantsGeo || dockWantsGeo || cornerWantsGeo || decorWantsGeo

        // ── minimise / hide, the macOS way ──
        function addrOf(a) { return "0x" + String(a).replace(/^0x/, ""); }
        function hyprOf(tl) {
            if (!tl) return null;
            var ts = Hyprland.toplevels.values;
            for (var i = 0; i < ts.length; i++) if (ts[i].wayland === tl) return ts[i];
            return null;
        }
        function wsNameOf(h) {
            if (!h) return "";
            if (h.workspace && h.workspace.name) return String(h.workspace.name);
            var o = h.lastIpcObject;
            return (o && o.workspace && o.workspace.name) ? String(o.workspace.name) : "";
        }
        function isTucked(tl) {
            var n = wsNameOf(hyprOf(tl));
            return n === "special:minimized" || n === "special:hidden";
        }
        function showWindow(addr) {
            var a = addrOf(addr), sel = 'window = "address:' + a + '"';
            var lua = 'local w = hl.get_window("address:' + a + '"); if not w then return end; '
                + 'local ws = w.workspace; '
                + 'if ws and ws.special and (ws.name == "special:minimized" or ws.name == "special:hidden") then '
                +   'local cur = hl.get_active_workspace(); '
                +   'if cur then hl.dispatch(hl.dsp.window.move({ workspace = tostring(cur.id), follow = false, ' + sel + ' })) end; '
                +   'local sp = hl.get_active_special_workspace(); '
                +   'if sp and sp.name == ws.name then hl.dispatch(hl.dsp.workspace.toggle_special(string.sub(ws.name, 9))) end '
                + 'end; '
                + 'hl.dispatch(hl.dsp.focus({ ' + sel + ' })); hl.dispatch(hl.dsp.window.bring_to_top())';
            Quickshell.execDetached(["hyprctl", "eval", lua]);
        }
        function showToplevel(tl) {
            var h = hyprOf(tl);
            if (!h) return false;
            showWindow(h.address);
            return true;
        }
        function restoreAll(name) {
            var lua = 'local cur = hl.get_active_workspace(); if not cur then return end; '
                + 'for _, w in ipairs(hl.get_windows()) do '
                +   'if w.workspace and w.workspace.name == "special:' + name + '" then '
                +     'hl.dispatch(hl.dsp.window.move({ workspace = tostring(cur.id), follow = false, window = "address:" .. w.address })) '
                +   'end '
                + 'end; '
                + 'local sp = hl.get_active_special_workspace(); '
                + 'if sp and sp.name == "special:' + name + '" then hl.dispatch(hl.dsp.workspace.toggle_special("' + name + '")) end';
            Quickshell.execDetached(["hyprctl", "eval", lua]);
        }
        property bool barWantsWallpaper: false
        property bool dockWantsWallpaper: false
        property bool widgetsWantWallpaper: false

        // ── screen recording / screen sharing: the window captures sit out ──
        // A recorder (wf-recorder, a screen share) and the glass's live ScreencopyViews all pull frames from Hyprland at the same
        // time. With dozens of captures running, the compositor cut the Wayland connection ("invalid object NN") and the shell
        // crashed. While something records, the glass keeps its last frames (and refreshes slowly, only while a popover is open);
        // live capture resumes 1.5 s after the recording ends, spread over 0.6 s.
        property bool captureQuiet: false
        readonly property bool wantQuiet: macBar.recording || macBar.recRun || macBar.privacy.share.length > 0
        onWantQuietChanged: { if (wantQuiet) { quietRelease.stop(); captureQuiet = true; } else quietRelease.restart(); }
        Timer { id: quietRelease; interval: 1500; onTriggered: sharedHub.captureQuiet = false }

        // ── capture hold: the Dock's window PREVIEWS (thumbnails) are not captured while windows are being opened / closed ──
        // (Liquid Glass backdrops are NOT affected: they capture exactly as in the older version, see tlFor below.)
        // Crash: opening / closing many windows quickly ended with
        //   wl_display#1: error 0: invalid object NNN
        // (WAYLAND_DEBUG showed a hyprland_toplevel_export_frame_v1 destroyed by the shell while it was still in flight, i.e. before
        // Hyprland answered ready / failed; the compositor then killed the whole Wayland connection.)
        // Two stages, so an in-flight frame is never aborted:
        //   stage 1 (captureHold): live capture stops, the current frame finishes;
        //   stage 2 (captureCut, 0.5 s later): the capture source is released. A short hold never reaches stage 2.
        // The hold starts on every openwindow / closewindow and ends 1.2 s after the last one; the previews then resume.
        // windowCapture = false (Dock Preferences, or  qs -c <config> ipc call glass captures false) switches the window previews off.
        readonly property bool windowCapture: macDock.windowCapture      // Dock Preferences -> "Live window capture" (saved in macdock/settings.json)
        property bool churn: false
        readonly property bool captureHold: churn || !windowCapture || macBar.gaming
        property bool closePause: false
        readonly property bool capturePause: closePause || (churn && Quickshell.env("SHELL27_CHURNPAUSE") === "1")
        // Keep capture sources attached, but stop requesting frames while Hyprland retires and re-lays out a closing window.
        // SHELL27_CHURNPAUSE=1 also pauses on opens; close-only is the default to avoid freezing glass on every app launch.
        readonly property bool glassHold: capturePause || storm || preClose || macBar.gaming
        property bool captureCut: false
        // ── capture storm ──
        // Windows opening / closing / re-tiling make Hyprland fail the frames that are in flight, and every failed capture is a context that is
        // destroyed and rebuilt: the burst of those is what takes the Wayland connection down ("invalid object NN"). When several captures
        // fail within two seconds (CaptureGate.js counts them) every stream and single shot sits out until it has been quiet for 1.2 s.
        property bool storm: false
        Timer {
            interval: 250; repeat: true; running: true
            onTriggered: {
                if (CaptureGate.recentFails(2000) >= 5) { stormEnd.restart(); if (!sharedHub.storm) sharedHub.storm = true; }
            }
        }
        Timer { id: stormEnd; interval: 1200; onTriggered: sharedHub.storm = false }
        // On close, pause the Dock previews and menu-bar glass briefly while Hyprland retires and re-lays out the window.
        // Sources stay attached during this pause, so in-flight frames can finish; the per-window closing marker also hides its own preview.
        // App opens only pause captures when SHELL27_CHURNPAUSE=1; this keeps glass responsive during normal launches.
        readonly property bool barHold: capturePause || storm || preClose || macBar.gaming
        readonly property bool previewHold: !windowCapture || capturePause || storm || preClose || macBar.gaming
        property var closingWins: ({})
        onCaptureHoldChanged: { if (captureHold) cutDelay.restart(); else { cutDelay.stop(); captureCut = false; } }
        Timer { id: cutDelay; interval: 500; onTriggered: sharedHub.captureCut = true }
        Timer { id: closingForget; interval: 3000; onTriggered: sharedHub.closingWins = ({}) }
        // Keep the general churn debounce short; only closes hold captures through Hyprland's longer retiling transition.
        Timer { id: churnRelease; interval: 350; onTriggered: sharedHub.churn = false }
        Timer { id: closePauseRelease; interval: 1200; onTriggered: sharedHub.closePause = false }

        // ── closing on purpose: go quiet first, then close ──
        // When the person clicks Close / Quit, every live capture stops for ~150 ms BEFORE the close request is sent, so no frame is
        // in flight when the window disappears. (A window that closes by itself is covered by SafeCapture's grace period.)
        property bool preClose: false
        property var preCloseQueue: []
        Timer {
            id: preCloseT
            interval: 150
            onTriggered: {
                var q = sharedHub.preCloseQueue;
                sharedHub.preCloseQueue = [];
                for (var i = 0; i < q.length; i++) { try { q[i](); } catch (err) { console.log("[shell27] close:", err); } }
                // stay quiet through the close itself, then let go
                preCloseDone.restart();
            }
        }
        Timer { id: preCloseDone; interval: 250; onTriggered: if (sharedHub.preCloseQueue.length === 0) sharedHub.preClose = false }
        function closeQuietly(fn) {
            preClose = true;
            preCloseDone.stop();
            var q = preCloseQueue.slice();
            q.push(fn);
            preCloseQueue = q;
            preCloseT.restart();
        }
        // forget admission records of windows that no longer exist (the table grew by one entry per window ever opened)
        function tlPrune() {
            var ts = Hyprland.toplevels.values, live = {}, k;
            for (var i = 0; i < ts.length; i++) live[ts[i].address] = true;
            for (k in tlState.ready) if (!live[k]) delete tlState.ready[k];
        }

        Timer { id: wpKick; interval: 250; onTriggered: sharedHub.refreshWallpaper() }
        function refreshWallpaper() { if (!wpProc.running) wpProc.running = true; }

        // window + monitor geometry for the Liquid Glass backdrops
        Process {
            id: geoProc
            command: ["sh", "-c", "printf '{\"m\":'; hyprctl -j monitors; printf ',\"c\":'; hyprctl -j clients; printf '}'"]
            stdout: StdioCollector {
                onStreamFinished: {
                    if (text === sharedHub.geoLast) return;          // nothing moved: no JSON parse, no re-sync of every backdrop
                    sharedHub.geoLast = text;
                    sharedHub.geoHot = true; geoCool.restart();      // something changed: keep polling fast for a moment
                    try { var o = JSON.parse(text); sharedHub.monData = o.m; sharedHub.glassClients = o.c; } catch (err) { }
                }
            }
        }
        // Fast (90 ms, exactly as before) while windows are opening / moving / being dragged, relaxed (250 ms) once
        // nothing has changed for 1.5 s. Every poll spawns three processes, so an idle desktop now costs ~1/4 of before.
        property bool geoHot: true
        property string lastActive: ""
        property string geoLast: ""
        Timer { id: geoCool; interval: 1500; onTriggered: sharedHub.geoHot = false }
        Connections {
            target: Hyprland
            function onRawEvent(event) {
                if (event.name === "openwindow" || event.name === "closewindow") { sharedHub.churn = true; churnRelease.restart(); }
                if (event.name === "closewindow") {
                    sharedHub.closePause = true;
                    closePauseRelease.restart();
                    var cw = {}, a = String(event.data).replace(/^0x/, "");
                    for (var k in sharedHub.closingWins) cw[k] = true;
                    cw[a] = true;
                    sharedHub.closingWins = cw;
                    closingForget.restart();
                }
                // titles changing (terminals, browsers, players do it all the time) move nothing on screen
                var en = event.name;
                if (en === "windowtitle" || en === "windowtitlev2" || en === "activewindow") return;
                // our own window previews / screen captures announce themselves as "screencast": not a change
                if (en === "screencast" || en === "screencastv2") return;
                // workspace switch, window moved to another workspace / monitor, fullscreen, float toggle, special workspace:
                // refresh monitors + windows NOW so the glass (and smart hide) follow within a frame, not on the next poll
                if (en === "workspace" || en === "workspacev2" || en === "focusedmon" || en === "focusedmonv2" || en === "activespecial" || en === "activespecialv2"
                    || en === "moveworkspace" || en === "moveworkspacev2" || en === "movewindow" || en === "movewindowv2" || en === "fullscreen"
                    || en === "changefloatingmode" || en === "openwindow" || en === "closewindow") {
                    try { Hyprland.refreshMonitors(); Hyprland.refreshToplevels(); } catch (err) { }
                    if (en.indexOf("workspace") >= 0 || en.indexOf("focusedmon") === 0) wpKick.restart();   // per-workspace wallpapers
                }
                // focus only matters when it moves to ANOTHER window (titles changing re-send the same one)
                if (en === "activewindowv2") { if (event.data === sharedHub.lastActive) return; sharedHub.lastActive = event.data; }
                sharedHub.geoHot = true; geoCool.restart(); tlDebounce.restart();
            }
        }

        // ── window capture gate (shared by the Menu Bar and the Dock glass) ──
        // A window is only handed to a ScreencopyView 0.2 s after it appeared (shorter than the open animation, so nobody sees it),
        // and windows that appear together (opening a batch of apps, a game launcher...) are admitted ONE EVERY 110 ms instead of
        // all at once. Hyprland answers every live capture with a frame request; starting a dozen of them in the same instant
        // while a screen recorder is also pulling frames is what made the compositor drop frames and the Wayland connection
        // die ("invalid object NN"). Short-lived dialogs that close while their first frame is in flight are covered by the 0.2 s.
        property int tlTick: 0
        property var tlState: ({ ready: {}, last: 0, next: 0 })     // plain bookkeeping: mutated inside bindings WITHOUT notifying (no binding loop)
        Timer { id: tlYoung; onTriggered: { sharedHub.tlState.next = 0; sharedHub.tlTick++; } }
        Timer { id: tlDebounce; interval: 120; onTriggered: { sharedHub.tlPrune(); sharedHub.tlSeed(); sharedHub.tlTick++; } }
        function tlArm() {
            var st = tlState, d = st.next - Date.now();
            tlYoung.interval = Math.max(10, d) + 15;
            tlYoung.restart();
        }
        // Windows are admitted the moment Hyprland first lists them (not the first time their workspace becomes visible), so switching to a
        // workspace whose windows are already open captures them AT ONCE instead of after the 0.2 s "young window" delay.
        function tlSeed() {
            var ts = Hyprland.toplevels.values, st = tlState, now = Date.now();
            for (var i = 0; i < ts.length; i++) {
                var a = ts[i].address;
                if (st.ready[a] === undefined) { st.ready[a] = Math.max(now + 100, st.last + 70); st.last = st.ready[a]; }
            }
        }
        function tlFor(addr) {
            var a = String(addr).replace(/^0x/, "");
            var ts = Hyprland.toplevels.values;
            for (var i = 0; i < ts.length; i++) {
                if (ts[i].address !== a) continue;
                var st = tlState, now = Date.now();
                if (st.ready[a] === undefined) {
                    st.ready[a] = Math.max(now + 100, st.last + 70);
                    st.last = st.ready[a];
                }
                if (st.ready[a] > now) {
                    if (st.next === 0 || st.ready[a] < st.next) { st.next = st.ready[a]; Qt.callLater(tlArm); }
                    return null;
                }
                return ts[i].wayland;
            }
            return null;
        }
        // Fallback path (hyprctl, three processes per poll). Only used while the fast path below is not available.
        Timer {
            interval: sharedHub.geoHot ? 90 : 250
            repeat: true
            running: sharedHub.anyWantsGeo && !sharedHub.ipcOk
            triggeredOnStart: true
            onTriggered: if (!geoProc.running) geoProc.running = true
        }

        // Fast path: ask Hyprland over Quickshell's own IPC socket (no process spawns), so the glass follows windows every
        // ~16 ms while they open / move / resize and the backdrop is real-time. Falls back to the hyprctl poller above
        // when this Quickshell build can't provide the data.
        property bool ipcOk: false
        property bool ipcBroken: false
        property int monTick: 0
        function ipcPoll() {
            var ts, ms, i, o, m, cl = [], mo = [];
            try {
                ts = Hyprland.toplevels.values;
                ms = Hyprland.monitors.values;
                for (i = 0; i < ts.length; i++) { o = ts[i].lastIpcObject; if (o && o.address !== undefined) cl.push(o); }
                for (i = 0; i < ms.length; i++) { m = ms[i].lastIpcObject; if (m && m.name !== undefined) mo.push(m); }
                Hyprland.refreshToplevels();      // the answer lands in lastIpcObject and is read on the next tick
                // monitors only change on workspace / monitor events (those refresh them right away, see onRawEvent): every 6th tick is plenty
                if ((++monTick % 6) === 0) Hyprland.refreshMonitors();
            } catch (err) { ipcBroken = true; ipcOk = false; return; }
            if (mo.length === 0 || (ts.length > 0 && cl.length === 0)) { ipcOk = false; return; }
            ipcOk = true;
            tlSeed();
            // fingerprint the GEOMETRY only: a window retitling itself (a terminal, a browser tab, a player) is no
            // reason to wake the 60 Hz path — that kept it hot (and the main thread busy) the whole time.
            // A plain string (no JSON.stringify of nested arrays): this runs up to 60 times a second.
            var key = "", j, c, at, sz;
            for (j = 0; j < mo.length; j++) {
                m = mo[j];
                key += m.name + "," + m.x + "," + m.y + "," + m.width + "," + m.height + "," + m.scale + ","
                     + (m.activeWorkspace ? m.activeWorkspace.name : "") + "," + (m.specialWorkspace ? m.specialWorkspace.name : "") + ";";
            }
            key += "|";
            var fo = decorWantsGeo;
            for (j = 0; j < cl.length; j++) {
                c = cl[j]; at = c.at; sz = c.size;
                key += c.address + "," + (at ? at[0] + "," + at[1] : "") + "," + (sz ? sz[0] + "," + sz[1] : "") + ","
                     + (c.workspace ? c.workspace.name : "") + "," + c.monitor + "," + (c.floating ? 1 : 0) + "," + c.fullscreen + ","
                     + (c.mapped ? 1 : 0) + (c.hidden ? 1 : 0) + (fo ? "," + c.focusHistoryID : "") + ";";
            }
            if (key === geoLast) return;
            geoLast = key;
            geoHot = true; geoCool.restart();
            monData = mo;
            glassClients = cl;
        }
        // Re-read monitors + windows right now (the bar changed size, so every tiled window just moved) and keep re-reading for a moment
        // while Hyprland settles, even when nothing is polling at the time. Forgets the last fingerprint so the result is always applied.
        function kickGeo() {
            geoLast = ""; geoHot = true; geoCool.restart(); tlDebounce.restart();
            kickPass = 0; kickT.restart();
        }
        property int kickPass: 0
        Timer {
            id: kickT; interval: 120; repeat: true
            onTriggered: {
                sharedHub.kickPass++;
                if (sharedHub.ipcOk && !sharedHub.ipcBroken) sharedHub.ipcPoll();
                else { try { Hyprland.refreshMonitors(); Hyprland.refreshToplevels(); } catch (err) { } if (!geoProc.running) geoProc.running = true; }
                if (sharedHub.kickPass >= 6) kickT.stop();
            }
        }
        Timer {
            // fast (60 Hz) for 1.5 s after any window event, otherwise a relaxed 2.5 Hz check (idle CPU)
            interval: sharedHub.geoHot ? 16 : 400
            repeat: true
            running: sharedHub.anyWantsGeo && !sharedHub.ipcBroken
            triggeredOnStart: true
            onTriggered: sharedHub.ipcPoll()
        }

        // wallpaper the glass refracts (Noctalia settings.toml -> awww/swww/hyprpaper)
        Process {
            id: wpProc
            command: ["sh", "-c",
                ""
                + "out=\"\"\n"
                + "st=\"${XDG_STATE_HOME:-$HOME/.local/state}/noctalia\"; ns=\"${NOCTALIA_STATE_HOME:-/nonexistent}\"\n"
                + "for f in \"$ns/settings.toml\" \"$st/settings.toml\" \"$HOME/.config/noctalia/settings.toml\" \"$HOME/.config/noctalia/config.toml\"; do\n"
                + "  [ -f \"$f\" ] || continue\n"
                + "  out=\"$out$(awk '\n"
                + "    /^[ \\t]*\\[\\[/ { sec = \"\"; next }\n"
                + "    /^[ \\t]*\\[/ { sec = $0; gsub(/[\\[\\] \\t\"]/, \"\", sec); next }\n"
                + "    sec ~ /^wallpaper\\.(default|last|monitors\\..+)$/ && /^[ \\t]*path[ \\t]*=/ {\n"
                + "      v = $0; sub(/^[^=]*=[ \\t]*\"/, \"\", v); sub(/\".*$/, \"\", v); print sec \"\\t\" v\n"
                + "    }' \"$f\")\n"
                + "\"\n"
                + "done\n"
                + "if [ -z \"$(printf %s \"$out\" | tr -d ' \\t\\n')\" ]; then\n"
                + "  p=$(swww query 2>/dev/null | sed -n 's/.*image: //p' | head -n1)\n"
                + "  [ -z \"$p\" ] && p=$(awww query 2>/dev/null | sed -n 's/.*image: //p' | head -n1)\n"
                + "  [ -z \"$p\" ] && p=$(hyprctl hyprpaper listactive 2>/dev/null | head -n1 | sed 's/.*= //')\n"
                + "  if [ -z \"$p\" ]; then f=\"$HOME/.config/hypr/hyprpaper.conf\"\n"
                + "    [ -f \"$f\" ] && p=$(grep -E '^[[:space:]]*(path|wallpaper)[[:space:]]*=' \"$f\" | head -n1 | sed -E 's/^[^=]*=[[:space:]]*//; s/^[^,\\/]*,//')\n"
                + "  fi\n"
                + "  p=$(printf %s \"$p\" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')\n"
                + "  [ -n \"$p\" ] && out=\"wallpaper.default$(printf '\\t')$p\"\n"
                + "fi\n"
                + "printf '%s' \"$out\"\n"
            ]
            stdout: StdioCollector {
                onStreamFinished: {
                    var m = {}, lines = text.split("\n");
                    for (var i = 0; i < lines.length; i++) {
                        var k = lines[i].indexOf("\t");
                        if (k <= 0) continue;
                        var key = lines[i].substring(0, k).trim(), val = lines[i].substring(k + 1).trim();
                        if (val !== "" && m[key] === undefined) m[key] = val;
                    }
                    if (JSON.stringify(m) !== JSON.stringify(sharedHub.wallpaperMap)) sharedHub.wallpaperMap = m;
                }
            }
        }

        Timer {
            interval: 4000        // was 15 s: a wallpaper change reaches the glass within a few seconds
            repeat: true
            running: sharedHub.barWantsWallpaper || sharedHub.dockWantsWallpaper || sharedHub.widgetsWantWallpaper
            onTriggered: sharedHub.refreshWallpaper()
        }
    }

    MacBar { id: macBar; hub: sharedHub }
    MacDock { id: macDock; hub: sharedHub; bar: macBar }
    ScreenCorners { hub: sharedHub }
    MacWidgets { id: macWidgets; hub: sharedHub }
    ClockApp { id: clockApp; hub: sharedHub }
    FinderApp { id: finderApp; hub: sharedHub }
    AboutApp { id: aboutApp; hub: sharedHub }
    AirDrop { id: airDrop; hub: sharedHub }
    Reminders { id: remindersApp; hub: sharedHub }
    SetupAssistant { id: welcomeAssistant; hub: sharedHub }
    Desktop { id: desktopIcons; hub: sharedHub }
    MinimizeFx { id: minFx; hub: sharedHub; effect: macDock.minimizeEffect !== undefined ? macDock.minimizeEffect : "genie"; speed: macDock.minimizeSecs !== undefined ? macDock.minimizeSecs : 0.42 }
    WindowBar { id: windowBar; hub: sharedHub }
    WindowDecor { id: windowDecor; hub: sharedHub }
    Installer { id: depsInstaller; hub: sharedHub }
    StageManager { id: stageManager; hub: sharedHub; enabled: macBar.stageManager }
    SiriEdgeGlow { id: siriEdgeGlow; hub: sharedHub }
    TypeToSiri { id: typeToSiri; edgeGlow: siriEdgeGlow; hub: sharedHub }
    SiriAppContent { id: siriApp; hub: sharedHub }
    property var siriAppWindows: []
    Component {
        id: siriAppWindowComponent
        SiriAppContent { hub: sharedHub }
    }

    // qs -c shell27 ipc call siri activate true | false
    // qs -c shell27 ipc call siri toggle
    // qs -c shell27 ipc call siri state "listening" | "thinking" | "speaking" | "idle"
    // qs -c shell27 ipc call siri prompt "<text>"
    // qs -c shell27 ipc call siri response "<text>"
    // qs -c shell27 ipc call siri audioLevel 0.75
    // qs -c shell27 ipc call siri dismiss
    IpcHandler {
        target: "windecor"
        function toggle(): void { windowDecor.enabled = !windowDecor.enabled; }
        function on(): void { windowDecor.enabled = true; }
        function off(): void { windowDecor.enabled = false; }
    }
    IpcHandler {
        target: "windows"
        function raise(addr: string): void { sharedHub.showWindow(addr); }
        function restore(name: string): void { sharedHub.restoreAll(name === "hidden" ? "hidden" : "minimized"); }
        function close_active(): void {
            sharedHub.closeQuietly(function () { Hyprland.dispatch('hl.dsp.window.close()'); });
        }
    }

    IpcHandler {
        target: "siri"
        function activate(on: bool) { siriEdgeGlow.active = on; }
        function toggle() { siriEdgeGlow.active = !siriEdgeGlow.active; }
        function toggle_type() { typeToSiri.toggle(); }
        function voice_toggle() { typeToSiri.toggleVoiceOnly(); }
        function open_type() { typeToSiri.openChat(); }
        function close_type() { typeToSiri.close(); }
        function ask(text: string) { typeToSiri.ask(text); }
        function visual_message(text: string, imagePath: string) {
            typeToSiri.askVisual(text, imagePath, !sharedHub.aiSettings || sharedHub.aiSettings.visualImageInChat);
        }
        function state(st: string) {
            siriEdgeGlow.siriState = st;
            typeToSiri.isThinking = st === "thinking";
        }
        function prompt(text: string) {
            siriEdgeGlow.userPrompt = text;
            typeToSiri.receiveVoicePrompt(text);
        }
        function voice_timeout(reason: string) { typeToSiri.voiceTimeout(reason || ""); }
        function response(text: string) {
            siriEdgeGlow.siriResponse = text;
            typeToSiri.receiveResponse(text);
        }
        function sources(text: string) { typeToSiri.setSources(text); }
        function audioLevel(lvl: real) { siriEdgeGlow.audioLevel = lvl; }
        function dismiss() {
            siriEdgeGlow.dismiss();
            typeToSiri.close();
        }
    }
    IpcHandler {
        target: "siri_app"
        function open() { siriApp.open(); }
        function view(mode: string) { siriApp.setView(mode === "grid"); }
        function response(chatId: string, text: string) { siriApp.receiveResponse(chatId, text); }
        function user_message(chatId: string, text: string) { siriApp.appendMessage(chatId, "user", text, ""); }
        function sources(chatId: string, text: string) { siriApp.setSources(chatId, text); }
        function voice_state(chatId: string, active: bool) { if (siriApp.activeChat === chatId) siriApp.voiceActive = active; }
        function new_window(chatId: string) {
            var app = siriAppWindowComponent.createObject(sharedHub, { "initialChatId": chatId, "openOnStart": true });
            if (app) shellRoot.siriAppWindows = shellRoot.siriAppWindows.concat([app]);
        }
    }

    Component.onCompleted: {
        sharedHub.refreshWallpaper();
        splashClock.start();
        splashProgressAnimation.start();
        sharedHub.bar = macBar;
        sharedHub.dock = macDock;
        sharedHub.widgets = macWidgets;
        sharedHub.about = aboutApp;
        sharedHub.stagemanager = stageManager;
        sharedHub.desktop = desktopIcons;
        sharedHub.siri = siriEdgeGlow;
        sharedHub.siriApp = siriApp;
        sharedHub.typeToSiri = typeToSiri;
        sharedHub.aiSettings = aiSettings;
        siriEdgeGlow.typeToSiri = typeToSiri;
    }

    Variants {
        model: Quickshell.screens
        PanelWindow {
            id: splashWindow
            required property var modelData
            screen: modelData
            anchors { top: true; bottom: true; left: true; right: true }
            exclusionMode: ExclusionMode.Ignore
            color: "transparent"
            visible: true
            mask: Region { }
            WlrLayershell.namespace: "shell27-startup"
            WlrLayershell.layer: WlrLayer.Overlay
            WlrLayershell.keyboardFocus: WlrKeyboardFocus.None

            Item {
                id: splashContent
                anchors.fill: parent
                opacity: shellRoot.startupSplashVisible && shellRoot.startupBackdropReady
                    ? shellRoot.startupSplashOpacity : 0

                Image {
                    id: splashWallpaperImage
                    anchors.fill: parent
                    source: shellRoot.splashWallpaper(modelData.name)
                    fillMode: Image.PreserveAspectCrop
                    asynchronous: true
                    cache: true
                    smooth: true
                    sourceSize.width: Math.max(1, Math.min(width * 1.15, 2560))
                    scale: 1.08
                    onStatusChanged: shellRoot.setSplashImageReady(modelData.name, status === Image.Ready)
                    Component.onCompleted: shellRoot.setSplashImageReady(modelData.name, status === Image.Ready)
                }

                MultiEffect {
                    id: splashBlur
                    anchors.fill: parent
                    source: splashWallpaperImage
                    scale: splashWallpaperImage.scale
                    blurEnabled: true
                    blurMax: 48
                    blur: 0.55
                    autoPaddingEnabled: false
                }

                ShaderEffectSource {
                    id: splashBackdropTexture
                    anchors.fill: parent
                        sourceItem: splashBlur
                        textureSize: Qt.size(Math.max(1, Math.round(width / 2)), Math.max(1, Math.round(height / 2)))
                        live: true
                        mipmap: true
                        visible: false
                }

                Column {
                    id: splashColumn
                    anchors.centerIn: parent
                    width: parent.width - 64
                    spacing: 28

                    Item {
                        id: splashTitleGlass
                        width: parent.width
                        height: Math.max(1, splashTitle.implicitHeight)

                        Text {
                            id: splashTitle
                            anchors.fill: parent
                            text: "shell27 is starting, please be patient..."
                            color: "white"
                            font.family: uiBoldFontLoader.status === FontLoader.Ready ? uiBoldFontLoader.name : "Open Runde Semibold"
                            font.pixelSize: parent.width < 600 ? 40 : 64
                            font.weight: Font.Bold
                            horizontalAlignment: Text.AlignHCenter
                            verticalAlignment: Text.AlignVCenter
                            wrapMode: Text.Wrap
                            renderType: Text.QtRendering
                            visible: false
                        }

                        ShaderEffectSource {
                            id: splashTitleMask
                            sourceItem: splashTitle
                            hideSource: true
                            smooth: true
                            visible: false
                        }

                        MultiEffect {
                            id: splashTitleHeightFx
                            width: splashTitleGlass.width
                            height: splashTitleGlass.height
                            source: splashTitleMask
                            blurEnabled: true
                            blurMax: 16
                            blur: 0.35
                            autoPaddingEnabled: false
                            visible: false
                        }

                        ShaderEffectSource {
                            id: splashTitleHeight
                            sourceItem: splashTitleHeightFx
                            smooth: true
                            visible: false
                        }

                        ShaderEffect {
                            id: splashTitleFx
                            anchors.fill: parent
                            fragmentShader: Qt.resolvedUrl("shaders/glasstext.frag.qsb")
                            readonly property point framePos: {
                                splashContent.width; splashContent.height;
                                splashColumn.x; splashColumn.y;
                                splashTitleGlass.x; splashTitleGlass.y;
                                splashTitleGlass.width; splashTitleGlass.height;
                                return splashTitleFx.mapToItem(splashContent, 0, 0);
                            }
                            property variant src: splashBackdropTexture
                            property variant mask: splashTitleMask
                            property variant hmap: splashTitleHeight
                            property vector2d itemSize: Qt.vector2d(width, height)
                            property vector2d srcSize: Qt.vector2d(splashContent.width, splashContent.height)
                            property vector2d srcOffset: Qt.vector2d(framePos.x, framePos.y)
                            property real mode: 1
                            property real intensity: 0.14
                            property real refract: 8
                            property real bevel: 4.5
                            property color tint: "white"
                            property vector2d lightDir: Qt.vector2d(-0.35, -1)
                            onStatusChanged: if (status === ShaderEffect.Error) console.log("[shell27] splash glass:", log)
                        }

                        Text {
                            anchors.fill: parent
                            text: splashTitle.text
                            color: "white"
                            font: splashTitle.font
                            horizontalAlignment: Text.AlignHCenter
                            verticalAlignment: Text.AlignVCenter
                            wrapMode: Text.Wrap
                            renderType: Text.NativeRendering
                            visible: splashTitleFx.status === ShaderEffect.Error
                        }
                    }

                    Rectangle {
                        width: Math.min(340, parent.width)
                        height: 7
                        radius: 4
                        anchors.horizontalCenter: parent.horizontalCenter
                        color: "#66ffffff"
                        clip: true

                        Rectangle {
                            width: parent.width * shellRoot.startupSplashProgress
                            height: parent.height
                            radius: parent.radius
                            color: "#1685ff"
                        }
                    }
                }
            }
        }
    }

    // reopen settings even when both the Dock and the Menu Bar are disabled:
    //   qs -c shell27 ipc call settings open
    IpcHandler {
        target: "settings"
        function open(): void { macDock.openPrefs(); }
        function toggle(): void { macDock.togglePrefs(); }
        // qs -c shell27 ipc call settings pane wallpaper   (general, dock, menubar, appearance, wallpaper, behavior, apps, about)
        function pane(id: string): void { macDock.openPrefs(id); }
    }
    // qs -c shell27 ipc call bar toggle | qs -c shell27 ipc call dock toggle
    IpcHandler {
        target: "bar"
        function toggle(): void { macBar.barEnabled = !macBar.barEnabled; }
    }
    IpcHandler {
        target: "dock"
        function toggle(): void { macDock.dockEnabled = !macDock.dockEnabled; }
    }
    // qs -c shell27 ipc call clock open | tab alarms | stop | snooze
    IpcHandler {
        target: "clock"
        function open(): void { clockApp.open(); }
        function tab(name: string): void { clockApp.open(name); }
        function stop(): void { clockApp.stopRing(); }
        function snooze(): void { clockApp.snooze(); }
    }
    // qs -c shell27 ipc call about open | close | toggle      (the Apple menu's "About This Linux")
    IpcHandler {
        target: "about"
        function open(): void { aboutApp.open(); }
        function close(): void { aboutApp.close(); }
        function toggle(): void { aboutApp.toggle(); }
    }
    IpcHandler {
        target: "notifications"
        function open(): void { macBar.notifPopRequest(true); }
        function close(): void { macBar.notifPopRequest(false); }
        function clear(): void { macBar.notifClearAnimated(); }
        // the lock screen: a notification swiped away
        function dismiss(id: int): void { macBar.notifDelete(id); macBar.notifUnread = Math.max(0, macBar.notifUnread - 1); }
    }
    // qs -c shell27 ipc call gaming toggle | on | off
    IpcHandler {
        target: "gaming"
        function toggle(): void { macBar.gamingMode = !macBar.gaming; }
        function on(): void { macBar.gamingMode = true; }
        function off(): void { macBar.gamingMode = false; macBar.gamingAutoActive = false; }
    }
    // qs -c <config> ipc call glass captures false   (true to switch window previews back on)
    IpcHandler {
        target: "glass"
        function captures(on: bool): void { macDock.windowCapture = on; }
    }
    // qs -c shell27 ipc call hub toggle | open | close
    IpcHandler {
        target: "hub"
        function toggle(): void { macBar.hubPopRequest("toggle"); }
        function open(): void { macBar.hubPopRequest("open"); }
        function close(): void { macBar.hubPopRequest("close"); }
        function eq(open: bool): void { macBar.earbudsEqExpanded = open; }
    }

   // macOS Stage Manager IPC:
    // qs -c shell27 ipc call stagemanager toggle | on | off | reveal <bool>
    IpcHandler {
        target: "stagemanager"
        function toggle() { macBar.stageManager = !macBar.stageManager; }
        function on() { macBar.stageManager = true; }
        function off() { macBar.stageManager = false; }
        function reveal(on: bool) { stageManager.forceReveal = on; }
        function alwaysShow(on: bool) { stageManager.alwaysShow = on; }
    }
}
