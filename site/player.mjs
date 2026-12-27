import { randomGame } from "./hub.mjs";
import { Buttons, createZaza } from "./zaza.mjs";

const $ = selector => document.querySelector(selector);
const home = $("#home");
function updateHeader() {
    home.classList.toggle("compact", scrollY > 64);
}
addEventListener("scroll", updateHeader, { passive:true });
updateHeader();

const canvas = $("canvas");
const screen = canvas.getContext("2d");
const status = $("#status");

const zeleste = {
    file: "zeleste.gba",
    title: "Zeleste",
    author: "braheezy",
    url: "https://github.com/braheezy/zeleste",
    instructions: "Move with the D-pad and jump with A.",
    credits: "Unofficial GBA demake of Celeste by Maddy Thorson and Noel Berry. Original music by Lena Raine. Celeste belongs to Extremely OK Games / Maddy Makes Games.",
};
const keys = { KeyZ:"A", KeyX:"B", KeyQ:"L", KeyE:"R", Enter:"START", Backspace:"SELECT",
    ArrowUp:"UP", ArrowDown:"DOWN", ArrowLeft:"LEFT", ArrowRight:"RIGHT" };
let session, loading = false, paused = false, muted = false;
const held = new Map();
for (const type of ["keydown","keyup"]) {
    addEventListener(type, event => {
        if (!session || session.demo || !keys[event.code]) return;
        if (type === "keyup") held.delete(event.code);
        if (paused || event.metaKey || event.ctrlKey || event.altKey ||
            (event.code === "Enter" && event.target.closest("button"))) return;
        event.preventDefault();
        if (type === "keydown") held.set(event.code, Buttons[keys[event.code]]);
    });
}
for (const button of document.querySelectorAll("[data-key]")) {
    button.onpointerdown = event => {
        button.setPointerCapture(event.pointerId);
        held.set(event.pointerId, Buttons[button.dataset.key]);
    };
    button.onlostpointercapture = event => held.delete(event.pointerId);
}
addEventListener("blur", () => held.clear());

function persist() {
    if (!session || !session.saveKey) return;
    try {
        const bytes = session.emu.readSave();
        if (!bytes.length) return;
        let binary = "";
        for (const byte of bytes) binary += String.fromCharCode(byte);
        const encoded = btoa(binary);
        if (encoded === session.saved) return;
        localStorage.setItem(session.saveKey, encoded);
        session.saved = encoded;
    } catch {
        status.textContent = "Couldn’t save progress. Check your browser’s storage settings.";
    }
}
setInterval(persist, 2000);
addEventListener("pagehide", persist);
document.addEventListener("visibilitychange", () => {
    if (session?.demo) {
        if (document.hidden) session.audio?.suspend();
        else if (!paused) {
            session.deadline = performance.now();
            session.audio?.resume();
        }
        return;
    }
    if (document.hidden && session) {
        persist();
        setPaused(true);
    }
});

function setPaused(value) {
    paused = value;
    held.clear();
    $("#pause").textContent = paused ? "Resume" : "Pause";
    if (paused) session.audio?.suspend();
    else {
        session.deadline = performance.now();
        session.audio?.resume();
        if (!session.demo) canvas.focus({preventScroll:true});
    }
}
$("#pause").onclick = () => setPaused(!paused);
const volume = $("#volume");
const volumeKey = "zaza:demo-volume";
try {
    const saved = localStorage.getItem(volumeKey);
    if (saved !== null && /^(100|[1-9]?\d)$/.test(saved)) volume.value = saved;
} catch { /* Storage can be disabled. Keep the default volume. */ }

function saveVolume() {
    try {
        localStorage.setItem(volumeKey, volume.value);
    } catch { /* The slider still works for this visit. */ }
}

function setMuted(value) {
    if (session.demo && !session.audio) {
        session.audio = new AudioContext();
        session.gain = session.audio.createGain();
        session.gain.connect(session.audio.destination);
        session.audio.resume();
        if (paused) setPaused(false);
    }
    muted = value;
    $("#mute").textContent = muted ? "Unmute" : "Mute";
    session.gain.gain.value = muted ? 0 : session.demo ? volume.valueAsNumber / 100 : .6;
}
volume.oninput = () => {
    setMuted(volume.valueAsNumber === 0);
    saveVolume();
};
$("#mute").onclick = () => {
    if (session.demo && muted && !volume.valueAsNumber) {
        volume.value = volume.defaultValue;
        saveVolume();
    }
    setMuted(!muted);
    canvas.focus({preventScroll:true});
};

function queueAudio(pcm) {
    const { audio, emu, gain } = session;
    if (!pcm.length || muted || audio?.state !== "running") return;
    const now = audio.currentTime;
    if (session.audioEnd > now + .12) return;
    const buffer = audio.createBuffer(2, pcm.length / 2, emu.sampleRate);
    for (let channel = 0; channel < 2; channel++) {
        const output = buffer.getChannelData(channel);
        for (let i = 0; i < output.length; i++) output[i] = pcm[i*2+channel]/32768;
    }
    const source = audio.createBufferSource();
    source.buffer = buffer;
    source.connect(gain);
    if (session.audioEnd < now) session.audioEnd = now + .04;
    source.start(session.audioEnd);
    session.audioEnd += buffer.duration;
}

function update(now) {
    requestAnimationFrame(update);
    if (!session || paused || document.hidden) return;
    const { emu } = session;
    let mask = 0;
    for (const button of held.values()) mask |= button;
    session.deadline = Math.max(session.deadline, now - 3*emu.framePeriodMs);
    try {
        let frame;
        while (now >= session.deadline) {
            frame = emu.step(mask);
            queueAudio(frame.pcm);
            session.deadline += emu.framePeriodMs;
        }
        if (frame) screen.putImageData(new ImageData(frame.rgba, emu.width, emu.height),0,0);
    } catch {
        setPaused(true);
        status.textContent = "The game stopped. Try another ROM or report a bug below.";
    }
}
requestAnimationFrame(update);

// A player-selected ROM always takes priority, even if the demo fetch finishes last.
async function startDemo() {
    const response = await fetch("sunset.gba");
    if (!response.ok) throw new Error("Demo unavailable");
    const rom = new Uint8Array(await response.arrayBuffer());
    if (session) return;
    const emu = await createZaza(rom);
    if (session) return;
    muted = true;
    session = { demo:true, emu, deadline:performance.now(), audioEnd:0 };
    $("#bar").hidden = false;
    volume.hidden = $("#mute").hidden = !window.AudioContext;
    $("#mute").textContent = "Unmute";
    $("#soundtrack").hidden = false;
    if (matchMedia("(prefers-reduced-motion: reduce)").matches) {
        let frame;
        for (let i=0; i<12; i++) frame = emu.step();
        screen.putImageData(new ImageData(frame.rgba, emu.width, emu.height),0,0);
        setPaused(true);
    }
}
startDemo().catch(() => {
    if (!session && !loading) status.textContent = "Demo unavailable. You can still open a game.";
});

async function load(file, chooseGame) {
    if (loading) return;
    if (!chooseGame && (!file?.name.match(/\.gba$/i) || file.size < 192 || file.size > 64*1024*1024)) {
        status.textContent = "Choose an uncompressed .gba file up to 64 MB.";
        return;
    }
    loading = $("#open").disabled = $("#random").disabled = true;
    status.textContent = "Loading…";
    let audio;
    try {
        if (window.AudioContext) {
            audio = new AudioContext();
            await audio.resume();
        }
        const game = await chooseGame?.();
        if (game) {
            status.textContent = "Loading " + game.title + "…";
            file = await fetch(game.file, { signal: AbortSignal.timeout(45000) });
            if (!file.ok) throw new Error("Couldn’t download the game. Try again.");
        }
        const rom = new Uint8Array(await file.arrayBuffer());
        const emu = await createZaza(rom);
        const gain = audio?.createGain();
        if (gain) {
            gain.gain.value = !session?.demo && muted ? 0 : .6;
            gain.connect(audio.destination);
        }
        const digest = await crypto.subtle.digest("SHA-256",rom);
        let saveKey = "zaza.battery:" + btoa(String.fromCharCode(...new Uint8Array(digest)));
        persist();
        let saved;
        status.textContent = "";
        try {
            saved = localStorage.getItem(saveKey);
            if (saved) emu.loadSave(Uint8Array.from(atob(saved), c => c.charCodeAt(0)));
        } catch {
            saveKey = null;
            status.textContent = "Save unavailable. Progress won’t be stored for this session.";
        }
        if (session?.demo) muted = false;
        volume.hidden = $("#soundtrack").hidden = true;
        $("#mute").textContent = muted ? "Unmute" : "Mute";
        session?.audio?.close();
        session = { game, emu, audio, gain, audioEnd:0, saved, saveKey };
        $("#bar").hidden = $("#touch").hidden = false;
        $("#title").hidden = false;
        $("#title").textContent = game?.title ?? file.name;
        $("#credit").hidden = !game;
        if (game) {
            $("#credit a").href = game.url;
            $("#credit a").textContent = game.title + " by " + game.author;
            $("#credit span").textContent = " · " + [game.instructions, game.credits].filter(Boolean).join(" ");
            $("#website").hidden = !game.website;
            if (game.website) $("#website").href = game.website;
        }
        canvas.scrollIntoView({block:"nearest"});
        $("#mute").hidden = !gain;
        setPaused(false);
    } catch (error) {
        audio?.close();
        status.textContent = "Couldn’t open the game. " + error.message;
    } finally {
        loading = $("#open").disabled = $("#random").disabled = false;
    }
}
$("#open").onclick = () => $("input[type=file]").click();
$("input[type=file]").onchange = event => {
    if (event.target.files.length) load(event.target.files[0]);
    event.target.value = "";
};
$("#random").onclick = () => load(null, () => Math.random() < 0.1 ? zeleste : randomGame());
canvas.ondragover = event => { event.preventDefault(); canvas.classList.add("drag"); };
canvas.ondragleave = () => canvas.classList.remove("drag");
canvas.ondrop = event => {
    event.preventDefault();
    canvas.classList.remove("drag");
    load(event.dataTransfer.files[0]);
};
for (const button of document.querySelectorAll(".command button")) {
    const code = button.parentElement.querySelector("code");
    button.onclick = async () => {
        try {
            await navigator.clipboard.writeText(code.textContent);
            button.textContent = "Copied";
        } catch {
            getSelection().selectAllChildren(code);
            button.textContent = "Selected";
        }
        setTimeout(() => button.textContent = "Copy", 1800);
    };
}
