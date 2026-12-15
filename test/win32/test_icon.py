"""Check the committed icon files without a renderer, GUI or compiler."""

from pathlib import Path
import struct
import unittest


REPO = Path(__file__).resolve().parents[2]
ICON = REPO / "dist/windows/ghostty.ico"
SOURCES = REPO / "dist/windows/icon"
# 16 to 64 cover 100% to 250% display scaling of the small and large icon
# sizes; Explorer's large views use 256.
SIZES = [16, 20, 24, 32, 40, 48, 64, 256]
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"


def png_size(data):
    if data[:8] != PNG_SIGNATURE or data[12:16] != b"IHDR":
        raise AssertionError("not a PNG")
    return struct.unpack(">II", data[16:24])


class WindowsIcon(unittest.TestCase):
    def test_icon_holds_every_size_windows_asks_for(self):
        data = ICON.read_bytes()
        reserved, kind, count = struct.unpack("<HHH", data[:6])
        self.assertEqual((reserved, kind), (0, 1))
        expected_offset = 6 + 16 * count
        sizes = []
        for index in range(count):
            width, height, colors, _, planes, bits, length, offset = struct.unpack(
                "<BBBBHHII", data[6 + 16 * index : 22 + 16 * index]
            )
            size = width or 256
            self.assertEqual(height or 256, size)
            self.assertEqual((colors, planes, bits), (0, 1, 32))
            # Images follow the directory in order, with no gaps or overlap.
            self.assertEqual(offset, expected_offset)
            expected_offset += length
            image = data[offset : offset + length]
            if size == 256:
                self.assertEqual(png_size(image), (256, 256))
            else:
                header, bmp_width, bmp_height, bmp_planes, bmp_bits, compression = struct.unpack(
                    "<IiiHHI", image[:20]
                )
                # An icon's bitmap header counts the color rows and the mask rows.
                self.assertEqual((header, bmp_width, bmp_height), (40, size, size * 2))
                self.assertEqual((bmp_planes, bmp_bits, compression), (1, 32, 0))
                mask_stride = (size + 31) // 32 * 4
                self.assertEqual(length, 40 + size * size * 4 + mask_stride * size)
                # The drawing has rounded corners: a corner is transparent
                # and the middle is opaque.
                pixels = image[40 : 40 + size * size * 4]
                self.assertEqual(pixels[3], 0)
                middle = (size // 2 * size + size // 2) * 4
                self.assertEqual(pixels[middle + 3], 255)
            sizes.append(size)
        self.assertEqual(expected_offset, len(data))
        self.assertEqual(sizes, SIZES)

    def test_site_icon_is_the_small_drawing(self):
        self.assertEqual(
            (REPO / "site/assets/favicon.svg").read_bytes(),
            (SOURCES / "ghostwin-small.svg").read_bytes(),
        )

    def test_readme_logo_is_the_committed_png(self):
        self.assertEqual(png_size((REPO / "images/windows/icon.png").read_bytes()), (256, 256))
        self.assertIn('src="images/windows/icon.png"', (REPO / "README.md").read_text(encoding="utf-8"))

    def test_resource_script_embeds_the_icon(self):
        self.assertIn('ICON "ghostty.ico"', (REPO / "dist/windows/ghostty.rc").read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
