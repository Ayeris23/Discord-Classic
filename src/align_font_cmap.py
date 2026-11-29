#!/usr/bin/env python3
"""Align TrueType cmap subtables for legacy ARM Core Text.

Standard-library only. Writes separate output files; never modifies inputs.
Does not alter glyph data, font names, or the contents of cmap subtables.
"""
import argparse
import struct
from pathlib import Path


CHECKSUM_MAGIC = 0xB1B0AFBA


def pad4(data):
    return data + b'\0' * (-len(data) % 4)


def checksum(data):
    return sum(value for (value,) in struct.iter_unpack('>I', pad4(data))) & 0xFFFFFFFF


def align_cmap(data):
    if len(data) < 4:
        raise ValueError('Truncated cmap header')
    version, count = struct.unpack_from('>HH', data)
    end = 4 + 8 * count
    if version != 0 or end > len(data) or not count:
        raise ValueError('Invalid cmap header')
    records = [struct.unpack_from('>HHI', data, 4 + 8 * i) for i in range(count)]
    offsets = sorted({offset for _, _, offset in records})
    if any(offset < end or offset + 2 > len(data) for offset in offsets):
        raise ValueError('Invalid cmap subtable offset')
    # Copy the original record directory, gaps and subtable bytes unchanged.
    # Only insert padding before each unique subtable and fix its references.
    out = bytearray(data[:offsets[0]])
    moved = {}
    for i, old in enumerate(offsets):
        out.extend(b'\0' * (-len(out) % 4))
        new = len(out)
        moved[old] = new
        fmt = struct.unpack_from('>H', data, old)[0]
        next_offset = offsets[i + 1] if i + 1 < len(offsets) else len(data)
        # Validate declared lengths for known cmap formats before copying.
        if fmt in (0, 2, 4, 6):
            length_offset, length_format = 2, '>H'
        elif fmt in (8, 10, 12, 13):
            length_offset, length_format = 4, '>I'
        elif fmt == 14:
            length_offset, length_format = 2, '>I'
        else:
            raise ValueError('Unsupported cmap format: {}'.format(fmt))
        length_size = struct.calcsize(length_format)
        if old + length_offset + length_size > next_offset:
            raise ValueError('Truncated cmap subtable header')
        length = struct.unpack_from(length_format, data, old + length_offset)[0]
        if length < length_offset + length_size or old + length > next_offset:
            raise ValueError('Invalid or overlapping cmap subtable')
        out.extend(data[old:next_offset])
        print('  cmap format {:2}: {:6} -> {:6}{}'.format(
            fmt, old, new, ' (realigned)' if old != new else ''))
    for i, (_, _, old) in enumerate(records):
        struct.pack_into('>I', out, 4 + 8 * i + 4, moved[old])
    return bytes(out)


def align_font(data):
    if len(data) < 12 or data[:4] != b'\x00\x01\x00\x00':
        raise ValueError('Expected a standalone TrueType sfnt (.ttf)')
    count = struct.unpack_from('>H', data, 4)[0]
    directory_end = 12 + 16 * count
    if not count or directory_end > len(data):
        raise ValueError('Invalid sfnt directory')
    entries = []
    tables = {}
    for i in range(count):
        tag, _, offset, length = struct.unpack_from('>4sIII', data, 12 + i * 16)
        if tag in tables or offset % 4 or offset < directory_end or offset + length > len(data):
            raise ValueError('Invalid sfnt table: {!r}'.format(tag))
        entries.append((tag, offset, length))
        tables[tag] = data[offset:offset + length]
    if b'cmap' not in tables or len(tables.get(b'head', b'')) < 54:
        raise ValueError('Missing cmap or head table')
    if b'DSIG' in tables:
        raise ValueError('Signed fonts are not supported (modification invalidates DSIG)')
    if b'fvar' in tables:
        raise ValueError('Variable fonts are not supported by this legacy utility')
    prev_end = directory_end
    for tag, offset, length in sorted(entries, key=lambda entry: (entry[1], entry[2])):
        if offset < prev_end:
            raise ValueError('Overlapping sfnt tables')
        prev_end = offset + length
    cmap = align_cmap(tables[b'cmap'])
    if cmap == tables[b'cmap']:
        return data
    tables[b'cmap'] = cmap
    head = bytearray(tables[b'head'])
    struct.pack_into('>I', head, 8, 0)
    tables[b'head'] = bytes(head)
    # Preserve the original table directory order and physical table order.
    # The head directory checksum is computed with checkSumAdjustment zero.
    out = bytearray(data[:directory_end])
    locations = {}
    for tag, _, _ in sorted(entries, key=lambda entry: (entry[1], entry[2])):
        out.extend(b'\0' * (-len(out) % 4))
        payload = tables[tag]
        locations[tag] = (checksum(payload), len(out), len(payload))
        out.extend(pad4(payload))
    for i, (tag, _, _) in enumerate(entries):
        struct.pack_into('>4sIII', out, 12 + i * 16, tag, *locations[tag])
    adjustment = (CHECKSUM_MAGIC - checksum(out)) & 0xFFFFFFFF
    struct.pack_into('>I', out, locations[b'head'][1] + 8, adjustment)
    if checksum(out) != CHECKSUM_MAGIC:
        raise ValueError('Failed to generate a valid sfnt checksum')
    return bytes(out)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output-dir', required=True, type=Path)
    parser.add_argument('fonts', nargs='+', type=Path)
    args = parser.parse_args()
    # Prepare all fonts before writing any output and refuse overwrites.
    outputs = []
    seen = set()
    for source in args.fonts:
        target = args.output_dir / source.name
        if target.resolve() == source.resolve() or target.exists() or target.resolve() in seen:
            parser.error('Output already exists or conflicts with input: {}'.format(target))
        seen.add(target.resolve())
        try:
            original = source.read_bytes()
            print(source.name)
            result = align_font(original)
        except (OSError, ValueError, struct.error) as exc:
            parser.exit(1, '{}: {}\n'.format(source, exc))
        print('  {} ({} -> {} bytes)'.format('Updated' if result != original else 'Already aligned', len(original), len(result)))
        outputs.append((target, result))
    args.output_dir.mkdir(parents=True, exist_ok=True)
    for target, result in outputs:
        with target.open('xb') as file:
            file.write(result)
        print('Wrote {}'.format(target))


if __name__ == '__main__':
    main()
