import { writeFileSync } from "node:fs";

const frames = 512;
const night = [0x0b102b,0x10183a,0x172047,0x1e2b55,0x283862,0x354877,0x49608a,0x647fa1,
    0x364671,0x232f55,0x151d3b,0x090e24];
const dusk = [0x383054,0x493862,0x674770,0x895377,0xb56679,0xdb8075,0xf49e73,0xffc580,
    0x986080,0x604568,0x393052,0x231f39];
const day = [0x2465ac,0x307ec1,0x4296d2,0x61acde,0x7bc6e4,0x9edeea,0xc2ebeb,0xfff3cd,
    0x81a7bc,0x497799,0x2a506b,0x143044];

const clamp = x => Math.max(0, Math.min(1,x));
function mix(a,b,f) {
    return [0,8,16].reduce((rgb,shift) => rgb | (Math.round(
        ((a>>shift)&255)*(1-f) + ((b>>shift)&255)*f
    ) << shift),0);
}

function draw(frame) {
    const phase = frame*2*Math.PI/frames;
    const t = phase*4;
    // Leave a short twilight between the two crossings of the horizon.
    const elevation = -Math.sin(phase - .49);
    const darkness = clamp((.46-elevation)/1.05);
    const daylight = clamp((elevation-.46)/.48);
    const palette = dusk.map((c,i) => mix(mix(c,night[i],darkness),day[i],daylight));
    const ink = 11, cream = 12, disc = 13, halo = 14;
    palette[cream] = 0xfff1c9;
    const moon = elevation < 0;
    palette[disc] = moon ? 0xe0faff : mix(0xffefb5,0xffffed,daylight);
    palette[halo] = moon ? 0x93c8e7 : mix(0xffca79,0xfff6ad,daylight);
    const stars = palette.length;
    for (const sky of palette.slice(0,8)) {
        for (const brightness of [.38,.68,1]) {
            palette.push(mix(sky,0xfff6df,brightness*clamp((.62-elevation)*3)));
        }
    }
    // Two reflected palettes for ripple troughs and crests.
    const reflection = palette.length;
    const lake = mix(palette[2],palette[10],.55);
    for (const strength of [.48,.8]) {
        for (const color of palette.slice(0,reflection)) palette.push(mix(lake,color,strength));
    }
    const pixels = new Uint8Array(240*160);
    function paint(color, x, y, width, height) {
        if (x>=240 || x+width<=0) return;
        for (let row=Math.max(0,y); row<Math.min(160,y+height); row++) {
            pixels.fill(color, row*240+Math.max(0,x), row*240+Math.min(240,x+width));
        }
    }
    // Interlock adjacent inks in short horizontal stitches. Leave a few rows
    // of solid color between transitions so the sky still reads in bands.
    const stitches = [
        "#...............",
        "....#.......#...",
        "#.......#.......",
        "..#...#...#...#.",
        "#...#.#.#...#.#.",
        ".#.#.#.#.#.#.#.#",
        "#.#.#.#.#.#.#.#.",
        "##.#.#.###.#.#.#",
        "#.###.###.###.##",
        "###.#######.####",
        "#####.#######.##",
        "###########.####",
    ];

    for (let i=1; i<8; i++) {
        const edge = i*13;
        paint(i,0,edge+6,240,110-edge-6);
        stitches.forEach((row,y) => {
            for (let x=0; x<240; x++) {
                if (row[(x+i*5)%16] === "#") paint(i,x,edge-6+y,1,1);
            }
        });
    }
    let seed = 123;
    const random = n => {
        seed = (seed*16807)%2147483647;
        return Math.floor(n*seed/2147483647);
    };
    for (let i=0; i<68; i++) {
        const x=random(240), y=random(66);
        const glow = Math.sin(t*(2+i%4)+i*2.4);
        function sparkle(x,y) {
            if (x<0 || x>=240 || y<0) return;
            const i = y*240+x;
            if (pixels[i]<8) pixels[i] = stars + pixels[i]*3 + (glow>.5 ? 2 : glow>-.6 ? 1 : 0);
        }
        sparkle(x,y);
        if (i%9 === 0 && glow > -.6) {
            sparkle(x-1,y);
            sparkle(x+1,y);
            sparkle(x,y-1);
            sparkle(x,y+1);
            if (glow>.72) {
                sparkle(x,y-2);
                sparkle(x,y+2);
            }
        }
    }
    const radius = moon ? 12 : 19;
    const cy = 110+radius+4-Math.round((75+radius-18)*Math.abs(elevation));
    for (let y=-radius-1; y<=radius+1; y++) {
        if (cy+y>=110) continue;
        for (const r of [radius+1,radius]) {
            if (Math.abs(y)>r) continue;
            const w=Math.floor(Math.sqrt(r*r-y*y));
            paint(r===radius ? disc : halo,120-w,cy+y,2*w+1,1);
        }
    }
    for (const [color, base, phase] of [[8,86,14],[9,95,0],[10,106,8]]) {
        for (let x=0; x<240; x++) {
            const y=base+Math.round(22-Math.abs(120-x)*.33+5*Math.sin((x+phase)/9))+random(2);
            paint(color,x,y,1,110-y);
        }
    }
    // Sample the unobscured landscape before adding the near bank and lettering.
    // Each short facet shares a slope. Steeper slopes stretch the light path
    // towards the viewer, while calm facets mirror the distant ridgelines.
    for (let depth=0; depth<50; depth++) {
        const wave = Math.sin(2*t-depth*.64);
        for (let x=0; x<240;) {
            const end = Math.min(240,x+4+random(13));
            const slope = Math.sin(t+random(32))*.58 + wave*.42;
            const dx = Math.round((2+depth*.16)*slope);
            const sy = Math.min(109,109-Math.round(depth*(1.19+slope*.91)));
            const tint = slope>-.15 ? 2*reflection : reflection;
            for (; x<end; x++) {
                const source = pixels[sy*240+Math.max(0,Math.min(239,x+dx))];
                pixels[(110+depth)*240+x] = source===disc && slope>.28 ? disc : source+tint;
            }
        }
    }
    for (const side of [0,1]) {
        for (let x=0; x<110; x++) {
            const col=side ? 239-x : x;
            const ground=Math.floor(109+x*.53)+random(3);
            paint(ink,col,ground,1,60);
            if (x%7) continue;
            const h=random(33)+39-Math.floor(x*.6);
            for (let j=0; j<h; j++) {
                // Stagger the tiers so silhouettes read as firs even at native size.
                const tier = (j+Math.floor(j/8)*2)%10;
                const w=Math.floor(j*.17*(.65+tier*.055));
                paint(ink,col-w,ground-h+j,w*2+1,1);
            }
        }
    }
    const glyphs = {z:[127,127,7,14,28,56,112,127,127],a:[62,127,3,63,127,99,99,127,59]};
    for (const [offset,color] of [[3,ink],[0,cream]]) {
        [..."zaza"].forEach((letter,i) => glyphs[letter].forEach((bits,y) => {
            for (let x=0; x<7; x++) if (bits & (64>>x)) paint(color,74+24*i+x*3,7+y*3+offset,3,3);
        }));
    }
    return {
        colors: palette.map(rgb => (rgb>>19) | ((rgb>>6)&992) | ((rgb<<7)&31744)),
        pixels: new Uint16Array(pixels.buffer),
    };
}

// Mode 4 stores two adjacent indices per VRAM write. The first palette and
// bitmap are followed by palette + sparse halfword changes through the wrap.
const first = draw(0);
const words = [first.colors.length,frames,...first.colors,...first.pixels];
let previous = first;
for (let frame=1; frame<=frames; frame++) {
    const next = frame===frames ? first : draw(frame);
    words.push(...next.colors);
    for (let i=0; i<next.pixels.length; i++) {
        if (previous.pixels[i] !== next.pixels[i]) words.push(i,next.pixels[i]);
    }
    words.push(0xffff);
    previous = next;
}
const bytes = Buffer.alloc(words.length*2);
words.forEach((word,i) => bytes.writeUInt16LE(word,i*2));
writeFileSync(process.argv[2],bytes);
