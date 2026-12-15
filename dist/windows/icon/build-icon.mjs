// Rebuild the GhostWin icon files from the two SVG drawings beside this
// script. Run it after changing either drawing and commit what it writes:
//
//   dist/windows/ghostty.ico     the application icon (see ghostty.rc)
//   images/windows/icon.png      the logo in README.md
//   site/assets/favicon.svg      the site's icon, a copy of ghostwin-small.svg
//
// ghostwin.svg is the full drawing. ghostwin-small.svg is drawn on a
// 16-pixel grid without the window buttons, shading and shadow, which
// turn to noise at small sizes; it is used up to 32 pixels.
//
// The renderer is not a dependency of the repository. Install it anywhere
// and run this script from that directory:
//
//   cd "$(mktemp -d)" && npm install @resvg/resvg-js@2.6.2
//   node /path/to/checkout/dist/windows/icon/build-icon.mjs
import { createRequire } from "node:module";
import { copyFileSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { inflateSync } from "node:zlib";

const here = dirname(fileURLToPath(import.meta.url));
const repo = join(here, "..", "..", "..");
const require = createRequire(pathToFileURL(join(process.cwd(), "/")));
const { Resvg } = require("@resvg/resvg-js");

// The sizes Windows asks for at 100% to 250% scaling, and 256 for Explorer.
export const SMALL_SIZES = [16, 20, 24, 32];
export const FULL_SIZES = [40, 48, 64, 256];

function renderPng(svgPath, size) {
  const svg = readFileSync(svgPath);
  return new Resvg(svg, { fitTo: { mode: "width", value: size } })
    .render()
    .asPng();
}

// Decode an 8-bit RGBA, non-interlaced PNG to straight-alpha pixels. The
// renderer's own pixel buffer is premultiplied, which an icon must not be.
function decodePng(png) {
  let offset = 8;
  let width = 0;
  let height = 0;
  const data = [];
  while (offset < png.length) {
    const length = png.readUInt32BE(offset);
    const type = png.toString("latin1", offset + 4, offset + 8);
    const body = png.subarray(offset + 8, offset + 8 + length);
    if (type === "IHDR") {
      width = body.readUInt32BE(0);
      height = body.readUInt32BE(4);
      if (body[8] !== 8 || body[9] !== 6 || body[12] !== 0) {
        throw new Error("expected an 8-bit RGBA PNG without interlacing");
      }
    } else if (type === "IDAT") {
      data.push(body);
    }
    offset += 12 + length;
  }
  const raw = inflateSync(Buffer.concat(data));
  const stride = width * 4;
  const pixels = Buffer.alloc(stride * height);
  for (let y = 0; y < height; y++) {
    const filter = raw[y * (stride + 1)];
    const line = raw.subarray(y * (stride + 1) + 1, (y + 1) * (stride + 1));
    for (let x = 0; x < stride; x++) {
      const left = x >= 4 ? pixels[y * stride + x - 4] : 0;
      const up = y > 0 ? pixels[(y - 1) * stride + x] : 0;
      const upLeft = x >= 4 && y > 0 ? pixels[(y - 1) * stride + x - 4] : 0;
      let predicted = 0;
      if (filter === 1) predicted = left;
      else if (filter === 2) predicted = up;
      else if (filter === 3) predicted = (left + up) >> 1;
      else if (filter === 4) {
        const p = left + up - upLeft;
        const pa = Math.abs(p - left);
        const pb = Math.abs(p - up);
        const pc = Math.abs(p - upLeft);
        predicted = pa <= pb && pa <= pc ? left : pb <= pc ? up : upLeft;
      } else if (filter !== 0) throw new Error(`unknown PNG filter ${filter}`);
      pixels[y * stride + x] = (line[x] + predicted) & 0xff;
    }
  }
  return { width, height, pixels };
}

// A 32-bit device-independent bitmap as an icon stores it: the header
// claims twice the height, rows run bottom-up in BGRA order, and a 1-bit
// transparency mask follows the colors.
function iconBitmap({ width, height, pixels }) {
  const maskStride = Math.ceil(width / 32) * 4;
  const header = Buffer.alloc(40);
  header.writeUInt32LE(40, 0);
  header.writeInt32LE(width, 4);
  header.writeInt32LE(height * 2, 8);
  header.writeUInt16LE(1, 12);
  header.writeUInt16LE(32, 14);
  header.writeUInt32LE(width * height * 4 + maskStride * height, 20);
  const colors = Buffer.alloc(width * height * 4);
  const mask = Buffer.alloc(maskStride * height);
  for (let y = 0; y < height; y++) {
    const row = height - 1 - y;
    for (let x = 0; x < width; x++) {
      const from = (y * width + x) * 4;
      const to = (row * width + x) * 4;
      colors[to] = pixels[from + 2];
      colors[to + 1] = pixels[from + 1];
      colors[to + 2] = pixels[from];
      colors[to + 3] = pixels[from + 3];
      if (pixels[from + 3] === 0)
        mask[row * maskStride + (x >> 3)] |= 0x80 >> (x & 7);
    }
  }
  return Buffer.concat([header, colors, mask]);
}

function buildIco(images) {
  const directory = Buffer.alloc(6 + 16 * images.length);
  directory.writeUInt16LE(1, 2);
  directory.writeUInt16LE(images.length, 4);
  let offset = directory.length;
  images.forEach(({ size, data }, index) => {
    const entry = 6 + 16 * index;
    directory[entry] = size === 256 ? 0 : size;
    directory[entry + 1] = size === 256 ? 0 : size;
    directory.writeUInt16LE(1, entry + 4);
    directory.writeUInt16LE(32, entry + 6);
    directory.writeUInt32LE(data.length, entry + 8);
    directory.writeUInt32LE(offset, entry + 12);
    offset += data.length;
  });
  return Buffer.concat([directory, ...images.map((image) => image.data)]);
}

const small = join(here, "ghostwin-small.svg");
const full = join(here, "ghostwin.svg");
const images = [
  ...SMALL_SIZES.map((size) => ({ size, png: renderPng(small, size) })),
  ...FULL_SIZES.map((size) => ({ size, png: renderPng(full, size) })),
].map(({ size, png }) => ({
  size,
  // Explorer reads the 256-pixel image as a PNG; smaller ones stay bitmaps,
  // which every icon reader understands.
  data: size === 256 ? png : iconBitmap(decodePng(png)),
}));

writeFileSync(join(repo, "dist", "windows", "ghostty.ico"), buildIco(images));
mkdirSync(join(repo, "images", "windows"), { recursive: true });
writeFileSync(
  join(repo, "images", "windows", "icon.png"),
  renderPng(full, 256),
);
copyFileSync(small, join(repo, "site", "assets", "favicon.svg"));
console.log(
  `wrote ghostty.ico with ${images.map((image) => image.size).join(", ")} pixel images`,
);
