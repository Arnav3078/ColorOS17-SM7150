#!/usr/bin/env python3
"""Convert a raw 4096-byte-aligned partition image into Android transfer.list v4 + .new.dat + .patch.dat."""
import os
import sys

BLOCK_SIZE = 4096
MAX_RANGE_BLOCKS = 512  # Keep range chunks small for low-RAM TWRP block_image_update


def emit_chunks(prefix: str, ranges, out_lines):
    for start, end in ranges:
        cur = start
        while cur < end:
            nxt = min(cur + MAX_RANGE_BLOCKS, end)
            out_lines.append(f"{prefix} 2,{cur},{nxt}")
            cur = nxt


def main():
    if len(sys.argv) != 4:
        print(f"Usage: {sys.argv[0]} <input.img> <out_dir> <partition_name>", file=sys.stderr)
        sys.exit(1)

    img_path, out_dir, part = sys.argv[1:4]
    os.makedirs(out_dir, exist_ok=True)
    file_size = os.path.getsize(img_path)
    if file_size == 0:
        raise ValueError(f"Input image is empty: {img_path}")

    total_blocks = (file_size + BLOCK_SIZE - 1) // BLOCK_SIZE
    zero_block = b"\x00" * BLOCK_SIZE

    dat_path = os.path.join(out_dir, f"{part}.new.dat")
    tl_path = os.path.join(out_dir, f"{part}.transfer.list")
    patch_path = os.path.join(out_dir, f"{part}.patch.dat")

    new_ranges = []
    zero_ranges = []
    written_blocks = 0

    with open(img_path, "rb") as src, open(dat_path, "wb") as dst:
        for blk in range(total_blocks):
            data = src.read(BLOCK_SIZE)
            if len(data) < BLOCK_SIZE:
                data += b"\x00" * (BLOCK_SIZE - len(data))
            if data == zero_block:
                if zero_ranges and zero_ranges[-1][1] == blk:
                    zero_ranges[-1][1] = blk + 1
                else:
                    zero_ranges.append([blk, blk + 1])
            else:
                dst.write(data)
                written_blocks += 1
                if new_ranges and new_ranges[-1][1] == blk:
                    new_ranges[-1][1] = blk + 1
                else:
                    new_ranges.append([blk, blk + 1])

    lines = [
        "4",
        str(written_blocks),
        "0",
        "0",
    ]
    # Emit zero blocks first, then data blocks (matches AOSP blockimgdiff v4)
    emit_chunks("zero", [(s, e) for s, e in zero_ranges], lines)
    emit_chunks("new", [(s, e) for s, e in new_ranges], lines)

    with open(tl_path, "w", encoding="utf-8", newline="\n") as tl:
        tl.write("\n".join(lines) + "\n")

    # Empty patch file required by updater-script block_image_update
    with open(patch_path, "wb"):
        pass

    print(
        f"raw2sdat: {part}: total_blocks={total_blocks} written_blocks={written_blocks} "
        f"zero_ranges={len(zero_ranges)} new_ranges={len(new_ranges)}"
    )


if __name__ == "__main__":
    main()
