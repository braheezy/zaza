import { randomGame } from "./hub.mjs";
import { Buttons, createZaza } from "./zaza.mjs";

const $ = selector => document.querySelector(selector);
const canvas = $("canvas");
const screen = canvas.getContext("2d");
const status = $("#status");

// Draw the idle screen at native resolution so it scales like a GBA frame.
function titleScreen() {
    function paint(color, x, y, width, height) {
        screen.fillStyle = color;
        screen.fillRect(x, y, width, height);
    }
    const ink = "#231f39", cream = "#fff1c9";
    const bands = ["#383054","#493862","#674770","#895377","#b56679","#db8075","#f49e73","#ffc580"];
    bands.forEach((color, i) => paint(color, 0, i*13, 240, 160));
    let seed = 123;
    const random = n => {
        seed = (seed*16807)%2147483647;
        return Math.floor(n*seed/2147483647);
    };
    for (let i=0; i<68; i++) {
        const x=random(240), y=random(66);
        paint(cream,x,y,1,1);
        if (i%9 === 0) {
            paint(cream,x-1,y,3,1);
            paint(cream,x,y-2,1,5);
        }
    }
    for (let y=-19; y<17; y++) {
        const w=Math.round(Math.sqrt(19*19-y*y));
        paint(cream,120-w,94+y,w*2,1);
    }
    for (const [color, base, phase] of [["#986080",86,14],["#604568",95,0],["#393052",106,8]]) {
        for (let x=0; x<240; x++) {
            const y=base+Math.round(22-Math.abs(120-x)*.33+5*Math.sin((x+phase)/9))+random(2);
            paint(color,x,y,1,110-y);
        }
    }
    paint("#71527a",0,110,240,50);
    for (let i=0; i<210; i++) {
        const y=random(50);
        paint("#493862",random(240),110+y,random(21),1);
        paint(y<12 ? cream : "#f49e73",106+random(22),110+y,random(10),1);
    }
    for (const side of [0,1]) {
        for (let x=0; x<110; x++) {
            const col=side ? 239-x : x;
            const ground=Math.floor(109+x*.53)+random(3);
            paint(ink,col,ground,1,60);
            if (x%7) continue;
            const h=random(33)+39-Math.floor(x*.6);
            for (let j=0; j<h; j++) {
                const w=Math.floor(j*.17*(1-(j%9)/22));
                paint(ink,col-w,ground-h+j,w*2+1,1);
            }
        }
    }
    const glyphs = {z:[127,127,7,14,28,56,112,127,127],a:[62,127,3,63,127,99,99,127,59]};
    for (const [offset,color] of [[4,ink],[0,cream]]) {
        [..."zaza"].forEach((letter,i) => glyphs[letter].forEach((bits,y) => {
            for (let x=0; x<7; x++) if (bits & (64>>x)) paint(color,58+32*i+x*4,25+y*4+offset,4,4);
        }));
    }
}
titleScreen();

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
        if (!session || !keys[event.code]) return;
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
        canvas.focus({preventScroll:true});
    }
}
$("#pause").onclick = () => setPaused(!paused);
$("#mute").onclick = () => {
    muted = !muted;
    $("#mute").textContent = muted ? "Unmute" : "Mute";
    session.gain.gain.value = muted ? 0 : .6;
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
    if (!session || paused) return;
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
            gain.gain.value = muted ? 0 : .6;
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
        session?.audio?.close();
        session = { game, emu, audio, gain, audioEnd:0, saved, saveKey };
        $("#bar").hidden = $("#touch").hidden = false;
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
$("#open").onclick = () => $("input").click();
$("input").onchange = event => {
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
$("#copy").onclick = async event => {
    const button = event.currentTarget;
    try {
        await navigator.clipboard.writeText($(".command code").textContent);
        button.textContent = "Copied";
    } catch {
        getSelection().selectAllChildren($(".command code"));
        button.textContent = "Selected";
    }
    setTimeout(() => button.textContent = "Copy", 1800);
};
