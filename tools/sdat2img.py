#!/usr/bin/env python3
"""Convert Android block transfer list (.transfer.list + .new.dat) into a raw image."""
import sys

BLOCK_SIZE = 4096


def parse_range_set(src: str):
    nums = [int(x) for x in src.split(",")]
    if len(nums) != nums[0] + 1:
        raise ValueError(f"Invalid range set: {src}")
    return [(nums[i], nums[i + 1]) for i in range(1, len(nums), 2)]


def main():
    if len(sys.argv) != 4:
        print(f"Usage: {sys.argv[0]} <transfer.list> <new.dat> <output.img>", file=sys.stderr)
        sys.exit(1)

    tlist_path, dat_path, out_path = sys.argv[1:4]
    commands = []
    max_file_size = 0

    with open(tlist_path, "r", encoding="utf-8") as tf:
        version = int(tf.readline().strip())
        _new_blocks = int(tf.readline().strip())
        if version >= 2:
            _stash_entries = tf.readline()
            _stash_max = tf.readline()
        for raw_line in tf:
            line = raw_line.strip()
            if not line:
                continue
            parts = line.split(" ")
            cmd = parts[0]
            if cmd in ("erase", "new", "zero"):
                ranges = parse_range_set(parts[1])
                commands.append((cmd, ranges))
                for _b, e in ranges:
                    max_file_size = max(max_file_size, e * BLOCK_SIZE)

    with open(dat_path, "rb") as df, open(out_path, "wb") as of:
        of.truncate(max_file_size)
        for cmd, ranges in commands:
            if cmd == "new":
                for b, e in ranges:
                    of.seek(b * BLOCK_SIZE)
                    remaining = (e - b) * BLOCK_SIZE
                    while remaining > 0:
                        chunk = df.read(min(remaining, 4 * 1024 * 1024))
                        if not chunk:
                            raise EOFError(
                                f"Unexpected EOF in {dat_path} while writing blocks [{b}, {e})"
                            )
                        of.write(chunk)
                        remaining -= len(chunk)

    print(f"sdat2img: wrote {out_path} ({max_file_size} bytes)")


if __name__ == "__main__":
    main()
