#!/usr/bin/env python3
"""Build or verify the source distribution's empty Windows USB template.

Every operation here targets regular files. This tool is not a disk writer.
"""

import argparse
import gzip
import hashlib
import json
from pathlib import Path
import struct
import subprocess
import tempfile
import uuid


IMAGE_NAME = "keenusb-mbr512.img.gz"
MANIFEST_NAME = "keenusb-mbr512.json"
SECTOR_BYTES = 512
PARTITION_START = 2048
IMAGE_BYTES = 1024**3
BLOCK_BYTES = 4096
LABEL = "KEENUSB"
FEATURES = "none,has_journal,ext_attr,dir_index,filetype,extent,sparse_super,large_file"
CHUNK_BYTES = 1024**2


def file_hash(path):
    with path.open("rb") as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


def chs(lba):
    cylinder, remainder = divmod(lba, 255 * 63)
    head, sector = divmod(remainder, 63)
    if cylinder > 1023:
        return bytes((254, 255, 255))
    return bytes((head, (sector + 1) | ((cylinder >> 8) << 6), cylinder & 255))


def build_header(volume_uuid):
    total_sectors = IMAGE_BYTES // SECTOR_BYTES
    partition_sectors = total_sectors - PARTITION_START
    entry = b"\x00" + chs(PARTITION_START) + b"\x83" + chs(total_sectors - 1)
    entry += struct.pack("<II", PARTITION_START, partition_sectors)
    mbr = bytearray(SECTOR_BYTES)
    mbr[440:444] = volume_uuid.bytes[-4:]
    mbr[446:462] = entry
    mbr[510:512] = b"\x55\xaa"
    return bytes(mbr) + bytes(PARTITION_START * SECTOR_BYTES - SECTOR_BYTES)


def build(output, mke2fs, e2fsck):
    output.mkdir(parents=True, exist_ok=True)
    if any((output / name).exists() for name in (IMAGE_NAME, MANIFEST_NAME)):
        raise ValueError("Build into a directory without an existing template or manifest.")
    volume_uuid = uuid.uuid4()
    header = build_header(volume_uuid)
    partition_bytes = IMAGE_BYTES - len(header)
    with tempfile.TemporaryDirectory(prefix="keenusb-", dir=output) as temp:
        temp_directory = Path(temp)
        partition = temp_directory / "partition.ext4"
        with partition.open("xb") as stream:
            stream.truncate(partition_bytes)
        subprocess.run([
            mke2fs, "-F", "-t", "ext4", "-b", str(BLOCK_BYTES), "-m", "0",
            "-L", LABEL, "-U", str(volume_uuid), "-O", FEATURES,
            "-E", "nodiscard,lazy_itable_init=0,lazy_journal_init=0",
            str(partition), str(partition_bytes // BLOCK_BYTES),
        ], check=True)
        subprocess.run([e2fsck, "-fn", str(partition)], check=True)
        image = temp_directory / IMAGE_NAME
        digest = hashlib.sha256(header)
        with image.open("xb") as target, partition.open("rb") as source:
            with gzip.GzipFile(filename="", fileobj=target, mode="wb", mtime=0) as compressed:
                compressed.write(header)
                while chunk := source.read(CHUNK_BYTES):
                    compressed.write(chunk)
                    digest.update(chunk)
        manifest = {
            "schema_version": 1,
            "image": IMAGE_NAME,
            "image_bytes": IMAGE_BYTES,
            "logical_sector_bytes": SECTOR_BYTES,
            "partition_start_lba": PARTITION_START,
            "label": LABEL,
            "filesystem_uuid": str(volume_uuid),
            "image_sha256": digest.hexdigest(),
            "gzip_sha256": file_hash(image),
        }
        (temp_directory / MANIFEST_NAME).write_text(json.dumps(manifest, indent=2) + "\n", encoding="ascii")
        verify(temp_directory, e2fsck=None)
        for name in (IMAGE_NAME, MANIFEST_NAME):
            (temp_directory / name).rename(output / name)


def verify(directory, e2fsck):
    manifest = json.loads((directory / MANIFEST_NAME).read_text(encoding="ascii"))
    expected = (1, IMAGE_NAME, IMAGE_BYTES, SECTOR_BYTES, PARTITION_START, LABEL)
    fields = ("schema_version", "image", "image_bytes", "logical_sector_bytes", "partition_start_lba", "label")
    if tuple(manifest[field] for field in fields) != expected:
        raise ValueError("Unexpected template geometry or manifest version.")
    image = directory / IMAGE_NAME
    if file_hash(image) != manifest["gzip_sha256"]:
        raise ValueError("Compressed image checksum mismatch.")
    with gzip.open(image, "rb") as compressed, tempfile.TemporaryDirectory(prefix="keenusb-verify-") as temp:
        header = compressed.read(PARTITION_START * SECTOR_BYTES)
        digest = hashlib.sha256(header)
        volume_uuid = uuid.UUID(manifest["filesystem_uuid"])
        if header != build_header(volume_uuid):
            raise ValueError("Unexpected MBR, partition geometry, or nonzero gap.")
        prefix = compressed.read(2048)
        superblock = prefix[1024:2048]
        if (superblock[56:58] != b"\x53\xef"
                or superblock[104:120] != volume_uuid.bytes
                or superblock[120:136].rstrip(b"\x00") != LABEL.encode("ascii")):
            raise ValueError("Invalid ext4 magic, UUID, or label.")
        partition = Path(temp) / "partition.ext4"
        with partition.open("xb") as stream:
            total = len(header)
            chunk = prefix
            while chunk:
                digest.update(chunk)
                total += len(chunk)
                if total > IMAGE_BYTES:
                    raise ValueError("Decompressed image exceeds the expected length.")
                if e2fsck:
                    if chunk.count(0) == len(chunk):
                        stream.seek(len(chunk), 1)
                    else:
                        stream.write(chunk)
                chunk = compressed.read(CHUNK_BYTES)
            if e2fsck:
                stream.truncate(total - len(header))
        if total != IMAGE_BYTES or digest.hexdigest() != manifest["image_sha256"]:
            raise ValueError("Decompressed image length or checksum mismatch.")
        if e2fsck:
            subprocess.run([e2fsck, "-fn", str(partition)], check=True)
    print(f"Verified {IMAGE_NAME}, MBR, EXT4 {LABEL}, UUID {volume_uuid}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("build", "verify"))
    parser.add_argument("--directory", type=Path, default=Path(__file__).resolve().parents[1] / "assets")
    parser.add_argument("--mke2fs", default="mke2fs")
    parser.add_argument("--e2fsck")
    args = parser.parse_args()
    try:
        if args.action == "build":
            build(args.directory, args.mke2fs, args.e2fsck or "e2fsck")
        else:
            verify(args.directory, args.e2fsck)
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
