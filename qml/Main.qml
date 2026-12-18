import QtQuick
import QtQuick.Window
import QtQuick.Dialogs
import QtQuick.Controls
import QtQuick.Layouts
import QtMultimedia
import Reel
import SleexUiKit.Appearance
import SleexUiKit.Widgets

Window {
    id: win
    width: 960; height: 580
    minimumWidth: 560; minimumHeight: 340
    visible: true
    color: "black"
    title: name || "Reel"

    // single-object queue so list+index change atomically (avoid a
    // one-frame load of the wrong file when open() reassigns both)
    property var queue: ({ list: [], index: 0 })
    readonly property var list: queue.list
    readonly property int index: queue.index
    readonly property url current: list[index] ?? ""
    readonly property string name: list.length ? decodeURIComponent(current.toString().split("/").pop()) : ""
    readonly property bool playing: player.playbackState === MediaPlayer.PlayingState
    readonly property bool chrome: !playing || idle.running || barHover.hovered || settingsPopup.visible

    // persisted settings (reel/config.json via the Rust backend)
    property bool cfgReady: false
    property bool hoverPreview: true
    property bool subsEnabled: true
    property bool loopOn: false
    property real savedVolume: 1
    property string fgDllPath: ""
    property bool fgEnabled: false
    readonly property bool fgConfigured: fgDllPath !== "" && library.exists(fgDllPath) && library.fgLayerPresent()
    readonly property string fgDllDisplay: decodeURIComponent(fgDllPath.replace("file://", ""))
    readonly property string fgStatus: fgDllPath === "" ? "No DLL selected"
        : !library.exists(fgDllPath) ? "DLL not found at the selected location"
        : !library.fgLayerPresent() ? "lsfg-vk layer not found — install it from lsfg-vk.dev" : ""

    // media info / stats overlay ("i")
    property var meta: ({})
    property bool statsOn: false

    // subtitles
    property var subChoices: [{ key: "off", label: "Off", kind: "off" }]
    property string subChoice: "off"
    property var cues: []
    property string cueText: ""

    // seeking / hover preview
    property bool scrubbing: false
    property int hoverMs: 0
    property int scrubMs: 0
    // position/state to restore after an FG relaunch
    property int resumeMs: -1
    property bool resumePlay: true

    function saveCfg() {
        if (!cfgReady) return;
        library.saveConfig(JSON.stringify({
            hoverPreview: hoverPreview, subsEnabled: subsEnabled,
            loopOn: loopOn, volume: savedVolume,
            fgDllPath: fgDllPath, fgEnabled: fgEnabled
        }));
    }
    onHoverPreviewChanged: {
        saveCfg();
        if (cfgReady) startPreviews();
    }
    onSubsEnabledChanged: {
        saveCfg();
        if (subsEnabled && subChoice === "off") autoSub();
        else updateCue(player.position);
    }
    onLoopOnChanged: saveCfg()
    onFgDllPathChanged: saveCfg()

    function open(target) {
        const r = JSON.parse(library.open(target.toString()));
        queue = ({ list: r.list, index: r.index });
    }
    function toggle() {
        if (!list.length) dialog.open();
        else if (playing) player.pause();
        else player.play();
        idle.restart();
    }
    function seek(ms) { player.position = Math.max(0, Math.min(player.duration, ms)); idle.restart(); }
    // FG lives in the Vulkan layer, loaded at process start: toggling
    // re-execs Reel with the layer env set/unset, resuming in place.
    function toggleFg() {
        if (!fgConfigured) return;
        const was = fgEnabled;
        fgEnabled = !fgEnabled;
        saveCfg();
        const ok = library.relaunchFg(fgDllPath, fgEnabled, current.toString(), Math.round(player.position), playing);
        if (!ok) { fgEnabled = was; saveCfg(); }
    }
    function step(d) { if (list[index + d] !== undefined) queue = ({ list: list, index: index + d }); }
    function volume(d) { audio.muted = false; audio.volume = Math.max(0, Math.min(1, audio.volume + d)); idle.restart(); }
    function speed(d) { player.playbackRate = Math.max(0.5, Math.min(2, player.playbackRate + d)); idle.restart(); }
    function fullscreen() { visibility = visibility === Window.FullScreen ? Window.Windowed : Window.FullScreen; }
    function clock(ms) {
        const s = Math.floor(Math.max(0, ms) / 1000), h = Math.floor(s / 3600);
        const m = Math.floor(s / 60) % 60, sec = String(s % 60).padStart(2, "0");
        return h ? `${h}:${String(m).padStart(2, "0")}:${sec}` : `${m}:${sec}`;
    }

    // ---- subtitles --------------------------------------------------
    function refreshSubs() {
        subChoice = "off"; cues = []; cueText = "";
        const choices = [{ key: "off", label: "Off", kind: "off" }];
        if (current.toString()) {
            let d = {};
            try { d = JSON.parse(library.subs(current.toString())); } catch (e) {}
            // embedded tracks come from the probe already done for stats
            (meta.streams || []).filter(s => s.codec_type === "subtitle").forEach(s => {
                const tags = s.tags || {};
                choices.push({
                    key: "emb:" + s.index,
                    label: `Embedded · ${tags.title || s.codec_name} (${tags.language || "und"})${s.disposition && s.disposition.forced ? " · forced" : ""}`,
                    kind: "embedded", stream: s.index });
            });
            (d.sidecars || []).forEach(s => choices.push({
                key: "side:" + s.path, label: s.name + (s.lang ? ` (${s.lang})` : ""), kind: "sidecar", path: s.path }));
        }
        subChoices = choices; // single assignment so the Repeater rebuilds
        if (subsEnabled) autoSub();
    }
    function autoSub() {
        const side = subChoices.find(c => c.kind === "sidecar");
        if (side) return selectSub(side.key);
        const emb = subChoices.find(c => c.kind === "embedded");
        if (emb) selectSub(emb.key);
    }
    function selectSub(key) {
        subChoice = key;
        const ch = subChoices.find(c => c.key === key);
        if (!ch || ch.kind === "off") { cues = []; cueText = ""; return; }
        const srt = ch.kind === "embedded"
            ? library.extract(current.toString(), ch.stream, "")
            : library.extract(current.toString(), -1, ch.path || "");
        cues = srt ? JSON.parse(library.loadCues(srt)) : [];
        updateCue(player.position);
    }
    function selectExternalSub(url) {
        const key = "ext:" + url;
        if (!subChoices.some(c => c.key === key)) {
            const nm = decodeURIComponent(url.toString().split("/").pop());
            subChoices = subChoices.concat([{ key: key, label: nm, kind: "sidecar", path: url.toString() }]);
        }
        subsEnabled = true;
        selectSub(key);
    }
    function cycleSub() {
        if (!subChoices.length) return;
        const i = subChoices.findIndex(c => c.key === subChoice);
        const next = subChoices[(i + 1) % subChoices.length];
        subsEnabled = true;
        selectSub(next.key);
        idle.restart();
    }
    function currentSubLabel() {
        if (!subsEnabled) return "Off (disabled in Settings)";
        const ch = subChoices.find(c => c.key === subChoice);
        return ch && ch.kind !== "off" ? ch.label : "Off";
    }
    function updateCue(pos) {
        if (!subsEnabled || !cues.length) { cueText = ""; return; }
        let lo = 0, hi = cues.length - 1, found = null;
        while (lo <= hi) {
            const mid = (lo + hi) >> 1, c = cues[mid];
            if (pos < c.start) hi = mid - 1;
            else if (pos >= c.end) lo = mid + 1;
            else { found = c; break; }
        }
        cueText = found ? found.text : "";
    }

    // ---- stats overlay ----------------------------------------------
    function streamOf(type) { return (meta.streams || []).find(s => s.codec_type === type) || {}; }
    function rate(r) {
        if (!r) return "";
        const p = r.split("/").map(Number);
        return p.length === 2 && p[1] ? `${Math.round(p[0] / p[1] * 100) / 100} fps` : r;
    }
    function kbps(v) { return v ? `${Math.round(v / 1000)} kb/s` : ""; }
    // Re-evaluates automatically: it reads player.position and friends,
    // whose change notifications drive the binding.
    function statsText() {
        const f = meta.format || {}, v = streamOf("video"), a = streamOf("audio");
        const streams = meta.streams || [];
        const count = ty => streams.filter(s => s.codec_type === ty).length;
        const lines = [
            name,
            `${clock(player.position)} / ${clock(player.duration)}   ${player.playbackRate}×   vol ${Math.round(audio.volume * 100)}%${audio.muted ? " (muted)" : ""}`,
            `Video    ${v.codec_name || "—"}${v.profile ? " " + v.profile : ""}   ${v.width ? v.width + "×" + v.height : ""}   ${rate(v.avg_frame_rate)}   ${kbps(v.bit_rate)}`,
            `Audio    ${a.codec_name || "—"}${a.profile ? " " + a.profile : ""}   ${a.sample_rate ? Math.round(a.sample_rate / 100) / 10 + " kHz" : ""}${a.channels ? " · " + a.channels + "ch" : ""}   ${kbps(a.bit_rate)}`,
            `Container ${f.format_long_name || f.format_name || "—"}   ${f.size ? Math.round(f.size / 104857.6) / 10 + " MB" : ""}   ${kbps(f.bit_rate)}`,
            `Tracks   ${count("video")} video · ${count("audio")} audio · ${count("subtitle")} subtitle${count("subtitle") !== 1 ? "s" : ""}`,
            `Subtitles ${currentSubLabel()}`
        ];
        if (f.tags && f.tags.title) lines.splice(1, 0, f.tags.title);
        return lines.join("\n");
    }

    // ---- hover preview (pre-generated, lookup only) -----------------
    property string previewSource: ""
    function startPreviews() {
        previewSource = "";
        const d = Math.round(parseFloat((meta.format || {}).duration) * 1000) || 0;
        library.startPreviews(current.toString(), hoverPreview ? d : 0);
    }
    function updatePreview() {
        if (hoverPreview) previewSource = library.preview(hoverMs);
    }
    function hoverTo(ms) {
        hoverMs = ms;
        updatePreview();   // nearest frame, immediately
        dwell.restart();   // exact frame once the pointer rests
    }

    Component.onCompleted: {
        Appearance.themeLoader.filePath = ReelHome + "/.local/state/sleex/user/generated/colors.json";
        try {
            const c = JSON.parse(library.config());
            hoverPreview = c.hoverPreview !== false;
            subsEnabled = c.subsEnabled !== false;
            loopOn = c.loopOn === true;
            savedVolume = typeof c.volume === "number" ? Math.max(0, Math.min(1, c.volume)) : 1;
            fgDllPath = typeof c.fgDllPath === "string" ? c.fgDllPath : "";
            fgEnabled = c.fgEnabled === true;
        } catch (e) {}
        audio.volume = savedVolume;
        cfgReady = true;
        const r = parseInt(ReelResumeMs || "");
        if (!isNaN(r)) { resumeMs = r; resumePlay = ReelResumePlaying === "1"; }
        if (ReelInitial) open(ReelInitial);
    }

    Library { id: library }
    Timer { id: idle; interval: 2200 }
    Timer { id: dwell; interval: 120; onTriggered: if (win.hoverPreview) library.focusPreview(win.hoverMs) }
    // picks up frames that finish while the pointer is still
    Timer { interval: 50; repeat: true; running: previewTip.visible; onTriggered: win.updatePreview() }
    FileDialog {
        id: dialog
        nameFilters: ["Videos (*.mp4 *.mkv *.webm *.mov *.avi *.m4v *.ogv *.wmv *.flv *.ts)", "All files (*)"]
        onAccepted: win.open(selectedFile)
    }
    FileDialog {
        id: subDialog
        title: "Open subtitle file"
        nameFilters: ["Subtitles (*.srt *.vtt *.ass *.ssa)", "All files (*)"]
        onAccepted: win.selectExternalSub(selectedFile)
    }
    FileDialog {
        id: fgDialog
        title: "Select Lossless Scaling DLL (lsfg-vk.dll)"
        nameFilters: ["DLL (*.dll)", "All files (*)"]
        onAccepted: win.fgDllPath = selectedFile.toString()
    }
    MediaPlayer {
        id: player
        source: win.current
        videoOutput: screen
        loops: win.loopOn ? MediaPlayer.Infinite : MediaPlayer.Once
        audioOutput: AudioOutput {
            id: audio
            onVolumeChanged: { win.savedVolume = audio.volume; win.saveCfg(); }
        }
        onSourceChanged: {
            if (!source.toString()) return;
            const t = win.current.toString();
            try { win.meta = JSON.parse(library.probe(t)); } catch (e) { win.meta = ({}); }
            audio.volume = win.savedVolume;
            win.startPreviews();
            win.refreshSubs();
            if (resumeMs < 0) play();
        }
        onPositionChanged: win.updateCue(player.position)
        onMediaStatusChanged: {
            if (mediaStatus === MediaPlayer.EndOfMedia && !win.loopOn) win.step(1)
            if (win.resumeMs >= 0 && (mediaStatus === MediaPlayer.LoadedMedia || mediaStatus === MediaPlayer.BufferedMedia)) {
                const t = win.resumeMs; win.resumeMs = -1;
                player.position = t;
                if (win.resumePlay) player.play();
            }
        }
    }
    VideoOutput { id: screen; anchors.fill: parent }

    MouseArea {
        anchors.fill: parent
        hoverEnabled: true
        cursorShape: win.chrome ? Qt.ArrowCursor : Qt.BlankCursor
        onPositionChanged: idle.restart()
        onClicked: win.toggle()
        // A double click emits two clicked signals; don't toggle a third time.
        onDoubleClicked: win.fullscreen()
        onWheel: (w) => win.volume(w.angleDelta.y > 0 ? 0.05 : -0.05)
    }
    DropArea {
        anchors.fill: parent
        onDropped: (d) => {
            if (!d.hasUrls) return;
            const u = d.urls[0].toString();
            if (/\.(srt|vtt|ass|ssa)$/i.test(u)) win.selectExternalSub(u);
            else win.open(u);
        }
    }

    // Empty / error placeholder
    Column {
        anchors.centerIn: parent
        spacing: 10
        visible: !win.list.length || player.error !== MediaPlayer.NoError
        MaterialSymbol {
            anchors.horizontalCenter: parent.horizontalCenter
            text: player.error !== MediaPlayer.NoError ? "error" : "movie"
            iconSize: 56
            color: Appearance.colors.colPrimary
        }
        Text {
            anchors.horizontalCenter: parent.horizontalCenter
            text: player.error !== MediaPlayer.NoError ? "Can’t play this file. " + player.errorString : "Drop a video here, or click to open one"
            color: "white"
            font.family: Appearance.font.family.main
            font.pixelSize: 14
        }
    }

    // Subtitle overlay
    property real subBottomMargin: chrome ? 124 : 28
    Behavior on subBottomMargin { NumberAnimation { duration: 180 } }
    Rectangle {
        anchors { horizontalCenter: parent.horizontalCenter; bottom: parent.bottom; bottomMargin: win.subBottomMargin }
        width: Math.min(win.width - 64, subText.implicitWidth + 28)
        height: subText.implicitHeight + 16
        radius: 8
        color: "#000000"
        opacity: win.subsEnabled && win.cueText !== "" ? 0.78 : 0
        visible: opacity > 0
        Behavior on opacity { NumberAnimation { duration: 120 } }
        Text {
            id: subText
            anchors.fill: parent
            anchors.margins: 8
            horizontalAlignment: Text.AlignHCenter
            wrapMode: Text.WordWrap
            color: "white"
            font.family: Appearance.font.family.main
            font.pixelSize: 16
            font.bold: true
            text: win.cueText
        }
    }

    // Stats overlay ("i"), mpv-style, top-left
    Rectangle {
        anchors { left: parent.left; top: parent.top; margins: 16 }
        width: statsLabel.implicitWidth + 24
        height: statsLabel.implicitHeight + 18
        radius: 10
        color: "#000000"
        opacity: win.statsOn ? 0.74 : 0
        visible: opacity > 0
        Behavior on opacity { NumberAnimation { duration: 150 } }
        Text {
            id: statsLabel
            anchors.fill: parent
            anchors.margins: 9
            color: "white"
            font.family: "monospace"
            font.pixelSize: 12
            lineHeight: 1.35
            text: win.statsOn ? win.statsText() : ""
        }
    }

    // Floating control capsule
    Rectangle {
        id: bar
        anchors { horizontalCenter: parent.horizontalCenter; bottom: parent.bottom; bottomMargin: 18 }
        width: Math.min(parent.width - 36, 760)
        height: 92
        radius: Appearance.rounding.large
        color: Appearance.colors.colLayer0
        opacity: win.chrome ? 0.94 : 0
        visible: opacity > 0
        Behavior on opacity { NumberAnimation { duration: 200 } }
        HoverHandler { id: barHover }
        MouseArea { anchors.fill: parent; onPositionChanged: idle.restart() } // keep clicks off the video

        // Live hover/scrub preview thumbnail
        Rectangle {
            id: previewTip
            width: 176; height: 118
            radius: 8
            clip: true
            color: Appearance.colors.colLayer1
            border.width: 1
            border.color: Appearance.colors.colOutlineVariant
            x: Math.max(4, Math.min(bar.width - width - 4, seekRow.x + seekArea.x + scrub.hoverX - width / 2))
            y: seekRow.y - height - 8
            opacity: win.hoverPreview && (scrub.containsMouse || scrub.pressed) && player.duration > 0 ? 1 : 0
            visible: opacity > 0
            Behavior on opacity { NumberAnimation { duration: 130 } }
            Image {
                anchors { left: parent.left; right: parent.right; top: parent.top; bottom: pLabel.top }
                fillMode: Image.PreserveAspectFit
                // small local files: load in-frame, so there is no blank flash
                asynchronous: false
                source: win.previewSource
            }
            Rectangle {
                id: pLabel
                anchors { left: parent.left; right: parent.right; bottom: parent.bottom }
                height: 20
                color: "#000000"; opacity: 0.65
                Text {
                    anchors.centerIn: parent
                    color: "white"; font.pixelSize: 11
                    font.family: Appearance.font.family.main
                    text: win.clock(win.hoverMs)
                }
            }
        }

        Item {
            id: seekRow
            anchors { left: parent.left; right: parent.right; top: parent.top; margins: 16; topMargin: 10 }
            height: 26
            // Fixed-width labels: seekArea anchors to their edges, so a
            // width that changed with the text (or with font.bold) would
            // shift the seek geometry mid-hover and make timestamps jump.
            Text {
                id: now
                width: 50
                anchors.verticalCenter: parent.verticalCenter
                horizontalAlignment: Text.AlignLeft
                text: win.clock(win.scrubbing || scrub.containsMouse ? win.hoverMs : player.position)
                color: Appearance.colors.colSubtext
                font.pixelSize: 11
            }
            Text { id: total; width: 50; horizontalAlignment: Text.AlignRight
                anchors { right: parent.right; verticalCenter: parent.verticalCenter }
                text: win.clock(player.duration); color: Appearance.colors.colSubtext; font.pixelSize: 11 }
            Item {
                id: seekArea
                // left/right margins only: `margins: 12` would also inset
                // top/bottom and collapse this item (and its MouseArea) to 0 height
                anchors { left: now.right; right: total.left; leftMargin: 12; rightMargin: 12; top: parent.top; bottom: parent.bottom }
                Rectangle {
                    anchors.verticalCenter: parent.verticalCenter
                    width: parent.width
                    height: scrub.containsMouse || scrub.pressed ? 8 : 4
                    radius: height / 2
                    color: Appearance.colors.colSecondaryContainer
                    Behavior on height { NumberAnimation { duration: 120 } }
                    Rectangle { // buffered
                        width: parent.width * (player.bufferProgress ?? 0)
                        height: parent.height; radius: parent.radius
                        color: Appearance.colors.colOutlineVariant
                        opacity: 0.55
                    }
                    Rectangle { // played / scrub target
                        width: player.duration > 0
                            ? parent.width * (win.scrubbing ? win.scrubMs : player.position) / player.duration : 0
                        height: parent.height; radius: parent.radius
                        color: Appearance.colors.colPrimary
                    }
                    Rectangle { // handle
                        anchors.verticalCenter: parent.verticalCenter
                        x: parent.width * (player.duration > 0
                            ? (win.scrubbing ? win.scrubMs : player.position) / player.duration : 0) - width / 2
                        width: 12; height: 12; radius: 6
                        color: Appearance.colors.colPrimary
                        border.width: 2
                        border.color: Appearance.colors.colOnPrimary
                        opacity: scrub.containsMouse || scrub.pressed ? 1 : 0
                        Behavior on opacity { NumberAnimation { duration: 100 } }
                    }
                }
                MouseArea {
                    id: scrub
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    property real hoverX: 0
                    function at(e) { return Math.max(0, Math.min(width, e.x)); }
                    function toMs(x) { return player.duration > 0 ? Math.round(x / width * player.duration) : 0; }
                    onPressed: (e) => {
                        win.scrubbing = true;
                        hoverX = at(e); win.scrubMs = toMs(hoverX);
                        win.hoverTo(win.scrubMs); idle.restart();
                    }
                    onReleased: { win.seek(win.scrubMs); win.scrubbing = false; }
                    onPositionChanged: (e) => {
                        hoverX = at(e); win.hoverTo(toMs(hoverX));
                        if (pressed) win.scrubMs = win.hoverMs;
                        idle.restart();
                    }
                    onCanceled: win.scrubbing = false
                    onExited: dwell.stop()
                }
            }
        }

        Row {
            anchors { left: parent.left; leftMargin: 14; bottom: parent.bottom; bottomMargin: 10 }
            spacing: 4
            BarButton { glyph: audio.muted || audio.volume === 0 ? "volume_off" : "volume_up"; onActivated: audio.muted = !audio.muted }
            Item {
                width: 80; height: 32
                anchors.verticalCenter: parent.verticalCenter
                Rectangle {
                    anchors.verticalCenter: parent.verticalCenter
                    width: parent.width; height: 4; radius: 2
                    color: Appearance.colors.colSecondaryContainer
                    Rectangle {
                        width: parent.width * audio.volume
                        height: parent.height; radius: parent.radius
                        color: Appearance.colors.colPrimary
                        opacity: audio.muted ? 0.35 : 1
                    }
                    Rectangle {
                        anchors.verticalCenter: parent.verticalCenter
                        x: parent.width * audio.volume - width / 2
                        width: 11; height: 11; radius: 5.5
                        color: Appearance.colors.colPrimary
                        border.width: 2; border.color: Appearance.colors.colOnPrimary
                        opacity: volArea.containsMouse || volArea.pressed ? 1 : 0.85
                    }
                }
                MouseArea {
                    id: volArea
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    function setVol(e) {
                        audio.muted = false;
                        audio.volume = Math.max(0, Math.min(1, e.x / width));
                        idle.restart();
                    }
                    onPressed: (e) => setVol(e)
                    onPositionChanged: (e) => { if (pressed) setVol(e); }
                    onWheel: (w) => win.volume(w.angleDelta.y > 0 ? 0.05 : -0.05)
                }
            }
            Text { anchors.verticalCenter: parent.verticalCenter; text: Math.round(audio.volume * 100) + "%"; color: Appearance.colors.colSubtext; font.pixelSize: 11 }
        }
        Row {
            anchors { horizontalCenter: parent.horizontalCenter; bottom: parent.bottom; bottomMargin: 8 }
            spacing: 8
            BarButton { anchors.verticalCenter: parent.verticalCenter; glyph: "skip_previous"; enabled: win.index > 0; onActivated: win.step(-1) }
            BarButton { implicitWidth: 40; implicitHeight: 40; buttonRadius: 20; active: true; glyph: win.playing ? "pause" : "play_arrow"; onActivated: win.toggle() }
            BarButton { anchors.verticalCenter: parent.verticalCenter; glyph: "skip_next"; enabled: win.index < win.list.length - 1; onActivated: win.step(1) }
        }
        Row {
            anchors { right: parent.right; rightMargin: 14; bottom: parent.bottom; bottomMargin: 10 }
            spacing: 2
            BarButton {
                implicitWidth: 44
                onActivated: player.playbackRate = player.playbackRate >= 2 ? 0.5 : player.playbackRate + 0.25
                Text { anchors.centerIn: parent; text: player.playbackRate + "×"; color: Appearance.colors.colOnLayer0; font.pixelSize: 11 }
            }
            BarButton { glyph: "subtitles"; visible: win.subsEnabled; active: win.subChoice !== "off"; onActivated: win.cycleSub() }
            BarButton { glyph: "slow_motion_video"; visible: win.fgConfigured; active: win.fgEnabled; onActivated: win.toggleFg() }
            BarButton { glyph: "settings"; active: settingsPopup.visible; onActivated: settingsPopup.visible = !settingsPopup.visible }
            BarButton { glyph: "folder_open"; onActivated: dialog.open() }
            BarButton { glyph: win.visibility === Window.FullScreen ? "fullscreen_exit" : "fullscreen"; onActivated: win.fullscreen() }
        }
    }

    // Settings popup
    component SettingRow: Item {
        id: srow
        property alias label: lbl.text
        property string hint: ""
        property bool checked: false
        signal toggled(bool c)
        implicitWidth: 280; implicitHeight: 34
        Text {
            id: lbl
            anchors { left: parent.left; verticalCenter: parent.verticalCenter }
            width: parent.width - 64
            elide: Text.ElideRight
            color: Appearance.colors.colOnLayer0
            font.family: Appearance.font.family.main
            font.pixelSize: 13
        }
        StyledSwitch {
            anchors { right: parent.right; verticalCenter: parent.verticalCenter }
            scale: 0.75
            checked: srow.checked
            onToggled: srow.toggled(checked)
        }
        Text {
            visible: srow.hint !== ""
            anchors { left: parent.left; bottom: parent.bottom; bottomMargin: -2 }
            text: srow.hint
            color: Appearance.colors.colSubtext
            font.family: Appearance.font.family.main
            font.pixelSize: 10
        }
    }

    Popup {
        id: settingsPopup
        width: 320
        height: Math.max(300, Math.min(win.height - 140, 360 + (win.subsEnabled ? 150 : 0) + (win.fgConfigured ? 0 : 85)))
        padding: 0
        modal: true
        closePolicy: Popup.CloseOnPressOutside | Popup.CloseOnEscape
        x: Math.max(8, win.width - width - 18)
        y: Math.max(8, bar.y - height - 10)
        background: Rectangle {
            radius: Appearance.rounding.large
            color: Appearance.colors.colLayer0
            border.width: 1
            border.color: Appearance.colors.colLayer0Border
        }
        enter: Transition { NumberAnimation { property: "opacity"; from: 0; to: 1; duration: 140 } }
        exit: Transition { NumberAnimation { property: "opacity"; from: 1; to: 0; duration: 100 } }

        ColumnLayout {
            anchors.fill: parent
            anchors.margins: 16
            spacing: 8

            RowLayout {
                Layout.fillWidth: true
                Text {
                    text: "Settings"
                    color: Appearance.colors.colOnLayer0
                    font.family: Appearance.font.family.main
                    font.pixelSize: 16
                    font.bold: true
                    Layout.fillWidth: true
                }
                BarButton { glyph: "close"; onActivated: settingsPopup.close() }
            }

            SettingRow {
                Layout.fillWidth: true
                label: "Hover preview"
                hint: "Frame preview when hovering the seek bar"
                checked: win.hoverPreview
                onToggled: (c) => win.hoverPreview = c
            }
            SettingRow {
                Layout.fillWidth: true
                label: "Subtitles"
                hint: "Auto-load sidecar or embedded subtitles"
                checked: win.subsEnabled
                onToggled: (c) => win.subsEnabled = c
            }
            SettingRow {
                Layout.fillWidth: true
                label: "Loop playback"
                checked: win.loopOn
                onToggled: (c) => win.loopOn = c
            }
            SettingRow {
                Layout.fillWidth: true
                label: "Show media stats"
                checked: win.statsOn
                onToggled: (c) => win.statsOn = c
            }

            // Frame generation: setup block is shown only while FG is not
            // properly configured; afterwards just the enable switch remains.
            Text {
                text: "Frame Generation"
                color: Appearance.colors.colSubtext
                font.family: Appearance.font.family.main
                font.pixelSize: 11
            }
            SettingRow {
                visible: win.fgConfigured
                Layout.fillWidth: true
                label: "Enable frame generation"
                checked: win.fgEnabled
                onToggled: (c) => { if (c !== win.fgEnabled) win.toggleFg(); }
            }
            RowLayout {
                visible: win.fgConfigured
                Layout.fillWidth: true
                Text {
                    Layout.fillWidth: true
                    text: win.fgDllDisplay
                    elide: Text.ElideLeft
                    color: Appearance.colors.colSubtext
                    font.family: Appearance.font.family.main
                    font.pixelSize: 10
                }
                BarButton { glyph: "close"; onActivated: win.fgDllPath = "" }
            }
            Text {
                visible: !win.fgConfigured
                Layout.fillWidth: true
                wrapMode: Text.WordWrap
                text: win.fgStatus
                color: Appearance.colors.colSubtext
                font.family: Appearance.font.family.main
                font.pixelSize: 11
            }
            Item {
                visible: !win.fgConfigured
                Layout.fillWidth: true
                implicitHeight: 30
                MaterialSymbol {
                    anchors { left: parent.left; verticalCenter: parent.verticalCenter }
                    text: "folder_open"; iconSize: 17
                    color: Appearance.colors.colSubtext
                }
                Text {
                    anchors { left: parent.left; leftMargin: 26; verticalCenter: parent.verticalCenter }
                    text: "Select lsfg-vk.dll…"
                    color: Appearance.colors.colOnLayer0
                    font.family: Appearance.font.family.main
                    font.pixelSize: 12
                }
                MouseArea {
                    anchors.fill: parent
                    cursorShape: Qt.PointingHandCursor
                    onClicked: fgDialog.open()
                }
            }
            Text {
                visible: !win.fgConfigured && win.fgDllPath !== ""
                Layout.fillWidth: true
                text: win.fgDllDisplay
                elide: Text.ElideLeft
                color: Appearance.colors.colSubtext
                font.family: Appearance.font.family.main
                font.pixelSize: 10
            }

            Rectangle { Layout.fillWidth: true; implicitHeight: 1; color: Appearance.colors.colOutlineVariant; visible: win.subsEnabled }

            Text {
                visible: win.subsEnabled
                text: "Subtitle track"
                color: Appearance.colors.colSubtext
                font.family: Appearance.font.family.main
                font.pixelSize: 11
            }
            Flickable {
                visible: win.subsEnabled
                Layout.fillWidth: true
                Layout.fillHeight: true
                clip: true
                contentWidth: width
                contentHeight: subCol.implicitHeight
                boundsBehavior: Flickable.StopAtBounds
                Column {
                    id: subCol
                    width: parent.width
                    spacing: 2
                    Repeater {
                        model: win.subChoices
                        Item {
                            width: subCol.width; height: 30
                            readonly property bool sel: win.subsEnabled && modelData.key === win.subChoice
                            MaterialSymbol {
                                anchors { left: parent.left; verticalCenter: parent.verticalCenter }
                                text: sel ? "radio_button_checked" : "radio_button_unchecked"
                                iconSize: 17
                                color: sel ? Appearance.colors.colPrimary : Appearance.colors.colSubtext
                            }
                            Text {
                                anchors { left: parent.left; leftMargin: 26; right: parent.right; verticalCenter: parent.verticalCenter }
                                text: modelData.label
                                elide: Text.ElideRight
                                color: Appearance.colors.colOnLayer0
                                font.family: Appearance.font.family.main
                                font.pixelSize: 12
                            }
                            MouseArea {
                                anchors.fill: parent
                                cursorShape: Qt.PointingHandCursor
                                onClicked: { win.subsEnabled = true; win.selectSub(modelData.key); }
                            }
                        }
                    }
                    Text {
                        visible: win.subChoices.length <= 1
                        width: subCol.width
                        wrapMode: Text.WordWrap
                        text: "No subtitle tracks found. Sidecar .srt / .vtt / .ass files next to the video are picked up automatically."
                        color: Appearance.colors.colSubtext
                        font.family: Appearance.font.family.main
                        font.pixelSize: 11
                    }
                    Item {
                        width: subCol.width; height: 30
                        MaterialSymbol {
                            anchors { left: parent.left; verticalCenter: parent.verticalCenter }
                            text: "folder_open"; iconSize: 17
                            color: Appearance.colors.colSubtext
                        }
                        Text {
                            anchors { left: parent.left; leftMargin: 26; verticalCenter: parent.verticalCenter }
                            text: "Open subtitle file…"
                            color: Appearance.colors.colOnLayer0
                            font.family: Appearance.font.family.main
                            font.pixelSize: 12
                        }
                        MouseArea {
                            anchors.fill: parent
                            cursorShape: Qt.PointingHandCursor
                            onClicked: subDialog.open()
                        }
                    }
                }
            }
        }
    }

    Shortcut { sequences: ["Space", "k"]; onActivated: win.toggle() }
    Shortcut { sequence: "Left"; onActivated: win.seek(player.position - 5000) }
    Shortcut { sequence: "Right"; onActivated: win.seek(player.position + 5000) }
    Shortcut { sequence: "j"; onActivated: win.seek(player.position - 10000) }
    Shortcut { sequence: "l"; onActivated: win.seek(player.position + 10000) }
    Shortcut { sequence: "Up"; onActivated: win.volume(0.05) }
    Shortcut { sequence: "Down"; onActivated: win.volume(-0.05) }
    Shortcut { sequence: "m"; onActivated: audio.muted = !audio.muted }
    Shortcut { sequence: "f"; onActivated: win.fullscreen() }
    Shortcut { sequence: "Escape"; onActivated: win.visibility = Window.Windowed }
    Shortcut { sequence: "n"; onActivated: win.step(1) }
    Shortcut { sequence: "p"; onActivated: win.step(-1) }
    Shortcut { sequence: "["; onActivated: win.speed(-0.25) }
    Shortcut { sequence: "]"; onActivated: win.speed(0.25) }
    Shortcut { sequence: "i"; onActivated: win.statsOn = !win.statsOn }
    Shortcut { sequence: "s"; onActivated: win.cycleSub() }
    Shortcut { sequence: "g"; onActivated: win.toggleFg() }
    Shortcut { sequence: ","; onActivated: settingsPopup.visible = !settingsPopup.visible }
    Shortcut { sequences: [StandardKey.Open]; onActivated: dialog.open() }
}
