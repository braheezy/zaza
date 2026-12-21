import { writeFileSync } from "node:fs";

function draw(t) {
    const pixels = new Uint16Array(240*160);
    function paint(color, x, y, width, height) {
        const rgb = parseInt(color.slice(1),16);
        const bgr555 = (rgb>>19) | ((rgb>>6)&992) | ((rgb<<7)&31744);
        for (let row=Math.max(0,y); row<Math.min(160,y+height); row++) {
            pixels.fill(bgr555, row*240+Math.max(0,x), row*240+Math.min(240,x+width));
        }
    }
    const ink = "#231f39", cream = "#fff1c9";
    const bands = ["#383054","#493862","#674770","#895377","#b56679","#db8075","#f49e73","#ffc580"];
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
    paint(bands[0],0,0,240,110);
    for (let i=1; i<bands.length; i++) {
        const edge = i*13;
        paint(bands[i],0,edge+6,240,110-edge-6);
        stitches.forEach((row,y) => {
            for (let x=0; x<240; x++) {
                if (row[(x+i*5)%16] === "#") paint(bands[i],x,edge-6+y,1,1);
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
        const light = glow > .5 ? cream : glow > -.6 ? "#e7b7b1" : "#b18eab";
        paint(light,x,y,1,1);
        if (i%9 === 0 && glow > -.6) {
            paint(light,x-1,y,3,1);
            paint(light,x,y-1,1,3);
            if (glow > .72) paint(cream,x,y-2,1,5);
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
        // Ripple crests travel toward shore. The reflected sun follows the same phase.
        const wave = Math.sin(2*t - y*.64);
        const drift = Math.round((1+y/22)*wave + Math.sin(t+y*.37));
        paint("#493862",random(240)+drift,110+y,random(21),1);
        const glint = Math.cos(2*t-y*.64+i*.12);
        const tint = y<12 ? cream : glint>.7 ? "#ffc580" : glint<-.65 ? "#d88281" : "#f49e73";
        paint(tint,106+random(22)+drift,110+y,Math.max(0,random(10)+Math.round(2*glint)),1);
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
    for (const [offset,color] of [[4,ink],[0,cream]]) {
        [..."zaza"].forEach((letter,i) => glyphs[letter].forEach((bits,y) => {
            for (let x=0; x<7; x++) if (bits & (64>>x)) paint(color,58+32*i+x*4,25+y*4+offset,4,4);
        }));
    }
    return pixels;
}

// One full frame, then sparse Mode 3 writes, including the wrap to frame zero.
const first = draw(0);
const words = [...first];
let previous = first;
for (let frame=1; frame<=128; frame++) {
    const next = frame===128 ? first : draw(frame*Math.PI/64);
    for (let i=0; i<next.length; i++) {
        if (previous[i] !== next[i]) words.push(i,next[i]);
    }
    words.push(0xffff);
    previous = next;
}
const bytes = Buffer.alloc(words.length*2);
words.forEach((word,i) => bytes.writeUInt16LE(word,i*2));
writeFileSync(process.argv[2],bytes);
