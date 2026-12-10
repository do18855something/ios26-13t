#!/usr/bin/env python3
"""Decode any IPSW AppleLogo (iBootIm + LZSS) into BootLogo.h.

与 17 版差别：不再钉死 21H461 的 sha256 与 IM4P 头长度，而是在文件里定位
`iBootIm\\0` 魔数后按结构解析；尺寸取自文件头，不再要求 230x284。
校验项保留：magic / codec / 尺寸一致 / adler32 / LZSS 输出长度。
"""
import argparse
import struct
import zlib
from pathlib import Path

IBOOTIM = b'iBootIm\0'
CODEC_LZSS = 0x6c7a7373
COLOR_GREY = 0x67726579


def decompress(data, size):
    ring = bytearray(b' ' * 4096)
    head, at, flags = 4096 - 18, 0, 0
    result = bytearray()
    while at < len(data):
        flags >>= 1
        if not flags & 0x100:
            flags = data[at] | 0xff00
            at += 1
        needed = 1 if flags & 1 else 2
        if len(data) - at < needed:
            raise ValueError('Truncated LZSS token')
        if flags & 1:
            literal, count = data[at], 1
        else:
            offset = data[at] | ((data[at + 1] & 0xf0) << 4)
            count = (data[at + 1] & 15) + 3
        at += needed
        if len(result) + count > size:
            raise ValueError('LZSS output exceeds image size')
        for index in range(count):
            value = literal if flags & 1 else ring[(offset + index) & 4095]
            result.append(value)
            ring[head] = value
            head = (head + 1) & 4095
    if len(result) != size:
        raise ValueError('LZSS image size mismatch')
    return result


def decode(blob):
    at = blob.find(IBOOTIM)
    if at < 0:
        raise ValueError('IM4P 里找不到 iBootIm 载荷')
    image = blob[at:]
    if len(image) < 64:
        raise ValueError('iBootIm 头不完整')
    magic, checksum, codec, color, width, height, x, y, size = struct.unpack_from('<8sIIIHHhhI', image)
    if magic != IBOOTIM:
        raise ValueError('iBootIm 魔数不符')
    if codec != CODEC_LZSS:
        raise ValueError(f'不支持的编码 {codec:#x}（只处理 LZSS）')
    if color != COLOR_GREY:
        raise ValueError(f'不支持的像素格式 {color:#x}（只处理灰度+alpha）')
    if size > len(image) - 64:
        raise ValueError('载荷长度超出文件')
    if zlib.adler32(image[12:64 + size]) != checksum:
        raise ValueError('iBootIm 校验和不符')
    raw = decompress(image[64:64 + size], width * height * 2)
    pixels = bytes(raw[i] * (255 - raw[i + 1]) // 255 for i in range(0, len(raw), 2))
    return width, height, x, y, pixels


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', type=Path)
    parser.add_argument('output', type=Path)
    args = parser.parse_args()
    assert decompress(b'\x03AB\xee\xf1', 6) == b'ABABAB'
    width, height, x, y, pixels = decode(args.source.read_bytes())
    header = (f'// Generated from {args.source.name}\n'
              f'#define BOOT_LOGO_WIDTH {width}\n#define BOOT_LOGO_HEIGHT {height}\n'
              f'#define BOOT_LOGO_X {x}\n#define BOOT_LOGO_Y {y}\n'
              'static const unsigned char boot_logo[] = {\n')
    header += '\n'.join(','.join(map(str, pixels[i:i + 32])) + ',' for i in range(0, len(pixels), 32))
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(header + '\n};\n')
    print(f'PASS: {args.source.name} {width}x{height} 灰度 logo（校验和/LZSS 均通过）')


if __name__ == '__main__':
    main()
